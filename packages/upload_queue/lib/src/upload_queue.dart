import 'dart:async';
import 'dart:math';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:http/http.dart' as http;

import 'attempt_runner.dart';
import 'backoff.dart';
import 'connectivity.dart';
import 'delivery.dart';
import 'queue_store.dart';
import 'queued_upload.dart';
import 'queuing.dart';
import 'sending.dart';
import 'server_set_resolution.dart';
import 'sync_report.dart';
import 'unreachable_servers.dart';
import 'upload_progress.dart';
import 'upload_queue_store.dart';
import 'upload_slots.dart';

/// The holder an `UploadQueue` pins pending blobs under in its
/// `BlossomCache`, unless given another one.
const defaultPinHolder = 'dostr_upload_queue';

/// The `stallTimeout` of an `UploadQueue` unless given another one: 5
/// minutes, or none in a browser, where `package:http` reads the whole blob
/// before sending it, so that a slow upload would look stalled.
const Duration? defaultStallTimeout =
    bool.fromEnvironment('dart.library.js_interop')
    ? null
    : Duration(minutes: 5);

final _sha256Hex = RegExp(r'^[0-9a-f]{64}$');

/// A server set being resolved.
class _Lookup {
  /// Completed to abandon it.
  final cancelled = Completer<void>();

  /// Completed once it is over, the attempt at the servers it found included.
  final done = Completer<void>();
}

