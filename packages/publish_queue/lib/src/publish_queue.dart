import 'dart:async';
import 'dart:math';

import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_url_set/dostr_url_set.dart';

import 'attempt.dart';
import 'backoff.dart';
import 'connectivity.dart';
import 'cut_off_probes.dart';
import 'publish_queue_store.dart';
import 'publish_slots.dart';
import 'queue_store.dart';
import 'queued_publish.dart';
import 'relay_reachability.dart';
import 'relay_set_resolution.dart';
import 'unreachable_relays.dart';

/// Sends [event] to [relays] once and gives what each relay did with it, as
/// `RelayPublishes.publish` of dostr_core does. [account] is the account the
/// event was queued under, see [PublishQueue.publish].
///
/// It must complete: `RelayPublishes.publish` does once its timeout runs out.
/// A relay missing from the result counts as one that did not answer.
typedef PublishFn =
    Future<Map<RelayUrl, RelayPublishOutcome>> Function(
      Nip01Event event,
      List<RelayUrl> relays, {
      String? account,
    });

/// An offline-first queue of events to publish.
///
/// Contract:
///  - `publish(event, relaySet: ...)` persists the event before returning,
///    without touching the network.
///  - A [UrlSet] is resolved by the worker, once, then frozen into the
///    record's relays.
///  - Delivery is guaranteed in the eventual sense: the queue keeps retrying
///    each `pending` entry until every relay has accepted it, refused it for
///    good, or was cut off, and tries the relays cut off again from time to
///    time.
///  - Settled records are removed `removeSettledAfter` after they settled,
///    30 days by default. Null keeps them for `republish` until removed.
///    Explicit removal is available via `remove`, `removeSettled`,
///    `clearLocalAccountData` and `clearAllLocalData`.
class PublishQueue {
  final PublishFn _publishFn;
  final UrlListFn? _relayListFn;
  final QueueStore _store;
  final Duration _tickInterval;
  final Duration _initialBackoff;
  final Duration _maxBackoff;

  /// The longest wait the queue sets, see [waitOver].
  final Duration _longestWait;
  final int _maxUnreachableRounds;
  final Duration? _removeSettledAfter;
  final Random _random;
  final int Function() _now;
  final Stream<bool>? _onlineSignal;
  final bool _pauseWhileOffline;
  final PublishSlots _publishSlots;
  final void Function(Object error, StackTrace stackTrace)? _onError;
  late final UnreachableRelays _unreachable = UnreachableRelays(_longestWait);
  final Connectivity _connectivity = Connectivity();
  final CutOffProbes _probes;

  Timer? _tickTimer;
  StreamSubscription<bool>? _onlineSub;

  final Map<String, Future<void>> _inFlight = <String, Future<void>>{};

  /// Keys asked for an attempt while one was in flight.
  final Set<String> _requested = {};
  final Set<Future<void>> _scans = {};
  bool _disposed = false;
  final Completer<void> _disposal = Completer<void>();

  PublishQueue._({
    required PublishFn publishFn,
    required UrlListFn? relayListFn,
    required PublishQueueStore store,
    required Duration tickInterval,
    required Duration initialBackoff,
    required Duration maxBackoff,
    required int maxUnreachableRounds,
    required int maxConcurrentPublishes,
    required Duration? removeSettledAfter,
    required Stream<bool>? onlineSignal,
    required bool pauseWhileOffline,
    required void Function(Object error, StackTrace stackTrace)? onError,
    Random? random,
    int Function()? now,
  }) : _publishFn = publishFn,
       _relayListFn = relayListFn,
       _store = QueueStore(
         store,
         onUnreadable: onError ?? Zone.current.handleUncaughtError,
       ),
       _tickInterval = tickInterval,
       _initialBackoff = initialBackoff,
       _maxBackoff = maxBackoff,
       _longestWait = initialBackoff > maxBackoff ? initialBackoff : maxBackoff,
       _maxUnreachableRounds = maxUnreachableRounds,
       _removeSettledAfter = removeSettledAfter,
       _onlineSignal = onlineSignal,
       _pauseWhileOffline = pauseWhileOffline,
       _publishSlots = PublishSlots(maxConcurrentPublishes),
       _probes = CutOffProbes(maxBackoff),
       _onError = onError,
       _random = random ?? Random(),
       _now = now ?? (() => DateTime.now().millisecondsSinceEpoch) {
    if (maxUnreachableRounds <= 0) {
      throw ArgumentError.value(
        maxUnreachableRounds,
        'maxUnreachableRounds',
        'must be greater than zero',
      );
    }
    if (maxConcurrentPublishes <= 0) {
      throw ArgumentError.value(
        maxConcurrentPublishes,
        'maxConcurrentPublishes',
        'must be greater than zero',
      );
    }
  }

