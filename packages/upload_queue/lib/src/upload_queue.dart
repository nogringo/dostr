import 'dart:async';
import 'dart:math';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:http/http.dart' as http;

import 'backoff.dart';
import 'blossom_http.dart' as blossom;
import 'queue_store.dart';
import 'queued_upload.dart';
import 'server_set_resolution.dart';
import 'sync_report.dart';
import 'upload_queue_store.dart';
import 'upload_slots.dart';

/// The holder an `UploadQueue` pins pending blobs under in its
/// `BlossomCache`, unless given another one.
const defaultPinHolder = 'dostr_upload_queue';

final _sha256Hex = RegExp(r'^[0-9a-f]{64}$');

/// An offline-first queue of Blossom uploads.
///
/// Contract:
///  - `upload(sha256: ..., serverSet: ...)` and `enqueue(...)` persist the
///    record in the [UploadQueueStore] before returning, without touching
///    the network; only `upload` attempts it right away. The blob must
///    already be in the [BlossomCache], where the queue pins it while the
///    record is pending.
///  - A [UrlSet] is resolved by the worker, once, then frozen into the
///    record's servers.
///  - Delivery is guaranteed in the eventual sense: the queue keeps retrying
///    each `pending` record until every server has accepted the blob or
///    refused it for good, with an HTTP 413 or 415.
///  - Records are never removed on their own: `remove`,
///    `clearLocalAccountData` and `clearAllLocalData` remove them.
///  - A record queued under an account is signed by that account on every
///    attempt, and waits rather than being signed by anyone else while that
///    account cannot sign. A record queued under none is signed by a
///    throwaway key.
///  - The queue talks to the servers itself: BUD-06 `HEAD /upload`, then
///    BUD-02 `PUT /upload`, authorized by a kind 24242 event, which the later
///    attempts of a record queued under an account reuse for 12 hours.
///  - Neither the signature nor the upload has a timeout: a remote signer may
///    wait on its user, and a slow link may take hours. An upload ends when
///    the network fails it, or when `remove`, a `clear*` method or `dispose`
///    aborts it. Each server's answer is saved as soon as it comes back.
class UploadQueue {
  final BlossomCache _cache;
  final QueueStore _store;
  final AuthAccounts? _accounts;
  final LocalSignerFactory? _signerFactory;
  final UrlListFn? _serverListFn;
  final http.Client _httpClient;
  final bool _ownsHttpClient;
  final Stream<bool>? _onlineSignal;
  final String _pinHolder;
  final Duration _tickInterval;
  final Duration _initialBackoff;
  final Duration _maxBackoff;

  /// The longest wait the queue sets, see [waitOver].
  final Duration _longestWait;
  final int _checkUploadMinSize;
  final Duration _checkUploadTimeout;
  final UploadSlots _slots;
  final void Function(Object error, StackTrace stackTrace)? _onError;
  final Random _random;
  final int Function() _now;

  Timer? _tickTimer;
  StreamSubscription<bool>? _onlineSub;
  bool _online = true;

  final Map<String, Future<void>> _inFlight = {};

  /// Completed to abort the attempt in flight for a key.
  final Map<String, Completer<void>> _cancellations = {};

  /// Keys asked for an attempt while one was in flight.
  final Set<String> _requested = {};

  /// Keys `enqueue` or `reupload` made due while an attempt was in flight, so
  /// that the attempt does not put them off by a backoff.
  final Set<String> _madeDue = {};
  final Set<Future<void>> _scans = {};

  /// The authorization the attempts of each record reuse, by key.
  final Map<String, _Authorization> _authorizations = {};
  bool _disposed = false;