/// An offline-first queue of Blossom uploads.
///
/// Contract:
///  - `upload(sha256, serverSet: ...)` and `enqueue(...)` persist the
///    record in the [UploadQueueStore] before returning, without touching
///    the network; only `upload` attempts it right away. The blob must
///    already be in the [BlossomCache], where the queue pins it while the
///    record is pending.
///  - A [UrlSet] is resolved by the worker, once, then frozen into the
///    record's servers.
///  - Delivery is guaranteed in the eventual sense: the queue keeps retrying
///    each `pending` record until every server has accepted the blob or
///    refused it for good, with an HTTP 413 or 415, a 409 to `PUT /<sha256>`,
///    or by storing another blob in its place. It stops on its own when the
///    signer of the record's account turns the signature down, and after
///    `giveUpAfter` and 12 failures while online, or without the blob
///    readable in the cache.
///  - Settled records are removed `removeSettledAfter` after they settled,
///    30 days by default. Null keeps them for `reupload` until `remove`,
///    `removeSettled`, `clearLocalAccountData` or `clearAllLocalData`
///    removes them.
///  - A record queued under an account is signed by that account on every
///    attempt, and waits rather than being signed by anyone else while that
///    account cannot sign. A record queued under none is signed by a
///    throwaway key.
///  - The queue talks to the servers itself: BUD-01 `OPTIONS /<sha256>`
///    once per server, BUD-06 `HEAD /upload`, then BUD-13 `PUT /<sha256>`
///    where the server takes it, else BUD-02 `PUT /upload`, or with
///    `mirrorMinSize` BUD-13 `POST /<sha256>` and BUD-04 `PUT /mirror`,
///    authorized by a kind 24242 event. One event covers up to 32 blobs of
///    an account with the same servers, and the attempts of their records
///    reuse it for 12 hours. It is signed again when the turn of a blob comes
///    less than 3 hours before it expires.
///  - The signature has no timeout: a remote signer may wait on its user.
///    Nor has the upload, since a slow link may take hours: it ends when it
///    makes no progress for `stallTimeout`, when the network fails it, when
///    the device goes offline, or when `remove`, a `clear*` method or
///    `dispose` aborts it. Each server's answer is saved as soon as it comes
///    back.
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

  /// The longest wait the queue sets, see [waitOver].
  final Duration _longestWait;

  /// The longest wait the queue sets for a server that denied a blob.
  final Duration _longestDeniedWait;
  final Duration? _removeSettledAfter;
  final void Function(Object error, StackTrace stackTrace)? _onError;
  final int Function() _now;
  final Connectivity _connectivity = Connectivity();
  final ProgressBoard _progress = ProgressBoard();
  late final UnreachableServers _unreachable = UnreachableServers(_longestWait);
  late final AttemptRunner _runner;

  Timer? _tickTimer;
  StreamSubscription<bool>? _onlineSub;

  /// The attempts in flight, by the key of their record.
  final Map<String, Set<Sending>> _sending = {};

  /// The server sets being resolved, by the key of their record.
  final Map<(String, UrlSet), _Lookup> _lookups = {};

  /// The lookups not done, abandoned or not, which [dispose] waits for.
  final Set<_Lookup> _unfinished = {};

  /// Numbers the pushes of [reupload], see [QueuedUploadInternals.pushes].
  int _lastPush = 0;
  final Set<Future<void>> _scans = {};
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
  /// account is missing or cannot sign waits untouched until it can. One
  /// signature covers up to 32 blobs of an account with the same servers, so
  /// such records attempted together ask its signer once. Those queued while it
  /// is being asked wait for its answer, up to a minute, to share the next
  /// signature. A record whose signer turns the signature down, or whose
  /// request the app cancels, settles as [QueuedUploadStatus.rejected], so that
  /// the signer is not asked again.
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
  /// `false -> true` edge triggers an immediate retry pass. The edge to
  /// `false` aborts the requests in flight: their attempts count as offline,
  /// and a signature still pending is kept. [retryNow] and [sync] always run
  /// regardless of it. Without it, the queue assumes it is online.
  ///
  /// A server found unreachable while online, with no answer or a 502, 503
  /// or 504, or answering 429, is not sent a blob again before its backoff
  /// runs out, or the wait its `Retry-After` asks for, up to [maxBackoff],
  /// whatever the record: the others owed to it skip it meanwhile. So a
  /// dead server is tried once a round, not once per record. An attempt counts as online
  /// when a server answered while it ran, or when [onlineSignal] said so
  /// both when it started and when it ended. An attempt [onlineSignal] shows
  /// offline is retried after [initialBackoff] without growing the backoff.
  ///
  /// A server denies a blob when it takes it whole only to answer with an
  /// error, other than a refusal for good or those above: a 401, 402 or 403,
  /// but also a 400, 404 or 500. It is sent the blob again after a backoff that
  /// grows each time it does, up to [maxDeniedBackoff] instead, 12 hours by
  /// default, since each try costs an upload. [sync], and [upload], [enqueue]
  /// or [reupload] for that blob, end that wait. A server that answers 401, 402
  /// or 403 to the BUD-06 check cost no upload, and keeps to [maxBackoff].
  ///
  /// [maxConcurrentUploads] caps the blobs sent to each server at once. The
  /// others wait their turn for that server once signed, so a slow server
  /// holds back no other, and a signer waiting on its user takes no turn.
  /// Each upload streams its blob with [BlossomCache.getStream], so it holds
  /// the blob in memory only when the cache or the HTTP client does: in a
  /// browser, `package:http` reads each request body whole.
  ///
  /// An upload is aborted once [stallTimeout] passes without the client
  /// taking a byte of the blob or the server answering. Null lets it wait as
  /// long as the network does. [defaultStallTimeout] is null in a browser,
  /// where the client takes the whole blob before sending it.
  ///
  /// Blobs of at least [checkUploadMinSize] bytes are first checked with
  /// BUD-06 (`HEAD /upload`), so a server that refuses one for good, or
  /// denies it with a 401, 402 or 403, never receives its bytes. Smaller ones
  /// are checked too with a server that denied them or the last one. The check
  /// is only a hint: when it fails, gets no answer within [checkUploadTimeout],
  /// or a server does not support it, the upload goes ahead.
  ///
  /// Blobs of at least [mirrorMinSize] bytes leave the device once: the
  /// servers that do not hold them yet are asked to mirror them from those
  /// that do (BUD-13 `POST /<sha256>`, else BUD-04 `PUT /mirror`), after an
  /// upload to the first of them ready for it when none does. A server added
  /// while the blob goes up to another waits for it, to mirror it. A server
  /// that cannot mirror a blob, or does not answer within [stallTimeout], gets
  /// the upload. Null, the default, uploads every blob to each server.
  ///
  /// [giveUpAfter] stops sending a blob to the servers it still owes once an
  /// attempt known to run online fails them that long after the first one
  /// that did, 7 days by default, so that its pin is released. It takes 12
  /// such attempts at least, since that time also passes while the app is
  /// closed or the device offline. An attempt that skips an unreachable server
  /// counts too, one that skips a server answering 429 does not. The record
  /// settles as [QueuedUploadStatus.rejected]. Null retries forever.
  ///
  /// [removeSettledAfter] removes each record once it settled longer ago, as
  /// [removeSettled] does, at each tick: 30 days by default. Null keeps the
  /// records until removed.
  ///
  /// The queue schedules with the wall clock of [now]. A wait that ends
  /// further ahead than the longer of [initialBackoff] and [maxBackoff], or
  /// [maxDeniedBackoff] for a server that denied the blob, means the clock was
  /// set back, and is over.
  ///
  /// [onError] gets the errors of the work the queue does in the background,
  /// such as a write the store refuses: the record stays as last stored and
  /// is tried again. It also gets a [FormatException] for each stored record
  /// the queue cannot read, which it skips, and the errors of [onlineSignal],
  /// whose latest value still holds. Without it, they are uncaught errors of
  /// the zone.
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
    Duration maxDeniedBackoff = const Duration(hours: 12),
    int maxConcurrentUploads = 4,
    int checkUploadMinSize = 1024 * 1024,
    Duration checkUploadTimeout = const Duration(seconds: 30),
    Duration? stallTimeout = defaultStallTimeout,
    int? mirrorMinSize,
    Duration? giveUpAfter = const Duration(days: 7),
    Duration? removeSettledAfter = const Duration(days: 30),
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
       _longestWait = initialBackoff > maxBackoff ? initialBackoff : maxBackoff,
       _longestDeniedWait = initialBackoff > maxDeniedBackoff
           ? initialBackoff
           : maxDeniedBackoff,
       _removeSettledAfter = removeSettledAfter,
       _onError = onError,
       _now = now ?? (() => DateTime.now().millisecondsSinceEpoch) {
    if (maxConcurrentUploads <= 0) {
      throw ArgumentError.value(
        maxConcurrentUploads,
        'maxConcurrentUploads',
        'must be greater than zero',
      );
    }
    final draws = random ?? Random();
    Duration Function(int failures) backoffUpTo(Duration max) =>
        (failures) => computeBackoff(
          attempts: failures,
          initial: initialBackoff,
          max: max,
          random: draws,
        );
    _runner = AttemptRunner(
      store: _store,
      delivery: Delivery(
        cache: cache,
        client: _httpClient,
        accounts: accounts,
        signerFactory: signerFactory,
        checkMinSize: checkUploadMinSize,
        checkTimeout: checkUploadTimeout,
        stallTimeout: stallTimeout,
        mirrorMinSize: mirrorMinSize,
        now: _now,
        activeOf: (account) => _store.findActive(account: account),
        toSend: _store.toSend,
      ),
      connectivity: _connectivity,
      unreachable: _unreachable,
      slots: UploadSlots(maxConcurrentUploads),
      progress: _progress,
      serverListFn: serverListFn,
      initialBackoff: initialBackoff,
      giveUpAfter: giveUpAfter,
      backoff: backoffUpTo(maxBackoff),
      deniedBackoff: backoffUpTo(maxDeniedBackoff),
      longestDeniedWait: _longestDeniedWait,
      now: _now,
      releasePinIfDone: _releasePinIfDone,
    );
  }

  /// Same as [enqueue], then fires the first attempt in the background. The
  /// returned [QueuedUpload] reflects the persisted state, not the attempt
  /// outcome.
  Future<QueuedUpload> upload(
    String sha256, {
    required UrlSet serverSet,
    String? contentType,
    String? account,
  }) async {
    final record = await enqueue(
      sha256,
      serverSet: serverSet,
      contentType: contentType,
      account: account,
    );
    _send(record);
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
  /// Until then the record stays pending, and only the servers it knows
  /// already get the blob. A lookup that is unavailable, or a set that yields
  /// no server at all, is retried with backoff and reported in
  /// [QueuedUpload.resolutionError].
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
  /// to look up joins its pending one, and it becomes due at once, its
  /// backoff reset. A server that refused the blob for good stays refused:
  /// [reupload] tries it again. A server the queue cut off itself, after a
  /// signer refusal or `giveUpAfter`, is tried again.
  Future<QueuedUpload> enqueue(
    String sha256, {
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
        final record = enqueued(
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
  ///   absent, clears its refusal, and schedules an immediate push to it,
  ///   along with the servers an earlier `reupload` still pushes to. If the
  ///   server is new or had refused, `deliveredAt` is cleared
  ///   (the record is pending again until the server answers); otherwise it
  ///   is preserved. Throws an [ArgumentError] when `BlossomServerUrl.tryParse`
  ///   refuses it.
  ///
  /// The attempt also retries the servers a pending record still owes, as any
  /// attempt does. Both forms reset the backoff. The queue pins the blob
  /// until every server it pushes to has answered.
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
    final push = ++_lastPush;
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
        return pushedAgain(current, serverUrl, now, push: push);
      }, afterStored: _keepDue);
    } catch (_) {
      if (pinned) await _cache.unpin(sha256, by: holder);
      rethrow;
    }
    if (updated != null) _send(updated);
    return updated;
  }

  /// Triggers an immediate scan for due records. Safe to call repeatedly;
  /// in-flight attempts are not duplicated.
  Future<void> retryNow() async {
    _ensureNotDisposed();
    await _tick();
  }

  /// Attempts every pending record once, ignoring the backoff, that of the
  /// servers found unreachable or that denied a blob included, and the online
  /// signal, and completes when every attempt has finished. A record whose server set is
  /// still to resolve is sent to the servers it knows, and to the others once
  /// the set gives them.
  ///
  /// Meant for user-triggered syncs, paired with [enqueue]. Records awaiting
  /// a [reupload] are included, and an attempt already in flight is awaited
  /// rather than duplicated. They take their turn for each server within
  /// `maxConcurrentUploads`, in the order they were queued, but a record
  /// whose signer has not answered lets the others go first. Narrowed to the
  /// records queued under [account] when given.
  ///
  /// Neither a signature nor a server set lookup has a timeout, so a remote
  /// signer that never answers holds `sync` back. Give a [timeout] to return
  /// once it passes: the attempts not finished by then go on in the
  /// background, and their records are in [SyncReport.unfinished].
  Future<SyncReport> sync({String? account, Duration? timeout}) async {
    _ensureNotDisposed();
    _unreachable.clear();
    final queued = await _store.findActive(account: account);
    final attempted = [
      for (final record in queued)
        if (_canSign(record)) record,
    ];
    final skipped = [
      for (final record in queued)
        if (!_canSign(record)) record,
    ];
    final finished = <String>{};
    final attempts = Future.wait([
      for (final record in attempted)
        Future.wait([
          for (final sending in [...?_sending[record.key]]) sending.done,
          _reported(_attempt(record.key, evenDenied: true)),
          _reported(_resolve(record)),
        ]).whenComplete(() => finished.add(record.key)),
    ]);
    if (timeout == null) {
      await attempts;
    } else {
      await attempts.timeout(timeout, onTimeout: () => const []);
    }

    final delivered = <QueuedUpload>[];
    final failed = <QueuedUpload>[];
    final rejected = <QueuedUpload>[];
    final unfinished = <QueuedUpload>[];
    for (final record in attempted) {
      final current = await _store.get(record.key);
      if (current == null) continue;
      final bucket = !finished.contains(record.key)
          ? unfinished
          : current.toSend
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
      unfinished: unfinished,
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

  /// How far the attempts in flight for `(sha256, account)` have sent its
  /// blob: emits it at once, then each time it changes, and null while no
  /// attempt sends the blob. Kept in memory only, and started over once none
  /// does. Ends once the queue is disposed.
  Stream<UploadProgress?> watchProgress(String sha256, {String? account}) =>
      _progress.watch(QueuedUpload.keyFor(sha256: sha256, account: account));

  /// One-shot read of every record in the store, settled or not, across all
  /// accounts, in the order they were queued.
  Future<List<QueuedUpload>> listAll() => _store.findAll();

  /// Removes the record for `(sha256, account)`, settled or not, releases the
  /// pin the queue held for it, and returns it, or `null` if none exists. The
  /// attempts in flight are aborted, and do not bring the record back. The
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
        _cancelAll();
        for (final account in {null, ...accounts}) {
          await _cache.unpinAll(_holderFor(account));
        }
      },
    );
  }

  /// Removes the records that settled before [settledBefore], across all
  /// accounts: delivered or rejected before that date (see
  /// [QueuedUpload.deliveredAt]), unless a [reupload] push still owes an
  /// answer. Pending records stay, and the blobs stay in the cache.
  Future<void> removeSettled({required DateTime settledBefore}) {
    _ensureNotDisposed();
    return _removeSettledBefore(settledBefore.millisecondsSinceEpoch);
  }

  /// Starts the periodic retry timer and replays anything already due. Also
  /// subscribes to the online signal. Idempotent: calling it more than once
  /// is a no-op.
  void start() {
    _ensureNotDisposed();
    if (_tickTimer != null) return;
    _tickTimer = Timer.periodic(_tickInterval, (_) => _periodicTick());
    if (_onlineSignal != null && _onlineSub == null) {
      _onlineSub = _onlineSignal.listen(_handleOnlineChange, onError: _onError);
    }
    _periodicTick();
  }

  /// Stops the retry timer and the online signal subscription, aborts the
  /// attempts in flight, then waits for the writes to the store, so the
  /// caller can safely close the store and the cache behind it. A signature
  /// or a server set resolution still pending is not waited for. An aborted
  /// attempt does not count: the answers it got are kept, and the record
  /// stays due. Closes the HTTP client if the queue opened it. The streams
  /// of [watch], [watchPending] and [watchProgress] end.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _tickTimer?.cancel();
    _tickTimer = null;
    await _onlineSub?.cancel();
    _onlineSub = null;
    _cancelAll();
    await Future.wait(_scans.toList());
    await Future.wait([for (final lookup in _unfinished) lookup.done.future]);
    await Future.wait([
      for (final sendings in _sending.values)
        for (final sending in sendings) sending.done,
    ]);
    await _store.idle;
    await _store.close();
    await _progress.close();
    if (_ownsHttpClient) _httpClient.close();
  }

  void _handleOnlineChange(bool online) {
    if (_disposed) return;
    final wasOffline = _connectivity.knownOffline;
    _connectivity.signal = online;
    if (!online && !wasOffline) {
      for (final sendings in _sending.values) {
        for (final sending in sendings) {
          sending.stops.goOffline();
        }
      }
    } else if (online && wasOffline) {
      _unreachable.clear();
      _background(_tick());
    }
  }

  void _periodicTick() {
    if (_disposed) return;
    if (_removeSettledAfter case final after?) {
      _background(_removeSettledBefore(_now() - after.inMilliseconds));
    }
    if (_connectivity.knownOffline) return;
    _background(_tick());
  }

  Future<void> _removeSettledBefore(int settledBefore) => _store.deleteSettled(
    settledBefore: settledBefore,
    afterDeleted: (deleted) async {
      for (final (:sha256, :account) in deleted) {
        await _cache.unpin(sha256, by: _holderFor(account));
      }
    },
  );

  Future<void> _tick() {
    if (_disposed) return Future.value();
    final scan = _attemptDue();
    _scans.add(scan);
    return scan.whenComplete(() => _scans.remove(scan));
  }

  Future<void> _attemptDue() async {
    final due = await _store.findDue(
      now: _now(),
      longestWait: _longestWait,
      longestDeniedWait: _longestDeniedWait,
      inFlight: (key) => {
        for (final sending in _sending[key] ?? const <Sending>{})
          ...sending.targets,
      },
    );
    for (final record in due.toResolve) {
      if (_disposed) return;
      _background(_resolve(record));
    }
    for (final record in due.toAttempt) {
      if (_disposed) return;
      _background(_attempt(record.key, onlyReady: !_isAttemptDue(record)));
    }
  }

  bool _isDue(int? at) => at != null && waitOver(at, _now(), _longestWait);

  bool _isAttemptDue(QueuedUpload record) => record.isDue(
    _now(),
    longestWait: _longestWait,
    longestDeniedWait: _longestDeniedWait,
  );

  /// Attempts [record], and resolves its server set if that is due.
  void _send(QueuedUpload record) {
    _background(_attempt(record.key, requested: true));
    if (_isDue(record.nextResolutionAt)) _background(_resolve(record));
  }

  void _background(Future<void> work) => unawaited(_reported(work));

  Future<void> _reported(Future<void> work) =>
      work.then((_) {}, onError: _onError);

  void _cancel(Iterable<String> keys) {
    for (final key in keys) {
      for (final sending in _sending[key] ?? const <Sending>{}) {
        sending.stops.cancel();
      }
      for (final lookup in [..._lookups.keys]) {
        if (lookup.$1 == key) _lookups.remove(lookup)!.cancelled.complete();
      }
    }
  }

  void _cancelAll() =>
      _cancel({..._sending.keys, for (final (key, _) in _lookups.keys) key});

  /// Sends the record at [key] to the servers it owes and those `reupload`
  /// forced, save those an attempt in flight is sending it to. When a call
  /// [requested] it, these are asked again once that attempt is done. The
  /// servers that denied the blob wait out their backoff unless [evenDenied],
  /// and all those a backoff holds back with [onlyReady].
  Future<void> _attempt(
    String key, {
    bool requested = false,
    bool evenDenied = false,
    bool onlyReady = false,
  }) async {
    // No await from this read until the servers are in _sending, or two
    // attempts pick the same.
    final record = _store.toSend(key);
    if (_disposed ||
        record == null ||
        !record.toAttempt ||
        // Signing as the wrong account is worse than not uploading at all.
        !_canSign(record)) {
      return;
    }
    final inFlight = _sending[key] ?? {};
    if (requested) {
      for (final other in inFlight) {
        other.askedAgain |= other.isAskedBy(record);
      }
    }
    final sending = _runner.prepare(
      record,
      inFlight,
      evenDenied: evenDenied,
      onlyReady: onlyReady,
    );
    if (sending == null) return;
    _sending[key] = inFlight..add(sending);
    try {
      await _runner.run(
        sending,
        onRecorded: () {
          if (sending.askedAgain) _background(_attempt(key));
        },
      );
    } finally {
      inFlight.remove(sending);
      if (inFlight.isEmpty) _sending.remove(key);
      sending.markDone();
      if (sending.askedAgain) _background(_attempt(key));
    }
  }

  /// Resolves the server set [record] still has, then attempts the record if
  /// it gave it servers. A resolution of the same set in flight is awaited
  /// instead.
  Future<void> _resolve(QueuedUpload record) async {
    final set = record.pendingServerSet;
    if (_disposed || set == null || !_canSign(record)) return;
    final key = record.key;
    final running = _lookups[(key, set)];
    if (running != null) return running.done.future;
    final lookup = _lookups[(key, set)] = _Lookup();
    _unfinished.add(lookup);
    try {
      final QueuedUpload? resolved;
      try {
        resolved = await _runner.resolve(record, lookup.cancelled);
      } finally {
        if (identical(_lookups[(key, set)], lookup)) {
          _lookups.remove((key, set));
        }
      }
      if (resolved != null &&
          resolved.pendingServerSet == null &&
          _isAttemptDue(resolved)) {
        await _attempt(key);
      }
    } finally {
      _unfinished.remove(lookup);
      lookup.done.complete();
    }
  }

  /// Tells the attempts in flight for [stored] that it was made due.
  Future<void> _keepDue(QueuedUpload stored) async {
    for (final sending in _sending[stored.key] ?? const <Sending>{}) {
      sending.madeDue = true;
    }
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