  /// A queue that sends with [publishFn], for tests or for callers who
  /// publish their own way.
  ///
  /// [store] keeps the records between runs, and serves this queue alone, see
  /// [PublishQueueStore].
  ///
  /// Pass [onlineSignal] to make the periodic retry loop connectivity-aware:
  /// while the latest emission is `false`, periodic ticks are no-ops, and the
  /// `false -> true` edge triggers an immediate retry pass. `retryNow()`
  /// always runs regardless of this signal.
  ///
  /// [maxUnreachableRounds] caps the online rounds in a row a relay may stay
  /// unreachable for one event. Once reached, that relay is cut off: treated
  /// as terminally failed for the event, and tried again every [maxBackoff]
  /// on one of the events that cut it off, until it answers an attempt of
  /// any event, which reopens it. An attempt counts as online when one of the
  /// queue's relays answered while it ran, or when [onlineSignal] said so
  /// both when it started and when it ended: without [onlineSignal], a relay
  /// is only cut off while other relays answer. Exceptions thrown by
  /// [publishFn] never count. An attempt [onlineSignal] shows offline is
  /// retried after [initialBackoff] without growing the backoff.
  ///
  /// [maxUnreachableRounds] also caps the attempts in a row a relay may ask
  /// for an identity that the auth policy of the event does not give
  /// (`RelayFailureKind.identityNotAllowed`). Once reached, that relay is cut
  /// off for the event alone, and tried again on it every [maxBackoff].
  ///
  /// A relay found unreachable while online is not tried again before its
  /// backoff runs out, whatever the event: the other events owed to it skip
  /// it meanwhile and take its count of unreachable rounds. So a dead relay
  /// is tried once a round, not once per event.
  ///
  /// [maxConcurrentPublishes] caps the attempts publishing at once. The others
  /// wait their turn, due entries in the order they were queued, so a backlog
  /// piled up offline goes out in order rather than all at once.
  ///
  /// [removeSettledAfter] removes each record once it settled longer ago, as
  /// [removeSettled] does, at each tick: 30 days by default. Null keeps the
  /// records until removed.
  ///
  /// The queue schedules with the wall clock of [now]. A wait that ends
  /// further ahead than the longer of [initialBackoff] and [maxBackoff] means
  /// the clock was set back, and is over.
  ///
  /// [relayListFn] resolves the relay lists a [UrlSet] refers to, such as
  /// `fetcherUrlListFn` of dostr_fetchers. Without it, only sets that need no
  /// lookup can be published. The queue puts no timeout on it: bound the
  /// network part yourself, and let a signer take as long as it needs.
  ///
  /// [onError] gets the errors of the work the queue does in the background,
  /// such as a write the store refuses: the record stays as last stored and
  /// is tried again. It also gets a [FormatException] for each stored record
  /// the queue cannot read, which it skips. Without it, they are uncaught
  /// errors of the zone.
  PublishQueue({
    required PublishFn publishFn,
    UrlListFn? relayListFn,
    required PublishQueueStore store,
    Duration tickInterval = const Duration(seconds: 30),
    Duration initialBackoff = const Duration(seconds: 5),
    Duration maxBackoff = const Duration(minutes: 30),
    int maxUnreachableRounds = 12,
    int maxConcurrentPublishes = 10,
    Duration? removeSettledAfter = const Duration(days: 30),
    Stream<bool>? onlineSignal,
    void Function(Object error, StackTrace stackTrace)? onError,
    Random? random,
    int Function()? now,
  }) : this._(
         publishFn: publishFn,
         relayListFn: relayListFn,
         store: store,
         tickInterval: tickInterval,
         initialBackoff: initialBackoff,
         maxBackoff: maxBackoff,
         maxUnreachableRounds: maxUnreachableRounds,
         maxConcurrentPublishes: maxConcurrentPublishes,
         removeSettledAfter: removeSettledAfter,
         onlineSignal: onlineSignal,
         pauseWhileOffline: true,
         onError: onError,
         random: random,
         now: now,
       );