  /// A queue that keeps its records in [store] and reads the blobs from
  /// [cache].
  ///
  /// [store] serves this queue alone, see [UploadQueueStore]. The queue pins
  /// each pending blob in [cache] under [pinHolder], followed by `:` and the
  /// record's account when it has one, so each record owns one pin. Keep
  /// [pinHolder] stable across restarts, and give each queue sharing a cache
  /// its own.
  ///
  /// [accounts] signs the records queued under an account: each attempt is
  /// signed by `accounts.getAccount(account)`, whoever is logged in. Without
  /// it, queuing under an account throws a [StateError]. A record whose
  /// account is missing or cannot sign waits untouched until it can.
  /// [signerFactory] makes the throwaway key each attempt of a record queued
  /// under no account signs with: without it, queuing such a record throws a
  /// [StateError].
  ///
  /// [serverListFn] resolves the server lists a [UrlSet] refers to, such as
  /// `fetcherUrlListFn` of dostr_fetchers. Without it, only sets that need no
  /// lookup can be queued. The queue puts no timeout on it: bound the network
  /// part yourself, and let a signer take as long as it needs.
  ///
  /// Requests go through [httpClient], which stays the caller's to close.
  /// Without one the queue opens its own and closes it on [dispose].
  ///
  /// Pass [onlineSignal] to make the periodic retries connectivity-aware:
  /// while its latest value is `false`, periodic ticks are no-ops, and the
  /// `false -> true` edge triggers an immediate retry pass. [retryNow] and
  /// [sync] always run regardless of it. Without it, the queue assumes it is
  /// online.
  ///
  /// [maxConcurrentUploads] caps the attempts at once. The others wait their
  /// turn. An attempt streams its blob to each server with
  /// [BlossomCache.getStream], so it holds the blob in memory only when the
  /// cache or the HTTP client does: in a browser, `package:http` reads each
  /// request body whole.
  ///
  /// Blobs of at least [checkUploadMinSize] bytes are first checked with
  /// BUD-06 (`HEAD /upload`), so a server that refuses one for good never
  /// receives its bytes. The check is only a hint: when it fails, gets no
  /// answer within [checkUploadTimeout], or a server does not support it, the
  /// upload goes ahead.
  ///
  /// The queue schedules with the wall clock of [now]. A wait that ends
  /// further ahead than the longer of [initialBackoff] and [maxBackoff] means
  /// the clock was set back, and is over.
  ///
  /// [onError] gets the errors of the work the queue does in the background,
  /// such as a write the store refuses: the record stays as last stored and
  /// is tried again. It also gets a [FormatException] for each stored record
  /// the queue cannot read, which it skips. Without it, they are uncaught
  /// errors of the zone.
  UploadQueue({
    required BlossomCache cache,
    required UploadQueueStore store,
    AuthAccounts? accounts,
    LocalSignerFactory? signerFactory,
    UrlListFn? serverListFn,
    http.Client? httpClient,
    Stream<bool>? onlineSignal,
    String pinHolder = defaultPinHolder,
    Duration tickInterval = const Duration(seconds: 30),
    Duration initialBackoff = const Duration(seconds: 5),
    Duration maxBackoff = const Duration(minutes: 30),
    int maxConcurrentUploads = 4,
    int checkUploadMinSize = 1024 * 1024,
    Duration checkUploadTimeout = const Duration(seconds: 30),
    void Function(Object error, StackTrace stackTrace)? onError,
    Random? random,
    int Function()? now,
  }) : _cache = cache,
       _store = QueueStore(
         store,
         onUnreadable: onError ?? Zone.current.handleUncaughtError,
       ),
       _accounts = accounts,
       _signerFactory = signerFactory,
       _serverListFn = serverListFn,
       _httpClient = httpClient ?? http.Client(),
       _ownsHttpClient = httpClient == null,
       _onlineSignal = onlineSignal,
       _pinHolder = pinHolder,
       _tickInterval = tickInterval,
       _initialBackoff = initialBackoff,
       _maxBackoff = maxBackoff,
       _longestWait = initialBackoff > maxBackoff ? initialBackoff : maxBackoff,
       _checkUploadMinSize = checkUploadMinSize,
       _checkUploadTimeout = checkUploadTimeout,
       _slots = UploadSlots(maxConcurrentUploads),
       _onError = onError,
       _random = random ?? Random(),
       _now = now ?? (() => DateTime.now().millisecondsSinceEpoch) {
    if (maxConcurrentUploads <= 0) {
      throw ArgumentError.value(
        maxConcurrentUploads,
        'maxConcurrentUploads',
        'must be greater than zero',
      );
    }
  }

  /// Same as [enqueue], then fires the first attempt in the background. The
  /// returned [QueuedUpload] reflects the persisted state, not the attempt
  /// outcome.
  Future<QueuedUpload> upload({
    required String sha256,
    required UrlSet serverSet,
    String? contentType,
    String? account,
  }) async {
    final record = await enqueue(
      sha256: sha256,
      serverSet: serverSet,
      contentType: contentType,
      account: account,
    );
    _request(record.key);
    return record;
  }

