import 'dart:async';

import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:dostr_url_set/dostr_url_set.dart';

import 'attempt.dart';
import 'blossom_http.dart' as blossom;
import 'connectivity.dart';
import 'delivery.dart';
import 'queue_store.dart';
import 'queued_upload.dart';
import 'server_set_resolution.dart';
import 'unreachable_servers.dart';
import 'upload_progress.dart';
import 'upload_slots.dart';

/// How the network went during an attempt, see [Connectivity.during].
typedef Network = ({bool online, bool offline});

/// What one attempt at a record does: resolves its server set when it still
/// has one, then sends its blob to the servers it owes and records what they
/// answered.
class AttemptRunner {
  final QueueStore _store;
  final Delivery _delivery;
  final Connectivity _connectivity;
  final UnreachableServers _unreachable;
  final UploadSlots _slots;
  final ProgressBoard _progress;
  final UrlListFn? _serverListFn;
  final Duration _initialBackoff;
  final Duration? _giveUpAfter;
  final Duration Function(int failures) _backoff;
  final int Function() _now;
  final bool Function(String key) _takeMadeDue;
  final AfterStored _releasePinIfDone;

  /// [takeMadeDue] tells whether `enqueue` or `reupload` made the record of
  /// a key due during its attempt, and forgets it. [releasePinIfDone] runs
  /// on each record an attempt or a resolution stored.
  AttemptRunner({
    required QueueStore store,
    required Delivery delivery,
    required Connectivity connectivity,
    required UnreachableServers unreachable,
    required UploadSlots slots,
    required ProgressBoard progress,
    required UrlListFn? serverListFn,
    required Duration initialBackoff,
    required Duration? giveUpAfter,
    required Duration Function(int failures) backoff,
    required int Function() now,
    required bool Function(String key) takeMadeDue,
    required AfterStored releasePinIfDone,
  }) : _store = store,
       _delivery = delivery,
       _connectivity = connectivity,
       _unreachable = unreachable,
       _slots = slots,
       _progress = progress,
       _serverListFn = serverListFn,
       _initialBackoff = initialBackoff,
       _giveUpAfter = giveUpAfter,
       _backoff = backoff,
       _now = now,
       _takeMadeDue = takeMadeDue,
       _releasePinIfDone = releasePinIfDone;

  /// Attempts [record], unless [stops] cancels it.
  Future<void> run(QueuedUpload record, Stops stops) async {
    if (record.pendingServerSet != null &&
        await _resolve(record, stops.cancelled) == null) {
      return;
    }
    await _push(record.key, stops);
  }

  /// Sends the record at [key] to the servers it still owes, but those
  /// waiting out their backoff, and to those `reupload` forced, then records
  /// what the attempt did. Only the requests take an upload slot: a signer
  /// waiting on its user holds back no other record.
  Future<void> _push(String key, Stops stops) async {
    final record = await _store.get(key);
    if (record == null || !record.toSend) return;
    final forced = record.forcedServers;
    final push = forced == null ? null : record.pushes;
    final owed = record.status == QueuedUploadStatus.pending
        ? record.remainingServers
        : const <BlossomServerUrl>[];
    final startedAt = _now();
    final waiting = <BlossomServerUrl, UnreachableServer>{
      for (final server in owed)
        if (forced == null || !forced.contains(server))
          server: ?_unreachable.waiting(server, startedAt),
    };
    final targets = {
      ...?forced,
      for (final server in owed)
        if (!waiting.containsKey(server)) server,
    }.toList(growable: false);
    if (targets.isEmpty && waiting.isEmpty) {
      await _store.update(
        key,
        (current) => settle(current, push, _now()),
        afterStored: _releasePinIfDone,
      );
      return;
    }

    var startedOnline = _connectivity.signal;
    var answersBefore = _connectivity.answers;
    final answers = <BlossomServerUrl, blossom.BlossomAnswer>{};
    Future<void> save(
      BlossomServerUrl server,
      blossom.BlossomAnswer answer,
    ) async {
      await _store.update(
        key,
        (current) => recordAnswer(current, server, answer, push),
      );
      answers[server] = answer;
    }

    Network observe() => _observe(
      answers,
      stops,
      answersBefore: answersBefore,
      startedOnline: startedOnline,
    );

    var sent = targets;
    Network? network;
    String? error;
    var signerRefused = false;
    var blobMissing = false;
    if (targets.isNotEmpty) {
      try {
        final authorized = await _delivery.authorize(
          record,
          targets,
          stops.cancelled,
        );
        if (authorized != null) {
          await _withSlot(stops.cancelled, () async {
            startedOnline = _connectivity.signal;
            answersBefore = _connectivity.answers;
            sent = _stillReachable(targets, forced, waiting);
            try {
              if (sent.isEmpty) return;
              _progress.start(key, authorized.size, sent);
              await _delivery.send(
                record,
                sent,
                authorized,
                stops,
                save,
                sources: [
                  for (final server in record.ackedServers)
                    if (forced == null || !forced.contains(server)) server,
                ],
                onProgress: (server, bytes) =>
                    _progress.update(key, server, bytes),
              );
            } finally {
              // Before the slot goes to the next record, so that it skips
              // the servers this one found unreachable.
              network = observe();
            }
          });
        }
        if (stops.cancelled.isCompleted) return;
      } catch (e) {
        if (stops.cancelled.isCompleted) return;
        error = e.toString();
        signerRefused =
            e is SignerRequestRejectedException ||
            e is SignerRequestCancelledException;
        blobMissing = e is MissingBlob;
      } finally {
        _progress.end(key);
      }
    }
    final (:online, :offline) = network ?? observe();

    final attempt = Attempt(
      owed: owed,
      waiting: waiting,
      sent: sent,
      saved: answers.keys.toSet(),
      error: error,
      signerRefused: signerRefused,
      blobMissing: blobMissing,
      offline: offline,
      online: online,
      startedAt: startedAt,
    );
    await _store.update(
      key,
      (current) => recordAttempt(
        current,
        attempt,
        now: _now(),
        madeDue: _takeMadeDue(current.key),
        initialBackoff: _initialBackoff,
        giveUpAfter: _giveUpAfter,
        backoff: _backoff,
      ),
      afterStored: _releasePinIfDone,
    );
  }