  /// A queue that publishes through [relayManager], each attempt waiting
  /// [publishTimeout] for the relays, NIP-42 authentication aside.
  ///
  /// [authPolicyOf] gives the `AuthPolicy` of each publish from the event and
  /// the account it was queued under; null publishes as dostr_core does by
  /// default. Do not authenticate a gift wrap (kind 1059) as its sender: that
  /// tells the recipient's relay who wrote to them. Authenticate it as its
  /// one-time key, the `wrapSigner` of `GiftWrap.toGiftWrap` in `dostr_nip59`.
  ///
  /// Without [onlineSignal], the queue reads the network from the connections
  /// of [relayManager]: online once a public relay is connected, offline once
  /// every connection to one failed or dropped. Loopback, private, link-local
  /// and shared (CGNAT) addresses, and `localhost`, `.local`, `.internal` and
  /// `.home.arpa` hosts are left out, so a connected dev relay does not mask
  /// an outage. Since dostr_core closes idle connections, having none
  /// tells nothing, so this signal never pauses the periodic retries: it only
  /// keeps offline attempts from counting towards [maxUnreachableRounds].
  /// Pass the platform's connectivity as [onlineSignal] to pause them, as the
  /// default constructor does.
  ///
  /// The other parameters are those of the default constructor.
  factory PublishQueue.withDostr(
    RelayManager relayManager, {
    required PublishQueueStore store,
    UrlListFn? relayListFn,
    AuthPolicy? Function(Nip01Event event, String? account)? authPolicyOf,
    Duration publishTimeout = defaultPublishTimeout,
    Stream<bool>? onlineSignal,
    Duration tickInterval = const Duration(seconds: 30),
    Duration initialBackoff = const Duration(seconds: 5),
    Duration maxBackoff = const Duration(minutes: 30),
    int maxUnreachableRounds = 12,
    int maxConcurrentPublishes = 10,
    Duration? removeSettledAfter = const Duration(days: 30),
    void Function(Object error, StackTrace stackTrace)? onError,
  }) {
    final publishes = RelayPublishes(relayManager: relayManager);
    return PublishQueue._(
      publishFn: (event, relays, {account}) => publishes
          .publish(
            event,
            relays: relays,
            auth: authPolicyOf?.call(event, account),
            timeout: publishTimeout,
          )
          .done,
      relayListFn: relayListFn,
      store: store,
      tickInterval: tickInterval,
      initialBackoff: initialBackoff,
      maxBackoff: maxBackoff,
      maxUnreachableRounds: maxUnreachableRounds,
      maxConcurrentPublishes: maxConcurrentPublishes,
      removeSettledAfter: removeSettledAfter,
      onlineSignal:
          onlineSignal ??
          publicRelayReachability(relayManager.relayConnectivityChanges),
      pauseWhileOffline: onlineSignal != null,
      onError: onError,
    );
  }

