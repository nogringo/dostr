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

/// What an attempt did since it was last recorded, see [AttemptRunner.run].
class _Unrecorded {
  final int startedAt;

  /// The servers left out while they wait out their backoff.
  final Map<BlossomServerUrl, ServerWait> waiting;

  /// The servers the blob was sent to, once done with.
  final Set<BlossomServerUrl> sent = {};

  /// The answers of the whole attempt, those recorded before and those of
  /// servers not in [sent] yet included, and the servers that denied the blob.
  final Map<BlossomServerUrl, blossom.BlossomAnswer> answers;
  final Set<BlossomServerUrl> denied;

  /// The servers found unavailable before anything told whether the device was
  /// online.
  final Map<BlossomServerUrl, blossom.BlossomAnswer> unexplained = {};

  Object? error;

  final Completer<void> _delayed = Completer();
  Timer? _timer;

  _Unrecorded(this.startedAt, this.waiting) : answers = {}, denied = {};

  /// What the attempt does once [recorded] is.
  _Unrecorded.after(_Unrecorded recorded, this.startedAt)
    : waiting = {},
      answers = recorded.answers,
      denied = recorded.denied;

  Set<BlossomServerUrl> get servers => {...waiting.keys, ...sent};

  /// Whether a server is to be tried again.
  bool get leavesOwed =>
      waiting.isNotEmpty ||
      sent.any(
        (server) => switch (answers[server]) {
          final answer? => !answer.isSuccess && !answer.isRefusal,
          null => true,
        },
      );

  /// Completes [delay] after the first call, or at [endDelay].
  Future<void> delayed(Duration delay) {
    _timer ??= Timer(delay, endDelay);
    return _delayed.future;
  }

