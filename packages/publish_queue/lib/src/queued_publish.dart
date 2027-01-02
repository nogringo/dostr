import 'dart:collection';

import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_url_set/dostr_url_set.dart';

/// Status of a queued publish.
enum QueuedPublishStatus {
  /// The queue still sends the event to at least one relay, or still has to
  /// find its relays.
  pending,

  /// Every relay has either accepted the event or refused it for good: a
  /// terminal NIP-01 OK prefix, an event too long for it, a relay the
  /// `RelayManager` blocks, too many online rounds while unreachable, too
  /// many attempts asking for an identity the auth policy does not give, or
  /// an event past its NIP-40 expiration.
  failed,

  /// Every relay in `relays` has accepted the event at least once.
  /// Monotonic: once a record reaches this state the queue never demotes it
  /// back to `pending` on its own.
  delivered,

  /// Newer versions of the same replaceable or addressable event hold every
  /// relay this one still owed, so it is no longer retried. See
  /// [QueuedPublish.supersededBy].
  superseded,

  /// The caller stopped its retries with `PublishQueue.cancel`, or queued a
  /// NIP-09 deletion request of the event, before it was settled. See
  /// [QueuedPublish.cancelledAt] and [QueuedPublish.deletedBy].
  cancelled,
}

/// A single publish tracked by `PublishQueue`.
///
/// Immutable: its lists and maps cannot be changed, and only the queue makes
/// new versions of it.
class QueuedPublish {
  /// Nostr event id. Combined with [account] it forms the record [key].
  final String id;

  /// Pubkey of the local account this publish was queued under, or `null`
  /// if the caller did not attribute it. It need not be `event.pubkey`: an
  /// event can be queued under an account that did not sign it
  /// (republishing someone else's note), and for a gift wrap (kind 1059)
  /// `event.pubkey` is an ephemeral throwaway key. It is part of the record's
  /// identity, so the same event queued under two accounts is two independent
  /// records. `PublishQueue.clearLocalAccountData` matches on this field.
  final String? account;

  /// The full event, as it is published.
  final Nip01Event event;

  /// The relays this event must reach. Grows when [pendingRelaySet]
  /// resolves, when `publish` merges more relays, or when
  /// `republish(id, relay: ...)` introduces a new relay.
  final List<RelayUrl> relays;

  /// Relay set still to resolve, or `null` once its relays are frozen into
  /// [relays]. While non-null the record is [QueuedPublishStatus.pending].
  final UrlSet? pendingRelaySet;

  /// Consecutive resolutions of [pendingRelaySet] that ended unavailable.
  /// Drives the backoff until the set resolves.
  final int resolutionAttempts;

  /// Why the last resolution did not produce relays: a lookup was unavailable,
  /// the set resolved to no relay at all, or the event expired first. `null`
  /// otherwise.
  final String? resolutionError;

  /// Subset of [relays] that have accepted the event at least once across all
  /// attempts.
  final List<RelayUrl> ackedRelays;

  /// Last error seen per relay still pending. Cleared on ack.
  final Map<RelayUrl, String> lastErrors;

  /// Why each relay refused the event for good. These relays are no longer
  /// retried automatically for this event.
  final Map<RelayUrl, String> terminalErrors;

  /// Rounds in a row each relay was found unreachable while online, counted
  /// across every event owed to it. Reset when the relay answers.
  final Map<RelayUrl, int> unreachableRounds;

  /// Attempts in a row each relay asked for an identity the auth policy of
  /// this record did not give (NIP-42). Reset when the relay answers
  /// otherwise.
  final Map<RelayUrl, int> identityRefusals;

  /// Number of delivery attempts that have completed (success or failure)
  /// since the record was created.
  final int attempts;

  /// Attempts that left relays owed since the record was last queued by
  /// `publish` or given a new relay by `republish`. Drives the backoff: an
  /// attempt known to be offline leaves it unchanged, and so does one made
  /// before [nextAttemptAt], such as the other relays of the same round.
  final int onlineFailures;