  /// Persists [event] for delivery, then fires the first attempt in the
  /// background. The returned [QueuedPublish] reflects the persisted state,
  /// not the attempt outcome. [event] must be signed: the queue never signs.
  /// It must not be ephemeral (kind 20000 to 29999), since relays do not keep
  /// it for later, nor past its NIP-40 expiration.
  ///
  /// A [relaySet] that needs a lookup is stored unresolved and resolved by the
  /// worker, so this call never waits on the network. One that needs no lookup
  /// is resolved here and must yield at least one ws or wss relay url; the
  /// others are dropped. A Blossom leaf throws [ArgumentError]: it names
  /// servers, not relays.
  ///
  /// [account] is the pubkey of the local account the entry is queued under,
  /// so it can later be dropped by [clearLocalAccountData], and is handed to
  /// the [PublishFn]. It need not be `event.pubkey`: for a gift wrap (kind
  /// 1059) it is the real sender, not the event's ephemeral key. Leave it
  /// `null` and the entry is unattributed: retried like any other, but never
  /// removed by an account-scoped clear.
  ///
  /// Records are keyed by `(event.id, account)`. If one with the same pair
  /// already exists, the new relays are merged into it and it is rescheduled
  /// for an immediate attempt, its backoff reset: explicit relays join its
  /// relay list, a set that needs a lookup is resolved and its relays joined.
  /// The relays it cut off are tried again from the first round. The event
  /// payload is *not* overwritten; the original event wins. A record stopped
  /// by [cancel] is reopened. The same event queued under a different
  /// [account] is a separate record.
  ///
  /// For a replaceable or addressable [event], relays only keep the latest
  /// version. So a pending record of an older version waits while newer
  /// versions, whatever their [account], are headed to every relay it owes,
  /// and becomes [QueuedPublishStatus.superseded] once they hold them all. It
  /// goes out if a newer version does not reach one of them. This holds for a
  /// version older than one already in the store too, and [publish] reopens a
  /// superseded record.
  ///
  /// A NIP-09 deletion request (kind 5) cancels the pending records, whatever
  /// their [account], of the events relays delete for it: those it names by
  /// id, signed by its signer or, for a gift wrap, addressed to its signer by
  /// their `p` tag, and the versions up to its `created_at` of the addresses
  /// it names, by its signer. It also drops the push [republish] queued on
  /// them. An event queued while a deletion request of it is in the store,
  /// not cancelled, is stored cancelled. [QueuedPublish.deletedBy] names the
  /// request.
  Future<QueuedPublish> publish(
    Nip01Event event, {
    required UrlSet relaySet,
    String? account,
  }) async {
    _ensureNotDisposed();
    if (event.sig == null) {
      throw ArgumentError.value(event.id, 'event', 'must be signed');
    }
    if (EventKindClassification.isEphemeralKind(event.kind)) {
      throw ArgumentError.value(
        event.id,
        'event',
        'is ephemeral, relays do not keep it',
      );
    }
    final now = _now();
    if (hasExpired(event, now)) {
      throw ArgumentError.value(event.id, 'event', 'has expired');
    }
    if (relaySet.kinds.contains(UrlListKind.blossom)) {
      throw ArgumentError.value(
        relaySet,
        'relaySet',
        'reads Blossom server lists',
      );
    }
    if (relaySet.needsLookup && _relayListFn == null) {
      throw StateError('this relaySet needs a relayListFn to resolve');
    }
    final key = QueuedPublish.keyFor(eventId: event.id, account: account);

    var reopened = const <RelayUrl>[];
    final stored = await _store.put(key, now: now, (current) async {
      reopened = current == null ? const [] : cutOffRelays(current);
      final existing = reopened.isEmpty
          ? current
          : reopen(current!, reopened, now);
      if (relaySet.needsLookup) {
        final pending = existing?.pendingRelaySet;
        return existing?.copyWith(
              pendingRelaySet: pending == null
                  ? relaySet
                  : joinRelaySets(pending, relaySet),
              resolutionAttempts: 0,
              clearResolutionError: true,
              onlineFailures: 0,
              nextAttemptAt: now,
              clearSuperseded: true,
              clearCancelled: true,
            ) ??
            newQueuedPublish(
              event,
              account: account,
              relays: const [],
              pendingRelaySet: relaySet,
              now: now,
            );
      }
      final resolved = await resolveUrlSet(relaySet, _noLookup) as UrlsResolved;
      final relays = relayUrls(resolved.urls);
      if (relays.isEmpty) {
        throw ArgumentError.value(relaySet, 'relaySet', 'has no relay');
      }
      if (existing == null) {
        return newQueuedPublish(
          event,
          account: account,
          relays: relays,
          now: now,
        );
      }
      final mergedRelays = relayUrls([...existing.relays, ...relays]);
      // Terminal timestamps are monotonic facts, but adding a relay that is
      // not already covered by that terminal state reopens the entry.
      final fullyAcked = mergedRelays.every(existing.ackedRelays.contains);
      final fullySettled = mergedRelays.every(
        (relay) =>
            existing.ackedRelays.contains(relay) ||
            existing.terminalErrors.containsKey(relay),
      );
      return existing.copyWith(
        relays: mergedRelays,
        onlineFailures: 0,
        nextAttemptAt: now,
        clearDelivered: !fullyAcked,
        clearFailed: !fullyAcked && !fullySettled,
        clearSuperseded: true,
        clearCancelled: true,
      );
    });
    for (final relay in reopened) {
      _unreachable.forget(relay);
      _probes.forgetRelay(relay);
    }
    _probes.forgetRecord(stored.key);
    _request(stored.key);
    return stored;
  }