  /// Persists a record for the blob [sha256], to be delivered to every server
  /// [serverSet] resolves to, without attempting it.
  ///
  /// [sha256] is the blob's hash in lowercase hex, as the queue sends it: the
  /// queue never hashes. The blob must already be in the [BlossomCache] under
  /// it, or this throws a [StateError]. While the record is pending, the
  /// queue pins the blob under its own holder, and releases that pin once the
  /// record settles. Pins held by anyone else are untouched.
  ///
  /// [serverSet] lists servers with [UrlSet.explicit], or describes them to
  /// look up later, such as
  /// `UrlSet.fallback([UrlSet.blossom(pubkey), UrlSet.explicit(defaults)])`.
  /// Only Blossom leaves are accepted: a relay leaf throws an [ArgumentError],
  /// and so does a set that needs no lookup but yields no server url
  /// `BlossomServerUrl.tryParse` accepts. The others are dropped.
  ///
  /// A set that needs a lookup is stored as is and resolved by the worker,
  /// once: the servers it yields are frozen into [QueuedUpload.servers].
  /// Until then the record stays pending and nothing is uploaded. A lookup
  /// that is unavailable, or a set that yields no server at all, is retried
  /// with backoff and reported in [QueuedUpload.resolutionError].
  ///
  /// The record is due at once, so the next periodic tick, [retryNow] or
  /// [sync] sends it. Without [start] only the last two do, which suits apps
  /// that send on demand, such as a CLI with a `sync` command.
  ///
  /// [account] binds the record to the local account of that pubkey: every
  /// attempt is signed by it, and [clearLocalAccountData] removes the record.
  /// Leave it null and every attempt is signed by a throwaway key.
  ///
  /// Records are keyed by `(sha256, account)`. If one with the same pair
  /// already exists, the servers [serverSet] lists are merged into it, a set
  /// to look up joins its pending one, and it becomes due at once. A server
  /// that refused the blob for good stays refused: [reupload] tries it again.
  Future<QueuedUpload> enqueue({
    required String sha256,
    required UrlSet serverSet,
    String? contentType,
    String? account,
  }) async {
    _ensureNotDisposed();
    if (!_sha256Hex.hasMatch(sha256)) {
      throw ArgumentError.value(
        sha256,
        'sha256',
        'is not a lowercase hex sha256',
      );
    }
    final relayKinds = serverSet.kinds.difference({UrlListKind.blossom});
    if (relayKinds.isNotEmpty) {
      throw ArgumentError.value(
        serverSet,
        'serverSet',
        'reads relay lists (${relayKinds.map((k) => k.name).join(', ')})',
      );
    }
    final pendingSet = serverSet.needsLookup ? serverSet : null;
    if (pendingSet != null && _serverListFn == null) {
      throw StateError('this serverSet needs a serverListFn to resolve');
    }
    if (account != null && _accounts == null) {
      throw StateError('an account needs accounts to sign as it');
    }
    if (account == null && _signerFactory == null) {
      throw StateError(
        'an upload without an account needs a signerFactory for its '
        'throwaway keys',
      );
    }
    final servers = pendingSet != null
        ? const <BlossomServerUrl>[]
        : serverUrls(
            (await resolveUrlSet(serverSet, _noLookup) as UrlsResolved).urls,
          );
    if (pendingSet == null && servers.isEmpty) {
      throw ArgumentError.value(serverSet, 'serverSet', 'has no server');
    }
    final descriptor = await _cache.head(sha256);
    if (descriptor == null) {
      throw StateError(
        'blob $sha256 is not in the cache: put it there before queuing it',
      );
    }

    final key = QueuedUpload.keyFor(sha256: sha256, account: account);
    final holder = _holderFor(account);
    var pinned = false;
    try {
      return await _store.put(key, afterStored: _keepDue, (existing) async {
        final record = _merged(
          existing,
          sha256: sha256,
          account: account,
          contentType: contentType ?? descriptor.type,
          servers: servers,
          pendingSet: pendingSet,
          now: _now(),
        );
        if (record.status == QueuedUploadStatus.pending) {
          pinned = await _cache.pin(sha256, by: holder);
        }
        return record;
      });
    } catch (_) {
      if (pinned) await _cache.unpin(sha256, by: holder);
      rethrow;
    }
  }

  static QueuedUpload _merged(
    QueuedUpload? existing, {
    required String sha256,
    required String? account,
    required String? contentType,
    required List<BlossomServerUrl> servers,
    required UrlSet? pendingSet,
    required int now,
  }) {
    if (existing == null) {
      return newQueuedUpload(
        sha256: sha256,
        account: account,
        contentType: contentType,
        servers: servers,
        pendingServerSet: pendingSet,
        now: now,
      );
    }
    final pending = existing.pendingServerSet;
    final merged = existing.copyWith(
      servers: serverUrls([...existing.servers, ...servers]),
      contentType: existing.contentType == null ? contentType : null,
      pendingServerSet: pending == null || pendingSet == null
          ? pending ?? pendingSet
          : joinServerSets(pending, pendingSet),
      resolutionAttempts: pendingSet == null ? null : 0,
      clearResolutionError: pendingSet != null,
      nextAttemptAt: now,
    );
    return merged.answeredByAll
        ? merged.copyWith(deliveredAt: merged.deliveredAt ?? now)
        : merged.copyWith(clearDelivered: true);
  }

