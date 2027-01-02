import 'dart:collection';

import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_url_set/dostr_url_set.dart';

import 'backoff.dart';

/// Status of a queued upload.
enum QueuedUploadStatus {
  /// The queue still sends the blob to at least one server, or still has to
  /// find its servers.
  pending,

  /// Every server in `servers` has accepted the blob at least once.
  /// Monotonic: once a record reaches this state the queue never demotes it
  /// back to `pending` on its own.
  delivered,

  /// Every server in `servers` has accepted the blob or refused it for good,
  /// and at least one refused, or the queue cut it off itself: see
  /// [QueuedUpload.rejectedServers]. Settled like [delivered]: the queue
  /// stops sending the blob and releases its pin.
  rejected,
}

/// Why a server is in [QueuedUpload.rejectedServers].
enum RejectionCause {
  /// The server refused the blob for good.
  server,

  /// The signer of the record's account turned the signature down, or the
  /// app cancelled the request.
  signer,

  /// The queue gave up on the server after `giveUpAfter` of failures.
  gaveUp,
}

/// What starts the reason of a server cut off because the signer of the
/// record's account turned the signature down.
const signerRefusedPrefix = 'signer-refused:';

/// What starts the reason of a server cut off after `giveUpAfter` of failures.
const gaveUpPrefix = 'gave-up:';

/// The cause of [reason], a value of [QueuedUpload.rejectedServers].
RejectionCause rejectionCauseOf(String reason) =>
    reason.startsWith(signerRefusedPrefix)
    ? RejectionCause.signer
    : reason.startsWith(gaveUpPrefix)
    ? RejectionCause.gaveUp
    : RejectionCause.server;

/// A single blob upload tracked by `UploadQueue`.
///
/// Immutable: its lists and maps cannot be changed, and only the queue makes
/// new versions of it. The blob itself lives in the `BlossomCache` of the
/// queue, under [sha256]: the record only holds what the queue knows of its
/// delivery.
class QueuedUpload {
  /// The sha256 of the blob, in lowercase hex. Combined with [account] it
  /// forms the record [key].
  final String sha256;

  /// Pubkey of the local account the upload was queued under, or `null` when
  /// it is bound to no account. Every attempt is signed by that account, and
  /// the same blob queued under two accounts is two independent records.
  /// `UploadQueue.clearLocalAccountData` matches on this field.
  final String? account;

  /// MIME type sent to the servers, if any. Read from the cache when the
  /// caller gives none.
  final String? contentType;

  /// The servers this blob must reach. Grows when [pendingServerSet]
  /// resolves, when `enqueue` merges more servers, or when
  /// `reupload(sha256, server: ...)` introduces a new server.
  final List<BlossomServerUrl> servers;

  /// Server set still to resolve, or `null` once its servers are frozen into
  /// [servers]. While non-null the record is [QueuedUploadStatus.pending].
  final UrlSet? pendingServerSet;

  /// Resolutions of [pendingServerSet] that did not conclude since it was
  /// set. Drives the backoff between them.
  final int resolutionAttempts;

  /// Why the last resolution of [pendingServerSet] did not produce servers:
  /// a lookup was unavailable, or the set resolved to no server.
  final String? resolutionError;

  /// Subset of [servers] that have accepted the blob at least once across all
  /// attempts.
  final List<BlossomServerUrl> ackedServers;

  /// Last error seen per server still owed an answer, those of
  /// [forcedServers] included. Cleared on ack.
  final Map<BlossomServerUrl, String> lastErrors;

  /// Servers that refused the blob for good, with their answer: an HTTP 413
  /// (too large) or 415 (type not accepted), to the upload or to the BUD-06
  /// check before it, a 409 to an upload at `PUT /<sha256>` (the bytes do
  /// not hash to the sha256), or a 2xx to the upload storing another blob in
  /// its place. They are no longer sent the blob until `reupload`
  /// clears the refusal. A server that refuses a `reupload` push after
  /// accepting the blob is listed here too, and keeps its ack.
  ///
  /// The servers the queue cut off itself are listed here too, after a
  /// prefix: `signer-refused:` once the signer of [account] turned the
  /// signature down, `gave-up:` after `giveUpAfter` of failures. `upload` and
  /// `enqueue` try those again. [rejectionCauses] tells them apart.
  final Map<BlossomServerUrl, String> rejectedServers;