  static Future<UrlListLookup> _noLookup(String _, UrlListKind _) =>
      throw StateError('explicit relay sets never look up a relay list');

  /// Re-pushes a queued event without rewriting its delivery history.
  ///
  /// `ackedRelays` is monotonic and append-only over an entry's lifetime:
  /// a relay that has confirmed receipt stays confirmed forever. `republish`
  /// never clears acks; it sets a one-shot `forcedRelays` override that the
  /// next attempt consumes.
  ///
  /// - `relay == null`: schedules an immediate attempt that pushes to every
  ///   relay in the entry's `relays` list, including those already acked.
  ///   `deliveredAt` is preserved.
  /// - `relay != null`: adds [relay] to the entry's `relays` list if absent,
  ///   schedules an immediate one-shot push to that single relay. If the
  ///   relay is new, `deliveredAt` is cleared (the entry can no longer claim
  ///   100% delivery until the new relay acks) and the backoff is reset;
  ///   otherwise both are preserved. Throws an [ArgumentError] when it is not
  ///   a ws or wss url.
  ///
  /// The attempt also retries the relays a pending record still owes, as any
  /// attempt does.
  ///
  /// A superseded or cancelled record still gets this one push, but keeps its
  /// status. An event past its NIP-40 expiration gets none.
  ///
  /// [account] selects which record to republish, matching the value passed
  /// to [publish]. Returns `null` if no such record exists.
  Future<QueuedPublish?> republish(
    String eventId, {
    String? account,
    String? relay,
  }) async {
    _ensureNotDisposed();
    final RelayUrl? relayUrl;
    if (relay == null) {
      relayUrl = null;
    } else {
      relayUrl =
          RelayUrl.tryParse(relay) ??
          (throw ArgumentError.value(relay, 'relay', 'is not a relay url'));
    }
    final now = _now();
    final key = QueuedPublish.keyFor(eventId: eventId, account: account);
    final updated = await _store.update(key, (current) {
      if (relayUrl == null) {
        return current.copyWith(
          forcedRelays: List<RelayUrl>.from(current.relays),
          pushes: current.pushes + 1,
          nextAttemptAt: now,
        );
      }
      final isNew = !current.relays.contains(relayUrl);
      final relays = isNew ? [...current.relays, relayUrl] : current.relays;
      return current.copyWith(
        relays: relays,
        forcedRelays: [relayUrl],
        pushes: current.pushes + 1,
        onlineFailures: isNew ? 0 : null,
        nextAttemptAt: now,
        clearDelivered: isNew,
        clearFailed: isNew,
      );
    });
    if (updated != null) _request(key);
    return updated;
  }

  /// Stops the retries of a pending record: it becomes
  /// [QueuedPublishStatus.cancelled], leaves [watchPending] and stays in
  /// [listAll].
  /// Its unresolved relay set and any push queued by [republish] are dropped.
  /// A delivered, failed or superseded record keeps its status and only loses
  /// a queued [republish] push.
  ///
  /// An attempt already in flight still completes and records its acks. Relays
  /// that acked keep the event; cancelling does not delete it from them.
  /// Calling [publish] again for the same record reopens it.
  ///
  /// [account] selects which record to cancel, matching the value passed to
  /// [publish]. Returns `null` if no such record exists.
  Future<QueuedPublish?> cancel(String eventId, {String? account}) async {
    _ensureNotDisposed();
    final key = QueuedPublish.keyFor(eventId: eventId, account: account);
    return _store.update(key, (current) => cancelled(current, _now()));
  }

  /// Triggers an immediate scan for due entries. Safe to call repeatedly;
  /// in-flight attempts are not duplicated.
  Future<void> retryNow() async {
    _ensureNotDisposed();
    await _tick();
  }

  /// Returns the currently persisted record for `(eventId, account)`, or
  /// `null` if none exists.
  Future<QueuedPublish?> get(String eventId, {String? account}) =>
      _store.get(QueuedPublish.keyFor(eventId: eventId, account: account));

  /// Live snapshot of the record for `(eventId, account)`. Emits `null`
  /// if/while the record is absent. Ends once the queue is disposed.
  Stream<QueuedPublish?> watch(String eventId, {String? account}) =>
      _store.watch(QueuedPublish.keyFor(eventId: eventId, account: account));