  static Future<UrlListLookup> _noLookup(String _, UrlListKind _) =>
      throw StateError('an explicit server set needs no lookup');

  /// Pushes a queued blob again without rewriting its delivery history.
  ///
  /// `ackedServers` is monotonic and append-only over a record's lifetime: a
  /// server that has confirmed receipt stays confirmed forever. `reupload`
  /// never clears acks; it lists the servers to push to in `forcedServers`.
  /// Each is owed an answer until it accepts or refuses the blob, and is
  /// retried with backoff meanwhile, its failure in `lastErrors`. A refusal
  /// lists it in `rejectedServers`, its ack kept.
  ///
  /// - `server == null`: schedules an immediate attempt that pushes to every
  ///   server in the record's `servers` list, including those already acked.
  ///   Refusals are cleared, so refusing servers are tried again.
  ///   `deliveredAt` is preserved unless a server had refused.
  /// - `server != null`: adds [server] to the record's `servers` list if
  ///   absent, clears its refusal, and schedules an immediate one-shot push
  ///   to it. If the server is new or had refused, `deliveredAt` is cleared
  ///   (the record is pending again until the server answers); otherwise it
  ///   is preserved. Throws an [ArgumentError] when `BlossomServerUrl.tryParse`
  ///   refuses it.
  ///
  /// The attempt also retries the servers a pending record still owes, as any
  /// attempt does. The queue pins the blob until every server it pushes to
  /// has answered.
  ///
  /// [account] selects which record to push, matching the value passed to
  /// [enqueue]. Returns `null` if no such record exists. The blob must still
  /// be in the [BlossomCache], or this throws a [StateError].
  Future<QueuedUpload?> reupload(
    String sha256, {
    String? account,
    String? server,
  }) async {
    _ensureNotDisposed();
    final BlossomServerUrl? serverUrl;
    if (server == null) {
      serverUrl = null;
    } else {
      serverUrl =
          BlossomServerUrl.tryParse(server) ??
          (throw ArgumentError.value(
            server,
            'server',
            'is not a Blossom server url',
          ));
    }
    final now = _now();
    final key = QueuedUpload.keyFor(sha256: sha256, account: account);
    final holder = _holderFor(account);
    var pinned = false;
    final QueuedUpload? updated;
    try {
      updated = await _store.update(key, (current) async {
        try {
          pinned = await _cache.pin(sha256, by: holder);
        } on StateError {
          throw StateError(
            'blob $sha256 is not in the cache: put it there again before '
            'pushing it',
          );
        }
        if (serverUrl == null) {
          return current.copyWith(
            forcedServers: current.servers.isEmpty
                ? null
                : List.of(current.servers),
            rejectedServers: const {},
            pushes: current.pushes + 1,
            nextAttemptAt: now,
            clearDelivered: current.rejectedServers.isNotEmpty,
          );
        }
        final isNew = !current.servers.contains(serverUrl);
        final wasRejected = current.rejectedServers.containsKey(serverUrl);
        return current.copyWith(
          servers: isNew ? [...current.servers, serverUrl] : null,
          forcedServers: [serverUrl],
          rejectedServers: Map.of(current.rejectedServers)..remove(serverUrl),
          pushes: current.pushes + 1,
          nextAttemptAt: now,
          clearDelivered: isNew || wasRejected,
        );
      }, afterStored: _keepDue);
    } catch (_) {
      if (pinned) await _cache.unpin(sha256, by: holder);
      rethrow;
    }
    if (updated != null) _request(key);
    return updated;
  }

  /// Triggers an immediate scan for due records. Safe to call repeatedly;
  /// in-flight attempts are not duplicated.
  Future<void> retryNow() async {
    _ensureNotDisposed();
    await _tick();
  }