  void endDelay() {
    _timer?.cancel();
    if (!_delayed.isCompleted) _delayed.complete();
  }
}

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
  /// denied the blob, unless [evenDenied]. Only at those no backoff holds back
  /// with [onlyReady]. Null when that leaves none.
  Sending? prepare(
    QueuedUpload record,
    Set<Sending> inFlight, {
    required bool evenDenied,
    required bool onlyReady,
  }) {
    final elsewhere = {for (final other in inFlight) ...other.targets};
    final ready = record.readyServers;
    List<BlossomServerUrl> free(List<BlossomServerUrl> servers) => [
      for (final server in servers)
        if (!elsewhere.contains(server) &&
            (!onlyReady || ready.contains(server)))
          server,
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
  /// upload slot of their server: a signer waiting on its user holds back no
  /// other attempt, nor does a server taking its time.
  ///
  /// The authorization is signed again when the slot comes too late for it, and
  /// the slot given back meanwhile.
  ///
  /// Servers left to try again do not wait for those whose slots are all
  /// taken, nor for those still being sent the blob: the attempt is recorded
  /// for them as soon as it only waits for slots, or to sign again, and
  /// `initialBackoff` after the first one failed otherwise, which takes them
  /// out of [Sending.targets], then [onRecorded] runs. That delay counts the
  /// servers that fail together as one attempt, and leaves the others time to
  /// tell that the device is online.
  Future<void> run(
    Sending sending, {
    required void Function() onRecorded,
  }) async {
    final Sending(:record, :targets, :stops) = sending;
    final key = record.key;
    if (targets.isEmpty && sending.waiting.isEmpty) {
      await _store.update(
        key,
        (current) => settle(current, _now()),
        afterStored: _releasePinIfDone,
      );
      return;
    }

    var done = _Unrecorded(sending.startedAt, sending.waiting);
    var startedOnline = _connectivity.signal;
    var answersBefore = _connectivity.answers;
    Network network() {
      final (:online, :offline) = _connectivity.during(
        answersBefore: answersBefore,
        startedOnline: startedOnline,
      );
      return (
        online: online && !stops.wentOffline,
        offline: offline || stops.wentOffline,
      );
    }

    Future<Authorized?> authorize() => _delivery.authorize(
      record,
      targets.toList(growable: false),
      stops.cancelled,
    );

    Authorized? signed;
    if (targets.isNotEmpty) {
      try {
        signed = await authorize();
      } catch (e) {
        done
          ..sent.addAll(targets)
          ..error = e;
      }
      if (stops.cancelled.isCompleted) return;
    }
    if (signed == null) {
      return _record(sending, done, network(), left: const {});
    }

    var authorized = signed;
    final unsent = {...targets};
    final underway = <BlossomServerUrl>{};

    Future<void> recordOwed() async {
      if (underway.isEmpty && unsent.isEmpty || !done.leavesOwed) return;
      if (stops.cancelled.isCompleted) return;
      final recorded = done;
      done = _Unrecorded.after(recorded, _now());
      await _record(
        sending,
        recorded,
        network(),
        left: {...unsent, ...underway},
      );
      targets.removeAll(recorded.servers);
      onRecorded();
    }

    Future<void> recordIfOnlyWaiting() async {
      if (underway.isNotEmpty) return;
      done.endDelay();
      await recordOwed();
    }

    Future<void> ended(BlossomServerUrl server, Future<void> sent) async {
      try {
        await sent;
      } catch (error) {
        done.error ??= error;
      }
      if (underway.remove(server)) done.sent.add(server);
      unsent.remove(server);
      if (underway.isEmpty) return recordIfOnlyWaiting();
      if (!done.leavesOwed) return;
      await done.delayed(_initialBackoff);
      await recordOwed();
    }

    Future<void> save(
      BlossomServerUrl server,
      blossom.BlossomAnswer answer, {
      required bool uploaded,
    }) async {
      await _store.update(
        key,
        (current) => recordAnswer(current, server, answer, record.pushes),
      );
      done.answers[server] = answer;
      if (uploaded && answer.isUploadDenial) done.denied.add(server);
    }

    void observe(BlossomServerUrl server) {
      final answer = done.answers[server];
      if (answer == null) return;
      if (answer.statusCode != null) _connectivity.answered();
      if (answer.isUnavailable) {
        done.unexplained[server] = answer;
      } else {
        _unreachable.forget(server);
      }
      if (!network().online) return;
      final now = _now();
      for (final MapEntry(key: server, value: answer)
          in done.unexplained.entries) {
        _unreachable.failed(
          server,
          '$answer',
          now,
          _backoff,
          busy: answer.statusCode == 429,
          wait: blossom.retryDelay(answer.retryAfter, now),
        );
      }
      done.unexplained.clear();
    }

    void watchNetwork() {
      if (underway.isNotEmpty) return;
      startedOnline = _connectivity.signal;
      answersBefore = _connectivity.answers;
      stops.resume();
    }

    final unsigned = Completer<void>();
    Future<void>? signing;

    /// Signs the authorization again for all the servers at once. When that
    /// fails, those not sent the blob yet fail with it, as they do when the
    /// first signature does, so that the signer is not asked for each.
    Future<void> signAgain() => signing ??= () async {
      watchNetwork();
      try {
        authorized = await authorize() ?? authorized;
      } catch (e) {
        done
          ..sent.addAll(unsent)
          ..error ??= e;
        unsent.clear();
        unsigned.complete();
      } finally {
        signing = null;
      }
    }();

    var progressing = false;
    Future<void> inTurn(
      BlossomServerUrl server,
      Future<void> Function(Authorized authorized) requests, {
      bool resumed = false,
    }) async {
      var expiring = false;
      await _withSlot(
        server,
        resumed: resumed,
        unless: [stops.cancelled, unsigned],
        () async {
          if (_unreachableWait(record, server) case final wait?) {
            underway.remove(server);
            done.waiting[server] = wait;
            return;
          }
          expiring = _delivery.isExpiring(authorized);
          if (expiring) {
            // One that waited to mirror the blob waits for its turn again.
            underway.remove(server);
            unsent.add(server);
            return;
          }
          watchNetwork();
          underway.add(server);
          unsent.remove(server);
          if (!progressing) {
            progressing = true;
            _progress.start(key, authorized.size, [
              for (final target in targets)
                if (_unreachableWait(record, target) == null) target,
            ]);
          }
          try {
            await requests(authorized);
          } finally {
            // Before the slot goes to the next record, so that it skips a
            // server this one found unreachable.
            observe(server);
          }
        },
      );
      if (!expiring) return;
      await recordIfOnlyWaiting();
      if (!unsigned.isCompleted && _delivery.isExpiring(authorized)) {
        await signAgain();
      }
      return inTurn(server, requests, resumed: true);
    }

    final onlyWaits = !targets.any(_slots.isFree);
    final sends = _delivery.send(
      record,
      targets.toList(growable: false),
      authorized.size,
      stops,
      save,
      inTurn: inTurn,
      sources: () => _sourcesOf(record),
      onProgress: (server, bytes) => _progress.update(key, server, bytes),
    );
    try {
      await Future.wait([
        if (onlyWaits) recordIfOnlyWaiting(),
        for (final MapEntry(key: server, value: sent) in sends.entries)
          ended(server, sent),
      ]);
    } finally {
      if (progressing) _progress.end(key);
    }
    if (stops.cancelled.isCompleted) return;
    await _record(sending, done, network(), left: const {});
  }

  /// Records what [sending] has [done], while the servers of [left] still wait
  /// for a slot or are being sent the blob.
  Future<void> _record(
    Sending sending,
    _Unrecorded done,
    Network network, {
    required Set<BlossomServerUrl> left,
  }) {
    final error = done.error;
    final attempt = Attempt(
      waiting: done.waiting,
      sent: done.sent.toList(growable: false),
      saved: done.answers.keys.toSet(),
      denied: done.denied,
      error: error?.toString(),
      signerRefused:
          error is SignerRequestRejectedException ||
          error is SignerRequestCancelledException,
      blobMissing: error is MissingBlob,
      offline: network.offline,
      online: network.online,
      startedAt: done.startedAt,
    );
    return _store.update(
      sending.record.key,
      (current) => recordAttempt(
        current,
        attempt,
        now: _now(),
        elsewhere: {
          ...left,
          for (final other in sending.others) ...other.targets,
        },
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

  /// The wait of [server] if it is unreachable by now. One `reupload` forced
  /// is sent the blob of [record] all the same.
  ServerWait? _unreachableWait(QueuedUpload record, BlossomServerUrl server) =>
      record.forcedServers?.contains(server) ?? false
      ? null
      : _unreachable.waiting(server, _now());

  /// Runs [work] once an upload slot of [server] is free, unless one of
  /// [unless] completes first.
  Future<void> _withSlot(
    BlossomServerUrl server,
    Future<void> Function() work, {
    required List<Completer<void>> unless,
    required bool resumed,
  }) async {
    final acquiring = _slots.acquire(server, resumed: resumed);
    final release = await Future.any([
      acquiring,
      for (final end in unless) end.future.then((_) => null),
    ]);
    if (release == null) {
      unawaited(acquiring.then((release) => release()));
      return;
    }
    try {
      if (!unless.any((end) => end.isCompleted)) await work();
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