  /// Live snapshot of every record that still has retryable relays, across all
  /// accounts, in the order they were queued. Filter on
  /// [QueuedPublish.account] for a single account. Ends once the queue is
  /// disposed.
  Stream<List<QueuedPublish>> watchPending() => _store.watchPending();

  /// One-shot read of every record in the store, delivered or not, across all
  /// accounts, in the order they were queued.
  Future<List<QueuedPublish>> listAll() => _store.findAll();

  /// Removes the record for `(eventId, account)`, settled or not, and returns
  /// it, or `null` if none exists. A pending record is dropped for good. An
  /// attempt in flight still completes, but records nothing. A stored record
  /// the queue could not read is removed too, and gives `null`.
  Future<QueuedPublish?> remove(String eventId, {String? account}) async {
    _ensureNotDisposed();
    return _store.delete(
      QueuedPublish.keyFor(eventId: eventId, account: account),
    );
  }

  /// Removes the records that settled before [settledBefore], across all
  /// accounts: delivered, failed, superseded or cancelled before that date
  /// (see [QueuedPublish.settledAt]), unless a [republish] push is still
  /// queued. Pending records stay.
  Future<void> removeSettled({required DateTime settledBefore}) async {
    _ensureNotDisposed();
    await _store.deleteSettled(
      settledBefore: settledBefore.millisecondsSinceEpoch,
    );
  }

  /// Removes every entry queued under [account], delivered or
  /// not. Pending entries are dropped for good and will never be retried.
  /// Entries queued without an account (see [publish]) are left untouched;
  /// use [clearAllLocalData] to remove those. The stored records of
  /// [account] the queue could not read are removed too.
  ///
  /// Safe to call while attempts are in flight: the write of a concurrent
  /// attempt no-ops once the record is gone, so it cannot resurrect a cleared
  /// entry. Calls take effect in the order they are made: a [publish] called
  /// before the clear is cleared with it.
  Future<void> clearLocalAccountData({required String account}) async {
    _ensureNotDisposed();
    await _store.deleteByAccount(account);
  }

  /// Removes every entry, all accounts and unattributed entries
  /// included, and the stored records the queue could not read.
  Future<void> clearAllLocalData() async {
    _ensureNotDisposed();
    await _store.deleteAll();
  }

  /// Starts the periodic retry timer and replays anything already due.
  /// Also subscribes to the online signal. Idempotent: calling it more than
  /// once is a no-op.
  void start() {
    _ensureNotDisposed();
    if (_tickTimer != null) return;
    _tickTimer = Timer.periodic(_tickInterval, (_) => _periodicTick());
    if (_onlineSignal != null && _onlineSub == null) {
      _onlineSub = _onlineSignal.listen(_handleOnlineChange);
    }
    // Until the signal emits, the queue behaves as if it had none.
    _periodicTick();
  }

