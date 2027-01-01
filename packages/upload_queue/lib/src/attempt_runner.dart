import 'dart:async';

import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:dostr_url_set/dostr_url_set.dart';

import 'attempt.dart';
import 'backoff.dart';
import 'blossom_http.dart' as blossom;
import 'connectivity.dart';
import 'delivery.dart';
import 'queue_store.dart';
import 'queued_upload.dart';
import 'sending.dart';
import 'server_set_resolution.dart';
import 'unreachable_servers.dart';
import 'upload_progress.dart';
import 'upload_slots.dart';

/// How the network went during an attempt, see [Connectivity.during].
typedef Network = ({bool online, bool offline});

/// What the queue does with a record: sends its blob to the servers it owes
/// and records what they answered, and resolves its server set.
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
  final Duration Function(int denials) _deniedBackoff;
  final Duration _longestDeniedWait;
  final int Function() _now;
  final AfterStored _releasePinIfDone;

  /// [releasePinIfDone] runs on each record an attempt or a resolution
  /// stored.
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
    required Duration Function(int denials) deniedBackoff,
    required Duration longestDeniedWait,
    required int Function() now,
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
       _deniedBackoff = deniedBackoff,
       _longestDeniedWait = longestDeniedWait,
       _now = now,
       _releasePinIfDone = releasePinIfDone;

  /// The attempt to make now at [record], beside those [inFlight]: at the
  /// servers it still owes, but those waiting out their backoff, and at those
  /// `reupload` forced, save those the others are sending to and those that
  /// denied the blob, unless [evenDenied]. Null when that leaves none.
  Sending? prepare(
    QueuedUpload record,
    Set<Sending> inFlight, {
    required bool evenDenied,
  }) {
    final elsewhere = {for (final other in inFlight) ...other.targets};
    List<BlossomServerUrl> free(List<BlossomServerUrl> servers) => [
      for (final server in servers)
        if (!elsewhere.contains(server)) server,
    ];
    final forced = free(record.forcedServers ?? const []);
    final owed = free(
      record.status == QueuedUploadStatus.pending
          ? record.remainingServers
          : const [],
    );
    final startedAt = _now();
    // `reupload` clears deniedUntil, so a server it forced that is listed
    // there denied that very push.
    final waiting = <BlossomServerUrl, ServerWait>{
      for (final server in owed)
        if (!forced.contains(server))
          server: ?_unreachable.waiting(server, startedAt),
      if (!evenDenied)
        for (final server in {...forced, ...owed})
          server: ?_deniedWait(record, server, startedAt),
    };
    final targets = {
      for (final server in {...forced, ...owed})
        if (!waiting.containsKey(server)) server,
    };
    if (targets.isEmpty && waiting.isEmpty && inFlight.isNotEmpty) return null;
    return Sending(
      record: record,
      owed: owed,
      waiting: waiting,
      targets: targets,
      inFlight: inFlight,
      startedAt: startedAt,
    );
  }

  /// The wait of [server] since it denied [record]'s blob, if it is not over
  /// at [now].
  ServerWait? _deniedWait(
    QueuedUpload record,
    BlossomServerUrl server,
    int now,
  ) => switch (record.deniedUntil[server]) {
    final end? when !waitOver(end, now, _longestDeniedWait) => (
      error: record.lastErrors[server] ?? 'denied',
      retryAt: end,
      unreachable: false,
    ),
    _ => null,
  };

  /// Sends the blob to the servers of [sending], then records what the attempt
  /// did, unless its [Sending.stops] cancel it. Only the requests take an
  /// upload slot: a signer waiting on its user holds back no other attempt.
  Future<void> run(Sending sending) async {
    final Sending(:record, :owed, :waiting, :stops, :startedAt) = sending;
    final key = record.key;
    final targets = sending.targets.toList(growable: false);
    if (targets.isEmpty && waiting.isEmpty) {
      await _store.update(
        key,
        (current) => settle(current, _now()),
        afterStored: _releasePinIfDone,
      );
      return;
    }

    var startedOnline = _connectivity.signal;
    var answersBefore = _connectivity.answers;
    final answers = <BlossomServerUrl, blossom.BlossomAnswer>{};
    final denied = <BlossomServerUrl>{};
    Future<void> save(
      BlossomServerUrl server,
      blossom.BlossomAnswer answer, {
      required bool uploaded,
    }) async {
      await _store.update(
        key,
        (current) => recordAnswer(current, server, answer, record.pushes),
      );
      answers[server] = answer;
      if (uploaded && answer.isUploadDenial) denied.add(server);
      if (answer.isSuccess) sending.markStored();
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
          final ahead = [...sending.others.where((other) => other.authorized)];
          sending.authorized = true;
          if (_delivery.mirrors(authorized.size)) {
            await _awaitSource(sending, ahead);
          }
          await _withSlot(stops.cancelled, () async {
            startedOnline = _connectivity.signal;
            answersBefore = _connectivity.answers;
            sent = _stillReachable(targets, record.forcedServers, waiting);
            try {
              if (sent.isEmpty) return;
              _progress.start(key, authorized.size, sent);
              try {
                await _delivery.send(
                  record,
                  sent,
                  authorized,
                  stops,
                  save,
                  sources: _sourcesOf(record),
                  onProgress: (server, bytes) =>
                      _progress.update(key, server, bytes),
                );
              } finally {
                _progress.end(key);
              }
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
      }
    }
    final (:online, :offline) = network ?? observe();

    final attempt = Attempt(
      owed: owed,
      waiting: waiting,
      sent: sent,
      saved: answers.keys.toSet(),
      denied: denied,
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
        elsewhere: {for (final other in sending.others) ...other.targets},
        madeDue: sending.madeDue,
        initialBackoff: _initialBackoff,
        giveUpAfter: _giveUpAfter,
        backoff: _backoff,
        deniedBackoff: _deniedBackoff,
      ),
      afterStored: _releasePinIfDone,
    );
  }

  /// The servers that hold the blob of [record] by now, to mirror it from:
  /// those that accepted it, unless a `reupload` pushes to them.
  List<BlossomServerUrl> _sourcesOf(QueuedUpload record) {
    final QueuedUpload(:ackedServers, :forcedServers) =
        _store.toSend(record.key) ?? record;
    return [
      for (final server in ackedServers)
        if (forcedServers == null || !forcedServers.contains(server)) server,
    ];
  }

  /// Waits for a server that [sending] can mirror the blob from, so that it
  /// leaves the device once: until one of the attempts [ahead] gives it, they
  /// all end, or [sending] is cancelled.
  Future<void> _awaitSource(Sending sending, List<Sending> ahead) async {
    if (ahead.isEmpty || _sourcesOf(sending.record).isNotEmpty) return;
    await Future.any([
      for (final other in ahead) other.firstStored,
      Future.wait([for (final other in ahead) other.done]),
      sending.stops.cancelled.future,
    ]);
  }

  /// [targets] but the servers found unreachable since the attempt started,
  /// which join [waiting]. A server `reupload` [forced] is sent the blob all
  /// the same.
  List<BlossomServerUrl> _stillReachable(
    List<BlossomServerUrl> targets,
    List<BlossomServerUrl>? forced,
    Map<BlossomServerUrl, ServerWait> waiting,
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
          busy: answer.statusCode == 429,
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

  /// Resolves [record]'s pending server set and freezes the result, unless a
  /// lookup was unavailable, no server came out of it, `enqueue` changed the
  /// set meanwhile, or [cancellation] completed first. Returns the record as
  /// stored then, or null when it is gone or the resolution cancelled. Takes no
  /// upload slot: a signer may take as long as it needs.
  Future<QueuedUpload?> resolve(
    QueuedUpload record,
    Completer<void> cancellation,
  ) async {
    final set = record.pendingServerSet!;
    final resolution = await Future.any<Resolution?>([
      resolveServerSet(set, _serverListFn),
      cancellation.future.then((_) => null),
    ]);
    if (resolution == null) return null;
    return _store.update(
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
  }
}