  /// Wall-clock millis (since epoch) when the first attempt to complete for
  /// this record started, or null if none has yet.
  final int? firstAttemptAt;

  /// Wall-clock millis (since epoch) when the last attempt to complete
  /// started, or null if none has yet.
  final int? lastAttemptAt;

  /// Wall-clock millis (since epoch) at which the worker should next send the
  /// event to the [relays] it owes. The periodic tick picks up records whose
  /// value is <= now.
  final int nextAttemptAt;

  /// Wall-clock millis (since epoch) at which the worker should next resolve
  /// [pendingRelaySet], or null once it has none.
  final int? nextResolutionAt;

  /// Wall-clock millis (since epoch) of the first time every relay in
  /// [relays] had accepted the event. Monotonic: once set, never cleared by
  /// an attempt; only `republish(id, relay: r)` with a brand new relay (or
  /// `publish()` merging in an unacked relay) clears it.
  final int? deliveredAt;

  /// Wall-clock millis (since epoch) of the first time the entry became
  /// terminally failed: all relays were either acked or terminally rejected,
  /// with at least one terminal rejection.
  final int? failedAt;

  /// Wall-clock millis (since epoch) when this record was first persisted.
  final int createdAt;

  /// The relays `PublishQueue.republish` still pushes the event to, even if
  /// some of them already have acks, or null. Each leaves once an attempt sent
  /// it the event, whatever it answered. Existence is what makes a delivered
  /// entry eligible for one more push without rewriting its history.
  final List<RelayUrl>? forcedRelays;

  /// Id of the newest version of this replaceable or addressable event when
  /// newer versions held every relay it owed, or `null`. Cleared when
  /// `publish` queues the same record again.
  final String? supersededBy;

  /// Wall-clock millis (since epoch) when the record was superseded, or
  /// `null`.
  final int? supersededAt;

  /// Wall-clock millis (since epoch) when `PublishQueue.cancel`, or a
  /// deletion request, stopped this record's retries, or `null`. Cleared when
  /// `publish` queues the same record again.
  final int? cancelledAt;

  /// Id of the NIP-09 deletion request queued for this event that cancelled
  /// it, or `null`.
  final String? deletedBy;

  /// The last push `republish` queued to each relay in this run, so that an
  /// attempt consumes only the pushes it sent. Not stored: no attempt outlives
  /// the process.
  final Map<RelayUrl, int> _pushes;

  /// See [QueuedPublishInternals.heldBackRelays].
  final List<RelayUrl> _heldBackRelays;

  QueuedPublish._({
    required this.id,
    required this.account,
    required this.event,
    required List<RelayUrl> relays,
    required this.pendingRelaySet,
    required this.resolutionAttempts,
    required this.resolutionError,
    required List<RelayUrl> ackedRelays,
    required Map<RelayUrl, String> lastErrors,
    required Map<RelayUrl, String> terminalErrors,
    required Map<RelayUrl, int> unreachableRounds,
    required Map<RelayUrl, int> identityRefusals,
    required this.attempts,
    required this.onlineFailures,
    required this.firstAttemptAt,
    required this.lastAttemptAt,
    required this.nextAttemptAt,
    required this.nextResolutionAt,
    required this.deliveredAt,
    required this.failedAt,
    required this.createdAt,
    required List<RelayUrl>? forcedRelays,
    required this.supersededBy,
    required this.supersededAt,
    required this.cancelledAt,
    required this.deletedBy,
    required Map<RelayUrl, int> pushes,
    required List<RelayUrl> heldBackRelays,
  }) : relays = _FrozenList.of(relays),
       ackedRelays = _FrozenList.of(ackedRelays),
       lastErrors = _FrozenMap.of(lastErrors),
       terminalErrors = _FrozenMap.of(terminalErrors),
       unreachableRounds = _FrozenMap.of(unreachableRounds),
       identityRefusals = _FrozenMap.of(identityRefusals),
       forcedRelays = forcedRelays == null
           ? null
           : _FrozenList.of(forcedRelays),
       _pushes = _FrozenMap.of(pushes),
       _heldBackRelays = _FrozenList.of(heldBackRelays);