  /// Stops the retry timer and the online signal subscription, then waits for
  /// the writes to the store, so the caller can safely close the database
  /// behind it. An attempt still waiting on the network, or a relay set
  /// resolution waiting on a signer, is abandoned without writing. The
  /// streams of [watch] and [watchPending] end.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _disposal.complete();
    _tickTimer?.cancel();
    _tickTimer = null;
    await _onlineSub?.cancel();
    _onlineSub = null;
    await Future.wait(_scans.toList());
    await Future.wait(_inFlight.values.toList());
    await _store.idle;
    await _store.close();
  }

  void _handleOnlineChange(bool online) {
    if (_disposed) return;
    final wasOffline = _connectivity.knownOffline;
    _connectivity.signal = online;
    if (wasOffline && online) {
      _unreachable.clear();
      _probes.forgetRelays();
      _background(_tick());
    }
  }

  void _periodicTick() {
    if (_disposed) return;
    if (_removeSettledAfter case final after?) {
      final settledBefore = _now() - after.inMilliseconds;
      _background(_store.deleteSettled(settledBefore: settledBefore));
    }
    if (_pauseWhileOffline && _connectivity.knownOffline) return;
    _background(_tick());
  }

  Future<void> _tick() {
    if (_disposed) return Future.value();
    final scan = _attemptDue();
    _scans.add(scan);
    return scan.whenComplete(() => _scans.remove(scan));
  }

  Future<void> _attemptDue() async {
    final now = _now();
    final due = await _store.findDue(now: now, longestWait: _longestWait);
    for (final record in due) {
      if (_disposed) return;
      _background(_attempt(record.key));
    }
    if (!_connectivity.knownOffline) _probeCutOff(now);
  }

  /// Tries each relay cut off as unreachable whose wait is over on the oldest
  /// record that cut it off and has no attempt in flight, and the relays each
  /// record cut off for asking an identity once their wait is over.
  void _probeCutOff(int now) {
    final relays = _store.cutOff();
    final records = _store.identityCutOff();
    _probes.retain(relays.keys, [for (final record in records) record.key]);
    for (final MapEntry(key: relay, value: keys) in relays.entries) {
      if (_disposed) return;
      if (!_probes.relayDue(relay, now) ||
          _unreachable.waiting(relay, now) != null) {
        continue;
      }
      final key = keys.where((key) => !_inFlight.containsKey(key)).firstOrNull;
      if (key == null) continue;
      _background(_probes.tryRelay(relay, () => _probe(key, [relay])));
    }
    for (final record in records) {
      if (_disposed) return;
      if (_inFlight.containsKey(record.key) ||
          !_probes.takeRecord(record.key, record.lastAttemptAt, now)) {
        continue;
      }
      _background(_probe(record.key, record.identityCutOff));
    }
  }

  /// Attempts the record at [key] now, or once the attempt in flight for it
  /// is done.
  void _request(String key) {
    if (_inFlight.containsKey(key)) {
      _requested.add(key);
    } else {
      _background(_attempt(key));
    }
  }

  void _background(Future<void> work) =>
      unawaited(work.then((_) {}, onError: _onError));

  /// [future], or null once the queue is disposed.
  Future<T?> _untilDisposed<T extends Object>(Future<T> future) =>
      Future.any([future, _disposal.future.then((_) => null)]);

  Future<void> _attempt(String key) => _exclusively(key, () async {
    var record = await _store.get(key);
    if (record == null ||
        await _expireIfDue(record) ||
        await _leftToNewerVersions(record)) {
      return;
    }
    if (record.pendingRelaySet != null) {
      record = await _resolvePendingRelaySet(record);
      if (record == null || await _leftToNewerVersions(record)) return;
    }
    await _withSlot(() => _push(key));
  });

  /// Sends the record at [key] to [relays] alone, relays it cut off, to learn
  /// whether they take the event now.
  Future<void> _probe(String key, List<RelayUrl> relays) =>
      _exclusively(key, () => _withSlot(() => _push(key, probe: relays)));

  /// Runs [work] on the record at [key], unless work on it is in flight. A
  /// [_request] made meanwhile attempts the record once [work] is done.
  Future<void> _exclusively(String key, Future<void> Function() work) async {
    if (_disposed || _inFlight.containsKey(key)) return;
    final completer = Completer<void>();
    _inFlight[key] = completer.future;
    try {
      await work();
    } finally {
      _inFlight.remove(key);
      completer.complete();
      if (_requested.remove(key)) _request(key);
    }
  }

  /// Runs [work] once a publish slot is free, unless the queue is disposed
  /// first.
  Future<void> _withSlot(Future<void> Function() work) async {
    final release = await _untilDisposed(_publishSlots.acquire());
    if (release == null) return;
    try {
      await work();
    } finally {
      release();
    }
  }

  /// Whether the event of [record] is past its NIP-40 expiration, in which
  /// case the record is settled without sending it.
  Future<bool> _expireIfDue(QueuedPublish record) async {
    final now = _now();
    if (!hasExpired(record.event, now)) return false;
    await _store.update(record.key, (current) => expire(current, now));
    return true;
  }

  /// Whether [record] is left to the newer versions of its event instead of
  /// being sent: they are headed to every relay it owes, or hold them all and
  /// it is superseded.
  Future<bool> _leftToNewerVersions(QueuedPublish record) async {
    switch (_store.coverage(record)) {
      case Coverage.none:
        return false;
      case Coverage.headedTo:
        return true;
      case Coverage.held:
        await _store.supersede(record.key, _now());
        return true;
    }
  }

  /// Pushes the record at [key] to the relays it is owed and to those
  /// `republish` forced, or to [probe] alone, relays it cut off. Records
  /// what each relay did, then reopens the records cut off on the relays that
  /// answered.
  Future<void> _push(String key, {List<RelayUrl>? probe}) async {
    final record = await _store.get(key);
    if (record == null || await _expireIfDue(record)) return;
    final forced = probe == null ? record.forcedRelays : null;
    final pending = record.status == QueuedPublishStatus.pending;
    final List<RelayUrl> probed;
    if (probe != null) {
      final cutOff = cutOffRelays(record);
      probed = [
        for (final relay in probe)
          if (cutOff.contains(relay)) relay,
      ];
      if (probed.isEmpty) return;
    } else if (!pending && forced == null) {
      return;
    } else {
      probed = const [];
    }

    final owed = probe == null && pending
        ? record.remainingRelays
        : const <RelayUrl>[];
    final startedAt = _now();
    final waiting = <RelayUrl, UnreachableRelay>{
      for (final relay in owed)
        if (forced == null || !forced.contains(relay))
          relay: ?_unreachable.waiting(relay, startedAt),
    };
    final sent = {
      ...probed,
      ...?forced,
      for (final relay in owed)
        if (!waiting.containsKey(relay)) relay,
    }.toList(growable: false);
    final push = forced == null ? null : record.pushes;
    if (sent.isEmpty && waiting.isEmpty) {
      await _store.update(key, (current) => settle(current, push, _now()));
      return;
    }

    final startedOnline = _connectivity.signal;
    final answersBefore = _connectivity.answers;
    var outcomes = const <RelayUrl, RelayPublishOutcome>{};
    String? publishError;
    if (sent.isNotEmpty) {
      try {
        final result = await _untilDisposed(
          _publishFn(record.event, sent, account: record.account),
        );
        if (result == null) return;
        outcomes = {
          for (final MapEntry(:key, :value) in result.entries)
            ?RelayUrl.tryParse(key): value,
        };
      } catch (e) {
        if (_disposed) return;
        publishError = e.toString();
      }
    }
    final answeredAt = _now();
    final answered = [
      for (final relay in sent)
        if (isAnswer(outcomes[relay])) relay,
    ];
    if (answered.isNotEmpty) _connectivity.answered();
    final (:online, :offline) = _connectivity.during(
      answersBefore: answersBefore,
      startedOnline: startedOnline,
    );
    final unreachableRounds = <RelayUrl, int>{};
    for (final relay in sent) {
      final outcome = outcomes[relay];
      if (isAnswer(outcome)) {
        _unreachable.forget(relay);
        _probes.forgetRelay(relay);
      } else {
        if (online && isUnreachable(outcome, publishError)) {
          unreachableRounds[relay] = _unreachable.failed(
            relay,
            retryableError(outcome, publishError),
            answeredAt,
            _backoff,
          );
        }
        if (probed.contains(relay)) _probes.relaySilent(relay, answeredAt);
      }
    }

    final attempt = Attempt(
      forced: forced,
      push: push,
      owed: owed,
      waiting: waiting,
      sent: sent,
      outcomes: outcomes,
      unreachableRounds: unreachableRounds,
      publishError: publishError,
      offline: offline,
      startedAt: startedAt,
    );
    await _store.update(
      key,
      (current) => recordAttempt(
        current,
        attempt,
        now: _now(),
        maxUnreachableRounds: _maxUnreachableRounds,
        initialBackoff: _initialBackoff,
        backoff: _backoff,
      ),
    );
    if (answered.isEmpty) return;
    for (final reopened in await _store.reopenCutOff(answered, now: _now())) {
      _request(reopened);
    }
  }

  Duration _backoff(int attempts) => computeBackoff(
    attempts: attempts,
    initial: _initialBackoff,
    max: _maxBackoff,
    random: _random,
  );

  /// Resolves [record]'s pending relay set and freezes the result. Returns the
  /// resolved record, or `null` when the set stays pending: a lookup was
  /// unavailable, or `publish` changed the set meanwhile.
  Future<QueuedPublish?> _resolvePendingRelaySet(QueuedPublish record) async {
    final set = record.pendingRelaySet!;
    final resolution = await _untilDisposed(resolveRelaySet(set, _relayListFn));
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
    );
    if (updated == null || updated.pendingRelaySet != null) return null;
    return updated;
  }

  void _ensureNotDisposed() {
    if (_disposed) {
      throw StateError('the PublishQueue was disposed');
    }
  }
}