  /// Wall-clock millis (since epoch) at which each server that denied the blob
  /// may be sent it again: it took the whole blob only to answer with an error,
  /// other than a refusal for good or a 429, 502, 503 or 504. The attempts
  /// leave it out until then. Cleared when `enqueue` or `reupload` makes the
  /// record due.
  final Map<BlossomServerUrl, int> deniedUntil;

  /// How many times each server denied the blob, see [deniedUntil], since
  /// `enqueue` or `reupload` last made the record due. Drives the backoff
  /// before it is sent the blob again.
  final Map<BlossomServerUrl, int> denials;

  /// Number of delivery attempts that have completed (success or failure)
  /// since the record was created.
  final int attempts;

  /// Attempts that left a server owed since `enqueue` or `reupload` last made
  /// the record due. Drives the backoff: an attempt known to be offline
  /// leaves it unchanged.
  final int onlineFailures;

  /// Wall-clock millis (since epoch) at which the first attempt known to run
  /// online that left a server owed started, since `enqueue` or `reupload`
  /// last made the record due, or null before. `giveUpAfter` counts from it.
  final int? failingSince;

  /// Attempts known to run online that left a server owed since
  /// [failingSince], that one included, and those that skipped a server found
  /// unreachable. The queue gives up once `giveUpAfter` passed and there were
  /// 12 of them.
  final int failingAttempts;

  /// Wall-clock millis (since epoch) of the first attempt for this record,
  /// or null if none has run yet.
  final int? firstAttemptAt;

  /// Wall-clock millis (since epoch) of the most recent attempt, or null if
  /// none has run yet.
  final int? lastAttemptAt;

  /// Wall-clock millis (since epoch) at which the worker should next send the
  /// blob to the servers owed an answer. The periodic tick picks up records
  /// whose value is <= now.
  final int nextAttemptAt;

  /// Wall-clock millis (since epoch) at which the worker should next resolve
  /// [pendingServerSet], or null once it has none.
  final int? nextResolutionAt;

  /// Wall-clock millis (since epoch) of the first time every server in
  /// [servers] had accepted the blob or refused it for good. Monotonic: once
  /// set, never cleared by an attempt; only `reupload` adding a server or
  /// trying a refused one again, or `enqueue` merging in a server still owed
  /// an answer, clears it.
  final int? deliveredAt;

  /// Wall-clock millis (since epoch) when this record was first persisted.
  final int createdAt;

  /// Servers `UploadQueue.reupload` pushes the blob to again, even those that
  /// already accepted it, or null when there are none. Each leaves the list
  /// once it accepts or refuses the blob. Until then it is owed an answer
  /// like any other server: retried with backoff, its failure in
  /// [lastErrors]. Existence is what makes a delivered entry eligible for
  /// more pushes without rewriting its history.
  final List<BlossomServerUrl>? forcedServers;

  /// The last push `reupload` queued to each server in this run, so that an
  /// attempt consumes only the pushes it sent. Not stored: no attempt outlives
  /// the process.
  final Map<BlossomServerUrl, int> _pushes;

  /// See [QueuedUploadInternals.heldBackServers].
  final List<BlossomServerUrl> _heldBackServers;