  /// The key that identifies this record in its store.
  String get key => keyFor(eventId: id, account: account);

  /// Builds the record key for an (event, account) pair:
  /// `account|eventId` when bound to an account, the bare event id otherwise.
  static String keyFor({required String eventId, String? account}) =>
      account == null ? eventId : '$account|$eventId';

  /// `pending` while the relay set is unresolved or any relay is still
  /// retryable, otherwise terminal.
  QueuedPublishStatus get status {
    if (supersededBy != null) return QueuedPublishStatus.superseded;
    if (cancelledAt != null) return QueuedPublishStatus.cancelled;
    if (pendingRelaySet != null) return QueuedPublishStatus.pending;
    if (deliveredAt != null) return QueuedPublishStatus.delivered;
    if (failedAt != null) return QueuedPublishStatus.failed;
    return QueuedPublishStatus.pending;
  }

  /// Wall-clock millis (since epoch) when the record took its current
  /// status, or `null` while it is pending.
  int? get settledAt => switch (status) {
    QueuedPublishStatus.pending => null,
    QueuedPublishStatus.failed => failedAt,
    QueuedPublishStatus.delivered => deliveredAt,
    QueuedPublishStatus.superseded => supersededAt,
    QueuedPublishStatus.cancelled => cancelledAt,
  };

  /// Relays still retryable, i.e. [relays] minus acks and terminal failures.
  List<RelayUrl> get remainingRelays {
    final acked = ackedRelays.toSet();
    final terminal = terminalErrors.keys.toSet();
    return relays
        .where((r) => !acked.contains(r) && !terminal.contains(r))
        .toList(growable: false);
  }
}

/// A record of [event] queued at [now] under [account], never attempted.
QueuedPublish newQueuedPublish(
  Nip01Event event, {
  String? account,
  required List<RelayUrl> relays,
  UrlSet? pendingRelaySet,
  required int now,
}) => QueuedPublish._(
  id: event.id,
  account: account,
  event: event,
  relays: relays,
  pendingRelaySet: pendingRelaySet,
  resolutionAttempts: 0,
  resolutionError: null,
  ackedRelays: const [],
  lastErrors: const {},
  terminalErrors: const {},
  unreachableRounds: const {},
  identityRefusals: const {},
  attempts: 0,
  onlineFailures: 0,
  firstAttemptAt: null,
  lastAttemptAt: null,
  nextAttemptAt: now,
  nextResolutionAt: pendingRelaySet == null ? null : now,
  deliveredAt: null,
  failedAt: null,
  createdAt: now,
  forcedRelays: null,
  supersededBy: null,
  supersededAt: null,
  cancelledAt: null,
  deletedBy: null,
  pushes: const {},
  heldBackRelays: const [],
);

/// Inverse of [QueuedPublishInternals.toMap]. Reads the records of
/// `broadcast_queue_shim_for_ndk` too, and drops the relay urls that are not
/// ws or wss urls.
QueuedPublish queuedPublishFromMap(Map<String, Object?> map) {
  return QueuedPublish._(
    id: map['id'] as String,
    account: map['pubkey'] as String?,
    event: Nip01Event.fromJson(map['event'] as Map),
    relays: _relayList(map['relays']),
    pendingRelaySet: map['pendingRelaySet'] == null
        ? null
        : UrlSet.fromMap(map['pendingRelaySet'] as Map),
    resolutionAttempts: (map['resolutionAttempts'] as int?) ?? 0,
    resolutionError: map['resolutionError'] as String?,
    ackedRelays: _relayList(map['ackedRelays']),
    lastErrors: _relayMap<String>(map['lastErrors']),
    terminalErrors: _relayMap<String>(map['terminalErrors']),
    unreachableRounds: _relayMap<int>(map['inaccessibleAttempts']),
    identityRefusals: _relayMap<int>(map['identityRefusals']),
    attempts: map['attempts'] as int,
    onlineFailures: (map['onlineFailures'] as int?) ?? 0,
    firstAttemptAt: map['firstAttemptAt'] as int?,
    lastAttemptAt: map['lastAttemptAt'] as int?,
    nextAttemptAt: map['nextAttemptAt'] as int,
    // Up to 0.1.0, nextAttemptAt was the date of both.
    nextResolutionAt: map['pendingRelaySet'] == null
        ? null
        : (map['nextResolutionAt'] ?? map['nextAttemptAt']) as int,
    deliveredAt: map['deliveredAt'] as int?,
    failedAt: map['failedAt'] as int?,
    createdAt: map['createdAt'] as int,
    forcedRelays: map['forcedRelays'] == null
        ? null
        : _relayList(map['forcedRelays']),
    supersededBy: map['supersededBy'] as String?,
    supersededAt: map['supersededAt'] as int?,
    cancelledAt: map['cancelledAt'] as int?,
    deletedBy: map['deletedBy'] as String?,
    pushes: const {},
    // Up to 0.1.3, each attempt sent the event to every relay owed.
    heldBackRelays: _relayList(
      map['heldBackRelays'] ?? (map['lastErrors'] as Map?)?.keys.toList(),
    ),
  );
}