  /// Attempts every pending record once, ignoring the backoff and the online
  /// signal, and completes when every attempt has finished.
  ///
  /// Meant for user-triggered syncs, paired with [enqueue]. Records awaiting
  /// a [reupload] are included, and an attempt already in flight is awaited
  /// rather than duplicated. They take their turn within
  /// `maxConcurrentUploads`, in the order they were queued. Narrowed to the
  /// records queued under [account] when given.
  Future<SyncReport> sync({String? account}) async {
    _ensureNotDisposed();
    final queued = await _store.findActive(account: account);
    final attempted = [
      for (final record in queued)
        if (_canSign(record)) record,
    ];
    final skipped = [
      for (final record in queued)
        if (!_canSign(record)) record,
    ];
    await Future.wait([
      for (final record in attempted)
        (_inFlight[record.key] ?? _attempt(record.key)).then(
          (_) {},
          onError: _onError,
        ),
    ]);

    final delivered = <QueuedUpload>[];
    final failed = <QueuedUpload>[];
    final rejected = <QueuedUpload>[];
    for (final record in attempted) {
      final current = await _store.get(record.key);
      if (current == null) continue;
      final bucket = current.toSend
          ? failed
          : current.status == QueuedUploadStatus.rejected
          ? rejected
          : delivered;
      bucket.add(current);
    }
    return SyncReport(
      delivered: delivered,
      failed: failed,
      rejected: rejected,
      skipped: skipped,
    );
  }

  /// Returns the currently persisted record for `(sha256, account)`, or
  /// `null` if none exists.
  Future<QueuedUpload?> get(String sha256, {String? account}) =>
      _store.get(QueuedUpload.keyFor(sha256: sha256, account: account));

  /// Live snapshot of the record for `(sha256, account)`. Emits `null`
  /// if/while the record is absent. Ends once the queue is disposed.
  Stream<QueuedUpload?> watch(String sha256, {String? account}) =>
      _store.watch(QueuedUpload.keyFor(sha256: sha256, account: account));

  /// Live snapshot of every pending record, across all accounts, in the order
  /// they were queued. Filter on [QueuedUpload.account] for a single account.
  /// Ends once the queue is disposed.
  Stream<List<QueuedUpload>> watchPending() => _store.watchPending();

  /// One-shot read of every record in the store, settled or not, across all
  /// accounts, in the order they were queued.
  Future<List<QueuedUpload>> listAll() => _store.findAll();

  /// Removes the record for `(sha256, account)`, settled or not, releases the
  /// pin the queue held for it, and returns it, or `null` if none exists. An
  /// attempt in flight is aborted, and does not bring the record back. The
  /// blob stays in the cache. A stored record the queue could not read is
  /// removed too, and gives `null`.
  Future<QueuedUpload?> remove(String sha256, {String? account}) {
    _ensureNotDisposed();
    final key = QueuedUpload.keyFor(sha256: sha256, account: account);
    return _store.delete(
      key,
      afterDeleted: () async {
        _cancel([key]);
        if (_sha256Hex.hasMatch(sha256)) {
          await _cache.unpin(sha256, by: _holderFor(account));
        }
      },
    );
  }

  /// Removes every record queued under [account], settled or not, and
  /// releases the pins the queue held for them. Records queued under another
  /// account or none are left untouched, and so are their pins. Attempts in
  /// flight for the records removed are aborted. The blobs stay in the
  /// cache. The stored records of [account] the queue could not read are
  /// removed too.
  Future<void> clearLocalAccountData({required String account}) {
    _ensureNotDisposed();
    return _store.deleteByAccount(
      account,
      afterDeleted: (keys) async {
        _cancel(keys);
        await _cache.unpinAll(_holderFor(account));
      },
    );
  }

  /// Removes every record, all accounts included, and the stored records the
  /// queue could not read, and releases the pins the queue held for them.
  /// Attempts in flight are aborted. The blobs stay in the cache.
  Future<void> clearAllLocalData() {
    _ensureNotDisposed();
    return _store.deleteAll(
      afterDeleted: (accounts) async {
        _cancel([..._cancellations.keys]);
        for (final account in {null, ...accounts}) {
          await _cache.unpinAll(_holderFor(account));
        }
      },
    );
  }

  /// Starts the periodic retry timer and replays anything already due. Also
  /// subscribes to the online signal. Idempotent: calling it more than once
  /// is a no-op.
  void start() {
    _ensureNotDisposed();
    if (_tickTimer != null) return;
    _tickTimer = Timer.periodic(_tickInterval, (_) => _periodicTick());
    if (_onlineSignal != null && _onlineSub == null) {
      _onlineSub = _onlineSignal.listen(_handleOnlineChange);
    }
    _periodicTick();
  }