  QueuedUpload._({
    required this.sha256,
    required this.account,
    required this.contentType,
    required List<BlossomServerUrl> servers,
    required this.pendingServerSet,
    required this.resolutionAttempts,
    required this.resolutionError,
    required List<BlossomServerUrl> ackedServers,
    required Map<BlossomServerUrl, String> lastErrors,
    required Map<BlossomServerUrl, String> rejectedServers,
    required Map<BlossomServerUrl, int> deniedUntil,
    required Map<BlossomServerUrl, int> denials,
    required this.attempts,
    required this.onlineFailures,
    required this.failingSince,
    required this.failingAttempts,
    required this.firstAttemptAt,
    required this.lastAttemptAt,
    required this.nextAttemptAt,
    required this.nextResolutionAt,
    required this.deliveredAt,
    required this.createdAt,
    required List<BlossomServerUrl>? forcedServers,
    required Map<BlossomServerUrl, int> pushes,
    required List<BlossomServerUrl> heldBackServers,
  }) : servers = _FrozenList.of(servers),
       ackedServers = _FrozenList.of(ackedServers),
       lastErrors = _FrozenMap.of(lastErrors),
       rejectedServers = _FrozenMap.of(rejectedServers),
       deniedUntil = _FrozenMap.of(deniedUntil),
       denials = _FrozenMap.of(denials),
       forcedServers = forcedServers == null
           ? null
           : _FrozenList.of(forcedServers),
       _pushes = _FrozenMap.of(pushes),
       _heldBackServers = _FrozenList.of(heldBackServers);

  /// The key that identifies this record in its store.
  String get key => keyFor(sha256: sha256, account: account);

  /// Builds the record key for a (blob, account) pair: `account|sha256` when
  /// bound to an account, the bare sha256 otherwise.
  static String keyFor({required String sha256, String? account}) =>
      account == null ? sha256 : '$account|$sha256';

  /// `pending` while a server still owes an answer, then `rejected` if one
  /// refused the blob for good, `delivered` otherwise.
  QueuedUploadStatus get status => deliveredAt == null
      ? QueuedUploadStatus.pending
      : rejectedServers.isEmpty
      ? QueuedUploadStatus.delivered
      : QueuedUploadStatus.rejected;

  /// Why each server of [rejectedServers] is there.
  Map<BlossomServerUrl, RejectionCause> get rejectionCauses => {
    for (final MapEntry(:key, :value) in rejectedServers.entries)
      key: rejectionCauseOf(value),
  };

  /// Servers still owed an answer, i.e. [servers] minus [ackedServers] and
  /// [rejectedServers].
  List<BlossomServerUrl> get remainingServers {
    final acked = ackedServers.toSet();
    return servers
        .where((s) => !acked.contains(s) && !rejectedServers.containsKey(s))
        .toList(growable: false);
  }

  /// Compares what the record holds, as its store keeps it.
  @override
  bool operator ==(Object other) =>
      other is QueuedUpload &&
      other.sha256 == sha256 &&
      other.account == account &&
      other.contentType == contentType &&
      _sameList(other.servers, servers) &&
      other.pendingServerSet == pendingServerSet &&
      other.resolutionAttempts == resolutionAttempts &&
      other.resolutionError == resolutionError &&
      _sameList(other.ackedServers, ackedServers) &&
      _sameMap(other.lastErrors, lastErrors) &&
      _sameMap(other.rejectedServers, rejectedServers) &&
      _sameMap(other.deniedUntil, deniedUntil) &&
      _sameMap(other.denials, denials) &&
      other.attempts == attempts &&
      other.onlineFailures == onlineFailures &&
      other.failingSince == failingSince &&
      other.failingAttempts == failingAttempts &&
      other.firstAttemptAt == firstAttemptAt &&
      other.lastAttemptAt == lastAttemptAt &&
      other.nextAttemptAt == nextAttemptAt &&
      other.nextResolutionAt == nextResolutionAt &&
      other.deliveredAt == deliveredAt &&
      other.createdAt == createdAt &&
      _sameList(other.forcedServers, forcedServers) &&
      _sameList(other._heldBackServers, _heldBackServers);

  @override
  int get hashCode => Object.hash(
    sha256,
    account,
    createdAt,
    nextAttemptAt,
    deliveredAt,
    attempts,
    Object.hashAll(ackedServers),
  );