List<RelayUrl> _relayList(Object? urls) => [
  for (final url in (urls as List?) ?? const [])
    ?RelayUrl.tryParse(url as String),
];

Map<RelayUrl, T> _relayMap<T>(Object? map) => {
  for (final MapEntry(:key, :value) in ((map as Map?) ?? const {}).entries)
    ?RelayUrl.tryParse(key as String): value as T,
};

/// What only the queue does with a record.
extension QueuedPublishInternals on QueuedPublish {
  /// The last push `republish` queued to each relay in this run.
  Map<RelayUrl, int> get pushes => _pushes;

  /// The relays that wait for [QueuedPublish.nextAttemptAt]: those that failed
  /// since the wait before it was over. Out of date once that date is past.
  List<RelayUrl> get heldBackRelays => _heldBackRelays;

  /// Whether an attempt has relays to send the event to, or a status to
  /// settle. Otherwise the record only has its relay set to resolve.
  bool get toAttempt =>
      pendingRelaySet == null ||
      forcedRelays != null ||
      remainingRelays.isNotEmpty;

  /// The relays an attempt sends the event to: those `republish` forced, and
  /// those a pending record still owes.
  Set<RelayUrl> get relaysToSend => {
    ...?forcedRelays,
    if (status == QueuedPublishStatus.pending) ...remainingRelays,
  };

  /// Those of [relaysToSend] that no backoff holds back, even before
  /// [QueuedPublish.nextAttemptAt].
  Set<RelayUrl> get readyRelays => {
    ...?forcedRelays,
    ...relaysToSend.difference(heldBackRelays.toSet()),
  };