  /// Stops the retry timer and the online signal subscription, aborts the
  /// attempts in flight, then waits for the writes to the store, so the
  /// caller can safely close the store and the cache behind it. A signature
  /// or a server set resolution still pending is not waited for. An aborted
  /// attempt does not count: the answers it got are kept, and the record
  /// stays due. Closes the HTTP client if the queue opened it. The streams
  /// of [watch] and [watchPending] end.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _tickTimer?.cancel();
    _tickTimer = null;
    await _onlineSub?.cancel();
    _onlineSub = null;
    _cancel([..._cancellations.keys]);
    await Future.wait(_scans.toList());
    await Future.wait(_inFlight.values.toList());
    await _store.idle;
    await _store.close();
    if (_ownsHttpClient) _httpClient.close();
  }

  void _handleOnlineChange(bool online) {
    if (_disposed) return;
    final wasOnline = _online;
    _online = online;
    if (!wasOnline && online) _background(_tick());
  }

  void _periodicTick() {
    if (_disposed || !_online) return;
    _background(_tick());
  }

  Future<void> _tick() {
    if (_disposed) return Future.value();
    final scan = _attemptDue();
    _scans.add(scan);
    return scan.whenComplete(() => _scans.remove(scan));
  }

  Future<void> _attemptDue() async {
    final due = await _store.findDue(now: _now(), longestWait: _longestWait);
    for (final record in due) {
      if (_disposed) return;
      _background(_attempt(record.key));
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

  void _cancel(Iterable<String> keys) {
    for (final key in keys) {
      final cancellation = _cancellations[key];
      if (cancellation != null && !cancellation.isCompleted) {
        cancellation.complete();
      }
    }
  }

  /// Attempts the record at [key], unless an attempt of it is in flight. A
  /// [_request] made meanwhile attempts it again once this one is done.
  Future<void> _attempt(String key) async {
    if (_disposed || _inFlight.containsKey(key)) return;
    final done = Completer<void>();
    _inFlight[key] = done.future;
    final cancellation = Completer<void>();
    _cancellations[key] = cancellation;
    try {
      var record = await _store.get(key);
      if (record == null ||
          !record.toSend ||
          // Signing as the wrong account is worse than not uploading at all.
          !_canSign(record)) {
        return;
      }
      if (record.pendingServerSet != null) {
        record = await _resolvePendingServerSet(record, cancellation);
        if (record == null) return;
      }
      await _withSlot(cancellation, () => _push(key, cancellation));
    } finally {
      _inFlight.remove(key);
      _cancellations.remove(key);
      _madeDue.remove(key);
      done.complete();
      if (_requested.remove(key)) _request(key);
    }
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

  /// Sends the record at [key] to the servers it still owes and to those
  /// `reupload` forced, then records what the attempt did.
  Future<void> _push(String key, Completer<void> cancellation) async {
    final record = await _store.get(key);
    if (record == null || !record.toSend) return;
    final forced = record.forcedServers;
    final pending = record.status == QueuedUploadStatus.pending;
    final push = forced == null ? null : record.pushes;
    final targets = {
      ...?forced,
      if (pending) ...record.remainingServers,
    }.toList(growable: false);
    if (targets.isEmpty) {
      await _store.update(
        key,
        (current) => _settled(current, push),
        afterStored: _releasePinIfDone,
      );
      return;
    }

    final startedAt = _now();
    final answered = <BlossomServerUrl>{};
    String? attemptError;
    try {
      final descriptor = await _cache.head(record.sha256);
      if (descriptor == null) throw const _MissingBlob();
      final authorization = await _authorize(record, targets, cancellation);
      if (authorization == null) return;
      final refused = descriptor.size < _checkUploadMinSize
          ? const <BlossomServerUrl>{}
          : await _refusalsBeforeUpload(
              record,
              targets,
              descriptor.size,
              authorization,
              push,
              cancellation.future,
            );
      if (cancellation.isCompleted) return;
      answered.addAll(refused);
      final sending = [
        for (final target in targets)
          if (!refused.contains(target)) target,
      ];
      if (sending.isNotEmpty) {
        await Future.wait([
          for (final server in sending)
            _send((abort) async {
              final body = await _cache.getStream(record.sha256);
              if (body == null) throw const _MissingBlob();
              return blossom.upload(
                _httpClient,
                server,
                body: body,
                size: descriptor.size,
                sha256: record.sha256,
                contentType: record.contentType,
                authorization: authorization,
                abort: abort,
              );
            }, cancellation.future).then((answer) async {
              if (answer != null) await _save(key, server, answer, push);
            }),
        ]);
      }
      if (cancellation.isCompleted) return;
      answered.addAll(sending);
    } catch (e) {
      if (cancellation.isCompleted) return;
      attemptError = e.toString();
    }

    await _store.update(
      key,
      (current) => _recordAttempt(
        current,
        targets: targets,
        answered: answered,
        attemptError: attemptError,
        startedAt: startedAt,
      ),
      afterStored: _releasePinIfDone,
    );
  }

  /// [current] once an attempt that started at [startedAt] sent the blob to
  /// [targets], of which [answered] answered. A target still owed an answer
  /// that did not answer gets [attemptError]. A record that `enqueue` or
  /// `reupload` made due meanwhile stays due.
  QueuedUpload _recordAttempt(
    QueuedUpload current, {
    required List<BlossomServerUrl> targets,
    required Set<BlossomServerUrl> answered,
    required String? attemptError,
    required int startedAt,
  }) {
    final errors = Map.of(current.lastErrors);
    for (final target in targets) {
      if (!answered.contains(target) && current.awaitsAnswerFrom(target)) {
        errors[target] = attemptError ?? 'no answer';
      }
    }
    final attempts = current.attempts + 1;
    final settled = current.answeredByAll;
    final now = _now();
    return current.copyWith(
      lastErrors: errors,
      attempts: attempts,
      firstAttemptAt: current.firstAttemptAt ?? startedAt,
      lastAttemptAt: startedAt,
      nextAttemptAt: settled && current.forcedServers == null
          ? startedAt
          : _madeDue.remove(current.key)
          ? current.nextAttemptAt
          : now + _backoff(attempts).inMilliseconds,
      deliveredAt: settled ? (current.deliveredAt ?? now) : null,
    );
  }

  /// [current] settled if every server answered, its push consumed when it
  /// is the one [push] counted. Null when nothing changes.
  QueuedUpload? _settled(QueuedUpload current, int? push) {
    final consumed = push != null && current.pushes == push;
    final settles = current.deliveredAt == null && current.answeredByAll;
    if (!consumed && !settles) return null;
    return current.copyWith(
      deliveredAt: settles ? _now() : null,
      clearForcedServers: consumed,
    );
  }

  /// Saves [server]'s answer as soon as it comes back, so a slower server
  /// never holds back the others. An ack or a refusal ends the push to
  /// [server] `reupload` queued, when it is the one [push] counted.
  Future<void> _save(
    String key,
    BlossomServerUrl server,
    blossom.BlossomAnswer answer,
    int? push,
  ) => _store.update(key, (current) {
    if (!answer.isSuccess && !current.awaitsAnswerFrom(server)) return null;
    final errors = Map.of(current.lastErrors);
    if (!answer.isSuccess && !answer.isRefusal) {
      return current.copyWith(lastErrors: errors..[server] = '$answer');
    }
    final rejected = Map.of(current.rejectedServers);
    if (answer.isSuccess) {
      rejected.remove(server);
    } else {
      rejected[server] = '$answer';
    }
    final ended =
        push == current.pushes &&
        (current.forcedServers?.contains(server) ?? false);
    final forced = ended ? ([...?current.forcedServers]..remove(server)) : null;
    return current.copyWith(
      ackedServers: answer.isSuccess
          ? {...current.ackedServers, server}.toList()
          : null,
      lastErrors: errors..remove(server),
      rejectedServers: rejected,
      forcedServers: forced,
      clearForcedServers: forced != null && forced.isEmpty,
    );
  });

  /// Covers a signer waiting on its user and an upload taking hours. The event
  /// is scoped to the blob and its servers, so a replay can only send it there.
  static const _authorizationValidity = Duration(days: 1);

  /// Half of [_authorizationValidity], so that a reused authorization still
  /// has 12 hours to run.
  static const _authorizationReuse = Duration(hours: 12);

  /// The header of the kind 24242 event every request of this attempt
  /// carries. A record queued under an account reuses the one an earlier
  /// attempt signed, while it covers [targets] and is not older than
  /// [_authorizationReuse], so that a remote signer is not asked on every
  /// retry. Otherwise signs one as [record]'s account, or as a new throwaway
  /// key for a record queued under none. Returns null when [cancellation]
  /// completes before the signer answers.
  Future<String?> _authorize(
    QueuedUpload record,
    List<BlossomServerUrl> targets,
    Completer<void> cancellation,
  ) async {
    final now = _now();
    final domains = blossom.serverDomains(targets);
    final account = record.account;
    if (account != null) {
      _authorizations.removeWhere((_, a) => !a.reusableAt(now));
      if (_authorizations[record.key] case final reused?
          when reused.domains.containsAll(domains)) {
        return reused.header;
      }
    }
    final signer = account == null
        ? _signerFactory!.createWithNewKeyPair()
        : _accounts?.getAccount(account) ??
              (throw StateError('no account $account to sign with'));
    final event = blossom.uploadAuthorization(
      pubkey: account ?? signer.publicKey,
      sha256: record.sha256,
      domains: domains,
      createdAt: now ~/ 1000,
      validity: _authorizationValidity,
    );
    final signed = await Future.any<Nip01Event?>([
      signer.sign(event),
      cancellation.future.then((_) => null),
    ]);
    if (signed == null) return null;
    if (signed.pubkey != event.pubkey) {
      throw StateError('signed as ${signed.pubkey} instead of ${event.pubkey}');
    }
    final header = blossom.authorizationHeader(signed);
    if (account != null) {
      _authorizations[record.key] = _Authorization(header, domains, now);
    }
    return header;
  }

  /// Asks [targets] about [record]'s blob before it is sent (BUD-06), saves
  /// the refusals for good, and returns the servers that refused. Any other
  /// answer, failure or timeout included, lets the upload go ahead.
  Future<Set<BlossomServerUrl>> _refusalsBeforeUpload(
    QueuedUpload record,
    List<BlossomServerUrl> targets,
    int size,
    String authorization,
    int? push,
    Future<void> cancelled,
  ) async {
    final answers = await Future.wait([
      for (final target in targets)
        _send(
          (abort) => blossom.checkUpload(
            _httpClient,
            target,
            sha256: record.sha256,
            size: size,
            contentType: record.contentType,
            authorization: authorization,
            abort: abort,
          ),
          cancelled,
          timeout: _checkUploadTimeout,
        ),
    ]);
    final refused = <BlossomServerUrl>{};
    for (final (i, answer) in answers.indexed) {
      if (answer != null && answer.isRefusal) {
        await _save(record.key, targets[i], answer, push);
        refused.add(targets[i]);
      }
    }
    return refused;
  }

  /// Sends one request, aborted once [cancelled] completes or [timeout]
  /// elapses. Resolves to null when cancelled. Stops waiting at that point
  /// even for a client that ignores the abort.
  Future<blossom.BlossomAnswer?> _send(
    Future<blossom.BlossomAnswer> Function(Future<void> abort) request,
    Future<void> cancelled, {
    Duration? timeout,
  }) {
    final stop = Completer<blossom.BlossomAnswer?>();
    void stopWith(blossom.BlossomAnswer? answer) {
      if (!stop.isCompleted) stop.complete(answer);
    }

    final timer = timeout == null
        ? null
        : Timer(
            timeout,
            () => stopWith(
              blossom.BlossomAnswer(
                error: 'no answer within ${timeout.inSeconds}s',
              ),
            ),
          );
    cancelled.then((_) => stopWith(null));
    return Future.any([
      stop.future,
      request(stop.future),
    ]).whenComplete(() => timer?.cancel());
  }

  /// Resolves [record]'s pending server set and freezes the result. Returns
  /// the resolved record, or `null` when the set stays pending: a lookup was
  /// unavailable, no server came out of it, `enqueue` changed the set
  /// meanwhile, or [cancellation] completed first.
  Future<QueuedUpload?> _resolvePendingServerSet(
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

  Duration _backoff(int attempts) => computeBackoff(
    attempts: attempts,
    initial: _initialBackoff,
    max: _maxBackoff,
    random: _random,
  );

  /// Remembers that [stored] was made due while an attempt of it is in
  /// flight.
  Future<void> _keepDue(QueuedUpload stored) async {
    if (_inFlight.containsKey(stored.key)) _madeDue.add(stored.key);
  }

  bool _canSign(QueuedUpload record) {
    final account = record.account;
    if (account == null) return _signerFactory != null;
    return _accounts?.getAccount(account)?.canSign ?? false;
  }

  /// One holder per account, so each record owns exactly one pin on its blob
  /// and an account's pins can be dropped in one `unpinAll`.
  String _holderFor(String? account) =>
      account == null ? _pinHolder : '$_pinHolder:$account';

  Future<void> _releasePinIfDone(QueuedUpload stored) async {
    if (stored.toSend) return;
    await _cache.unpin(stored.sha256, by: _holderFor(stored.account));
  }

  void _ensureNotDisposed() {
    if (_disposed) {
      throw StateError('the UploadQueue was disposed');
    }
  }
}

/// An authorization header, signed at [signedAt] for the servers of
/// [domains].
final class _Authorization {
  final String header;
  final Set<String> domains;
  final int signedAt;

  const _Authorization(this.header, this.domains, this.signedAt);

  /// A clock set back before [signedAt] signs again rather than trust it.
  bool reusableAt(int now) =>
      signedAt <= now &&
      now - signedAt < UploadQueue._authorizationReuse.inMilliseconds;
}

class _MissingBlob implements Exception {
  const _MissingBlob();

  @override
  String toString() => 'blob bytes missing from cache';
}