  @override
  String toString() =>
      'QueuedUpload(${[sha256, if (account != null) 'account: $account', status.name, 'servers: $servers', if (pendingServerSet != null) 'pendingServerSet: $pendingServerSet', if (ackedServers.isNotEmpty) 'acked: $ackedServers', if (forcedServers != null) 'forced: $forcedServers', if (rejectedServers.isNotEmpty) 'rejected: $rejectedServers', if (lastErrors.isNotEmpty) 'lastErrors: $lastErrors', if (resolutionError != null) 'resolutionError: $resolutionError'].join(', ')})';
}

bool _sameList<E>(List<E>? a, List<E>? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null || a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _sameMap<K, V>(Map<K, V> a, Map<K, V> b) =>
    identical(a, b) ||
    a.length == b.length &&
        a.entries.every((e) => b.containsKey(e.key) && b[e.key] == e.value);

/// A record of the blob [sha256] queued at [now] under [account], never
/// attempted.
QueuedUpload newQueuedUpload({
  required String sha256,
  required String? account,
  required String? contentType,
  required List<BlossomServerUrl> servers,
  required UrlSet? pendingServerSet,
  required int now,
}) => QueuedUpload._(
  sha256: sha256,
  account: account,
  contentType: contentType,
  servers: servers,
  pendingServerSet: pendingServerSet,
  resolutionAttempts: 0,
  resolutionError: null,
  ackedServers: const [],
  lastErrors: const {},
  rejectedServers: const {},
  deniedUntil: const {},
  denials: const {},
  attempts: 0,
  onlineFailures: 0,
  failingSince: null,
  failingAttempts: 0,
  firstAttemptAt: null,
  lastAttemptAt: null,
  nextAttemptAt: now,
  nextResolutionAt: pendingServerSet == null ? null : now,
  deliveredAt: null,
  createdAt: now,
  forcedServers: null,
  pushes: const {},
  heldBackServers: const [],
);

/// Inverse of [QueuedUploadInternals.toMap]. Reads the records of
/// `blossom_upload_queue_shim_for_ndk` too, and drops the server urls
/// `BlossomServerUrl.tryParse` refuses.
QueuedUpload queuedUploadFromMap(Map<String, Object?> map) {
  return QueuedUpload._(
    sha256: map['sha256'] as String,
    account: map['pubkey'] as String?,
    contentType: map['contentType'] as String?,
    servers: _serverList(map['servers']),
    pendingServerSet: map['pendingServerSet'] == null
        ? null
        : UrlSet.fromMap(map['pendingServerSet'] as Map),
    resolutionAttempts: (map['resolutionAttempts'] as int?) ?? 0,
    resolutionError: map['resolutionError'] as String?,
    ackedServers: _serverList(map['ackedServers']),
    lastErrors: _serverMap(map['lastErrors']),
    rejectedServers: _serverMap(map['rejectedServers']),
    deniedUntil: _serverMap(map['deniedUntil']),
    denials: _serverMap(map['denials']),
    attempts: map['attempts'] as int,
    onlineFailures: (map['onlineFailures'] as int?) ?? 0,
    failingSince: map['failingSince'] as int?,
    failingAttempts: (map['failingAttempts'] as int?) ?? 0,
    firstAttemptAt: map['firstAttemptAt'] as int?,
    lastAttemptAt: map['lastAttemptAt'] as int?,
    nextAttemptAt: map['nextAttemptAt'] as int,
    // blossom_upload_queue_shim_for_ndk had nextAttemptAt as the date of both.
    nextResolutionAt: map['pendingServerSet'] == null
        ? null
        : (map['nextResolutionAt'] ?? map['nextAttemptAt']) as int,
    deliveredAt: map['deliveredAt'] as int?,
    createdAt: map['createdAt'] as int,
    forcedServers: map['forcedServers'] == null
        ? null
        : _serverList(map['forcedServers']),
    pushes: const {},
    // blossom_upload_queue_shim_for_ndk sent the blob to every server owed in
    // each attempt.
    heldBackServers: _serverList(
      map['heldBackServers'] ?? (map['lastErrors'] as Map?)?.keys.toList(),
    ),
  );
}

List<BlossomServerUrl> _serverList(Object? urls) => {
  for (final url in (urls as List?) ?? const [])
    ?BlossomServerUrl.tryParse(url as String),
}.toList();

Map<BlossomServerUrl, V> _serverMap<V>(Object? map) => {
  for (final MapEntry(:key, :value) in ((map as Map?) ?? const {}).entries)
    ?BlossomServerUrl.tryParse(key as String): value as V,
};

/// What only the queue does with a record.
extension QueuedUploadInternals on QueuedUpload {
  /// The last push `reupload` queued to each server in this run.
  Map<BlossomServerUrl, int> get pushes => _pushes;

  /// The servers that wait for [QueuedUpload.nextAttemptAt]: those that failed
  /// since the wait before it was over. Out of date once that date is past.
  List<BlossomServerUrl> get heldBackServers => _heldBackServers;

  /// Returns a copy of this record with the given fields replaced.
  ///
  /// Use `clearDelivered: true` to force-clear [QueuedUpload.deliveredAt]
  /// (`null` arg alone is ambiguous with "leave as-is" for nullable fields).
  /// Same idea for `clearForcedServers` and `clearResolutionError`.
  /// `clearFailingSince` clears [QueuedUpload.failingSince] and
  /// [QueuedUpload.failingAttempts], and `clearPendingServerSet`
  /// [QueuedUpload.pendingServerSet] and [QueuedUpload.nextResolutionAt].
  QueuedUpload copyWith({
    String? contentType,
    List<BlossomServerUrl>? servers,
    UrlSet? pendingServerSet,
    int? resolutionAttempts,
    String? resolutionError,
    List<BlossomServerUrl>? ackedServers,
    Map<BlossomServerUrl, String>? lastErrors,
    Map<BlossomServerUrl, String>? rejectedServers,
    Map<BlossomServerUrl, int>? deniedUntil,
    Map<BlossomServerUrl, int>? denials,
    int? attempts,
    int? onlineFailures,
    int? failingSince,
    int? failingAttempts,
    int? firstAttemptAt,
    int? lastAttemptAt,
    int? nextAttemptAt,
    int? nextResolutionAt,
    int? deliveredAt,
    List<BlossomServerUrl>? forcedServers,
    Map<BlossomServerUrl, int>? pushes,
    List<BlossomServerUrl>? heldBackServers,
    bool clearDelivered = false,
    bool clearFailingSince = false,
    bool clearForcedServers = false,
    bool clearPendingServerSet = false,
    bool clearResolutionError = false,
  }) {
    return QueuedUpload._(
      sha256: sha256,
      account: account,
      contentType: contentType ?? this.contentType,
      servers: servers ?? this.servers,
      pendingServerSet: clearPendingServerSet
          ? null
          : (pendingServerSet ?? this.pendingServerSet),
      resolutionAttempts: resolutionAttempts ?? this.resolutionAttempts,
      resolutionError: clearResolutionError
          ? null
          : (resolutionError ?? this.resolutionError),
      ackedServers: ackedServers ?? this.ackedServers,
      lastErrors: lastErrors ?? this.lastErrors,
      rejectedServers: rejectedServers ?? this.rejectedServers,
      deniedUntil: deniedUntil ?? this.deniedUntil,
      denials: denials ?? this.denials,
      attempts: attempts ?? this.attempts,
      onlineFailures: onlineFailures ?? this.onlineFailures,
      failingSince: clearFailingSince
          ? null
          : (failingSince ?? this.failingSince),
      failingAttempts: clearFailingSince
          ? 0
          : (failingAttempts ?? this.failingAttempts),
      firstAttemptAt: firstAttemptAt ?? this.firstAttemptAt,
      lastAttemptAt: lastAttemptAt ?? this.lastAttemptAt,
      nextAttemptAt: nextAttemptAt ?? this.nextAttemptAt,
      nextResolutionAt: clearPendingServerSet
          ? null
          : (nextResolutionAt ?? this.nextResolutionAt),
      deliveredAt: clearDelivered ? null : (deliveredAt ?? this.deliveredAt),
      createdAt: createdAt,
      forcedServers: clearForcedServers
          ? null
          : (forcedServers ?? this.forcedServers),
      pushes: pushes ?? _pushes,
      heldBackServers: heldBackServers ?? _heldBackServers,
    );
  }

  /// Whether the queue still sends the blob: the record is pending, or a
  /// `reupload` push is owed an answer.
  bool get toSend =>
      status == QueuedUploadStatus.pending || forcedServers != null;

  /// Whether a server known already is owed the blob, a `reupload` push
  /// included.
  bool get owesServers => remainingServers.isNotEmpty || forcedServers != null;

  /// The servers owed the blob, a `reupload` push included, that no backoff
  /// holds back, even before [QueuedUpload.nextAttemptAt].
  Set<BlossomServerUrl> get readyServers => {
    ...remainingServers,
    ...?forcedServers,
  }.difference(heldBackServers.toSet());

  /// Whether an attempt has servers to send the blob to, or a status to
  /// settle. Otherwise a record [toSend] only has its server set to resolve.
  bool get toAttempt => toSend && (pendingServerSet == null || owesServers);

  /// Whether the next attempt is due at [now]. Only the end of a wait of
  /// [QueuedUpload.deniedUntil] may be as far ahead as [longestDeniedWait],
  /// any other at most [longestWait], see [waitOver].
  bool isDue(
    int now, {
    required Duration longestWait,
    required Duration longestDeniedWait,
  }) => waitOver(
    nextAttemptAt,
    now,
    deniedUntil.containsValue(nextAttemptAt) ? longestDeniedWait : longestWait,
  );

  /// Whether an answer of [server] still counts: it has not accepted the
  /// blob, or a `reupload` pushes to it.
  bool awaitsAnswerFrom(BlossomServerUrl server) =>
      !ackedServers.contains(server) ||
      (forcedServers?.contains(server) ?? false);

  /// Whether every server accepted the blob or refused it for good, and no
  /// server set is left to resolve.
  bool get answeredByAll =>
      pendingServerSet == null &&
      servers.every(
        (s) => ackedServers.contains(s) || rejectedServers.containsKey(s),
      );

  /// The record as JSON-compatible values, as its store keeps it, under the
  /// field names `blossom_upload_queue_shim_for_ndk` gave them.
  Map<String, Object?> toMap() {
    return {
      'sha256': sha256,
      'pubkey': account,
      'contentType': contentType,
      'servers': servers,
      'ackedServers': ackedServers,
      'lastErrors': lastErrors,
      'rejectedServers': rejectedServers,
      'deniedUntil': deniedUntil,
      'denials': denials,
      'attempts': attempts,
      'onlineFailures': onlineFailures,
      'failingSince': failingSince,
      'failingAttempts': failingAttempts,
      'firstAttemptAt': firstAttemptAt,
      'lastAttemptAt': lastAttemptAt,
      'nextAttemptAt': nextAttemptAt,
      'nextResolutionAt': nextResolutionAt,
      'deliveredAt': deliveredAt,
      'createdAt': createdAt,
      'forcedServers': forcedServers,
      'heldBackServers': heldBackServers,
      'pendingServerSet': pendingServerSet?.toMap(),
      'resolutionAttempts': resolutionAttempts,
      'resolutionError': resolutionError,
    };
  }
}

/// A list copied once and never changed. Passed again, it is kept as is, so
/// an unchanged list is not copied again by `copyWith`.
final class _FrozenList<E> extends UnmodifiableListView<E> {
  _FrozenList(Iterable<E> source) : super(List.of(source, growable: false));

  static List<E> of<E>(List<E> list) =>
      list is _FrozenList<E> ? list : _FrozenList(list);
}

final class _FrozenMap<K, V> extends UnmodifiableMapView<K, V> {
  _FrozenMap(Map<K, V> source) : super(Map.of(source));

  static Map<K, V> of<K, V>(Map<K, V> map) =>
      map is _FrozenMap<K, V> ? map : _FrozenMap(map);
}