  /// [targets] but the servers found unreachable since the attempt started,
  /// which join [waiting]. A server `reupload` [forced] is sent the blob all
  /// the same.
  List<BlossomServerUrl> _stillReachable(
    List<BlossomServerUrl> targets,
    List<BlossomServerUrl>? forced,
    Map<BlossomServerUrl, UnreachableServer> waiting,
  ) {
    final now = _now();
    final reachable = <BlossomServerUrl>[];
    for (final server in targets) {
      final unreachable = forced != null && forced.contains(server)
          ? null
          : _unreachable.waiting(server, now);
      if (unreachable == null) {
        reachable.add(server);
      } else {
        waiting[server] = unreachable;
      }
    }
    return reachable;
  }

  /// How the network went during an attempt that got [answers], and which
  /// servers it found unavailable while online.
  Network _observe(
    Map<BlossomServerUrl, blossom.BlossomAnswer> answers,
    Stops stops, {
    required int answersBefore,
    required bool? startedOnline,
  }) {
    final wentOffline = stops.wentOffline;
    if (answers.values.any((answer) => answer.statusCode != null)) {
      _connectivity.answered();
    }
    final during = _connectivity.during(
      answersBefore: answersBefore,
      startedOnline: startedOnline,
    );
    final online = during.online && !wentOffline;
    final answeredAt = _now();
    for (final MapEntry(key: server, value: answer) in answers.entries) {
      if (!answer.isUnavailable) {
        _unreachable.forget(server);
      } else if (online) {
        _unreachable.failed(
          server,
          '$answer',
          answeredAt,
          _backoff,
          wait: blossom.retryDelay(answer.retryAfter, answeredAt),
        );
      }
    }
    return (online: online, offline: during.offline || wentOffline);
  }

  /// Runs [work] once an upload slot is free, unless [cancellation] completes
  /// first.
  Future<void> _withSlot(
    Completer<void> cancellation,
    Future<void> Function() work,
  ) async {
    final acquiring = _slots.acquire();
    final release = await Future.any([
      acquiring,
      cancellation.future.then((_) => null),
    ]);
    if (release == null) {
      unawaited(acquiring.then((release) => release()));
      return;
    }
    try {
      await work();
    } finally {
      release();
    }
  }

  /// Resolves [record]'s pending server set and freezes the result. Returns
  /// the resolved record, or `null` when the set stays pending: a lookup was
  /// unavailable, no server came out of it, `enqueue` changed the set
  /// meanwhile, or [cancellation] completed first.
  Future<QueuedUpload?> _resolve(
    QueuedUpload record,
    Completer<void> cancellation,
  ) async {
    final set = record.pendingServerSet!;
    final resolution = await Future.any<Resolution?>([
      resolveServerSet(set, _serverListFn),
      cancellation.future.then((_) => null),
    ]);
    if (resolution == null) return null;
    final updated = await _store.update(
      record.key,
      (current) => recordResolution(
        current,
        set,
        resolution,
        now: _now(),
        backoff: _backoff,
      ),
      afterStored: _releasePinIfDone,
    );
    if (updated == null || updated.pendingServerSet != null) return null;
    return updated;
  }
}