  /// Returns a copy of this record with the given fields replaced.
  ///
  /// Use `clearDelivered: true` to force-clear [QueuedPublish.deliveredAt]
  /// (`null` arg alone is ambiguous with "leave as-is" for nullable fields).
  /// Same idea for `clearFailed`, `clearForcedRelays` and
  /// `clearResolutionError`. `clearPendingRelaySet` clears
  /// [QueuedPublish.pendingRelaySet] and [QueuedPublish.nextResolutionAt],
  /// `clearSuperseded`
  /// [QueuedPublish.supersededBy] and [QueuedPublish.supersededAt], and
  /// `clearCancelled` [QueuedPublish.cancelledAt] and
  /// [QueuedPublish.deletedBy].
  QueuedPublish copyWith({
    List<RelayUrl>? relays,
    UrlSet? pendingRelaySet,
    int? resolutionAttempts,
    String? resolutionError,
    List<RelayUrl>? ackedRelays,
    Map<RelayUrl, String>? lastErrors,
    Map<RelayUrl, String>? terminalErrors,
    Map<RelayUrl, int>? unreachableRounds,
    Map<RelayUrl, int>? identityRefusals,
    int? attempts,
    int? onlineFailures,
    int? firstAttemptAt,
    int? lastAttemptAt,
    int? nextAttemptAt,
    int? nextResolutionAt,
    int? deliveredAt,
    int? failedAt,
    List<RelayUrl>? forcedRelays,
    String? supersededBy,
    int? supersededAt,
    int? cancelledAt,
    String? deletedBy,
    Map<RelayUrl, int>? pushes,
    List<RelayUrl>? heldBackRelays,
    bool clearDelivered = false,
    bool clearFailed = false,
    bool clearForcedRelays = false,
    bool clearPendingRelaySet = false,
    bool clearResolutionError = false,
    bool clearSuperseded = false,
    bool clearCancelled = false,
  }) {
    return QueuedPublish._(
      id: id,
      account: account,
      event: event,
      relays: relays ?? this.relays,
      pendingRelaySet: clearPendingRelaySet
          ? null
          : (pendingRelaySet ?? this.pendingRelaySet),
      resolutionAttempts: resolutionAttempts ?? this.resolutionAttempts,
      resolutionError: clearResolutionError
          ? null
          : (resolutionError ?? this.resolutionError),
      ackedRelays: ackedRelays ?? this.ackedRelays,
      lastErrors: lastErrors ?? this.lastErrors,
      terminalErrors: terminalErrors ?? this.terminalErrors,
      unreachableRounds: unreachableRounds ?? this.unreachableRounds,
      identityRefusals: identityRefusals ?? this.identityRefusals,
      attempts: attempts ?? this.attempts,
      onlineFailures: onlineFailures ?? this.onlineFailures,
      firstAttemptAt: firstAttemptAt ?? this.firstAttemptAt,
      lastAttemptAt: lastAttemptAt ?? this.lastAttemptAt,
      nextAttemptAt: nextAttemptAt ?? this.nextAttemptAt,
      nextResolutionAt: clearPendingRelaySet
          ? null
          : (nextResolutionAt ?? this.nextResolutionAt),
      deliveredAt: clearDelivered ? null : (deliveredAt ?? this.deliveredAt),
      failedAt: clearFailed ? null : (failedAt ?? this.failedAt),
      createdAt: createdAt,
      forcedRelays: clearForcedRelays
          ? null
          : (forcedRelays ?? this.forcedRelays),
      supersededBy: clearSuperseded
          ? null
          : (supersededBy ?? this.supersededBy),
      supersededAt: clearSuperseded
          ? null
          : (supersededAt ?? this.supersededAt),
      cancelledAt: clearCancelled ? null : (cancelledAt ?? this.cancelledAt),
      deletedBy: clearCancelled ? null : (deletedBy ?? this.deletedBy),
      pushes: pushes ?? _pushes,
      heldBackRelays: heldBackRelays ?? _heldBackRelays,
    );
  }

  /// The record as JSON-compatible values, as its store keeps it.
  Map<String, Object?> toMap() {
    return {
      'id': id,
      'pubkey': account,
      'event': event.toJson(),
      'relays': relays,
      'pendingRelaySet': pendingRelaySet?.toMap(),
      'resolutionAttempts': resolutionAttempts,
      'resolutionError': resolutionError,
      'ackedRelays': ackedRelays,
      'lastErrors': lastErrors,
      'terminalErrors': terminalErrors,
      'inaccessibleAttempts': unreachableRounds,
      'identityRefusals': identityRefusals,
      'attempts': attempts,
      'onlineFailures': onlineFailures,
      'firstAttemptAt': firstAttemptAt,
      'lastAttemptAt': lastAttemptAt,
      'nextAttemptAt': nextAttemptAt,
      'nextResolutionAt': nextResolutionAt,
      'deliveredAt': deliveredAt,
      'failedAt': failedAt,
      'createdAt': createdAt,
      'forcedRelays': forcedRelays,
      'supersededBy': supersededBy,
      'supersededAt': supersededAt,
      'cancelledAt': cancelledAt,
      'deletedBy': deletedBy,
      'heldBackRelays': heldBackRelays,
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
