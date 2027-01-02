import 'dart:math';

import 'package:dostr_core/dostr_core.dart';

import 'queued_publish.dart';
import 'unreachable_relays.dart';

/// What one attempt at a record found, relay by relay.
final class Attempt {
  /// The [QueuedPublishInternals.pushes] of the record when this attempt
  /// started. It consumes those to the relays it [sent] the event to, not one
  /// `PublishQueue.republish` queued since.
  final Map<RelayUrl, int> pushes;

  /// The relays of the attempt the record owed when it started, those
  /// [waiting] included.
  final List<RelayUrl> owed;

  /// The owed relays left out while they wait out their backoff.
  final Map<RelayUrl, UnreachableRelay> waiting;

  /// The relays the event was sent to.
  final List<RelayUrl> sent;

  final Map<RelayUrl, RelayPublishOutcome> outcomes;

  /// The rounds in a row each sent relay was found unreachable while online,
  /// across every event, for those it was.
  final Map<RelayUrl, int> unreachableRounds;

  /// What the `PublishFn` threw for the relays it did.
  final Map<RelayUrl, String> publishErrors;

  /// Whether the device was offline during the attempt, as far as the queue
  /// knows.
  final bool offline;

  final int startedAt;

  const Attempt({
    required this.pushes,
    required this.owed,
    required this.waiting,
    required this.sent,
    required this.outcomes,
    required this.unreachableRounds,
    required this.publishErrors,
    required this.offline,
    required this.startedAt,
  });
}

/// [current] once [attempt] is recorded: what each relay did, the relays cut
/// off after [maxUnreachableRounds] rounds unreachable or attempts asking for
/// an identity, the status, and when to try again. Another attempt at the
/// record may be in flight, or recorded since this one started, and relays may
/// wait for a publish slot: this one does not answer for these relays,
/// [elsewhere]. The backoff grows once for the attempts that fail before it
/// runs out, or an event whose relays each got their turn would wait longer.
QueuedPublish recordAttempt(
  QueuedPublish current,
  Attempt attempt, {
  required int now,
  required Set<RelayUrl> elsewhere,
  required int maxUnreachableRounds,
  required Duration initialBackoff,
  required Duration Function(int failures) backoff,
}) {
  final acked = {...current.ackedRelays};
  final errors = {...current.lastErrors};
  final terminalErrors = {...current.terminalErrors};
  final unreachableRounds = {...current.unreachableRounds};
  final identityRefusals = {...current.identityRefusals};

  void tally(
    Map<RelayUrl, int> counts,
    CutOff cutOff,
    RelayUrl relay,
    int rounds,
    String error,
  ) {
    counts[relay] = rounds;
    if (rounds >= maxUnreachableRounds) {
      terminalErrors[relay] = '${cutOff.prefix} $error';
      errors.remove(relay);
    } else {
      errors[relay] = error;
    }
  }

  void unreachable(RelayUrl relay, int rounds, String error) =>
      tally(unreachableRounds, CutOff.unreachable, relay, rounds, error);

  for (final relay in attempt.sent) {
    final outcome = attempt.outcomes[relay];
    final wasAcked = current.ackedRelays.contains(relay);
    final wasTerminal = current.terminalErrors.containsKey(relay);
    if (outcome != null && outcome.accepted) {
      acked.add(relay);
    } else if (terminalError(outcome) case final error?) {
      if (!wasAcked) {
        terminalErrors[relay] = error;
        unreachableRounds.remove(relay);
        identityRefusals.remove(relay);
      }
    } else if (!wasAcked && !wasTerminal) {
      // A relay that acked once keeps its ack through a later failure.
      final error = retryableError(outcome, attempt.publishErrors[relay]);
      if (asksForIdentity(outcome)) {
        unreachableRounds.remove(relay);
        final refusals = (identityRefusals[relay] ?? 0) + 1;
        tally(identityRefusals, CutOff.identity, relay, refusals, error);
      } else if (isAnswer(outcome)) {
        unreachableRounds.remove(relay);
        identityRefusals.remove(relay);
        errors[relay] = error;
      } else if (attempt.unreachableRounds[relay] case final rounds?) {
        final count = (unreachableRounds[relay] ?? 0) + 1;
        unreachable(relay, max(count, rounds), error);
      } else {
        errors[relay] = error;
      }
    }
  }
  for (final MapEntry(key: relay, value: skipped) in attempt.waiting.entries) {
    if (current.ackedRelays.contains(relay) ||
        current.terminalErrors.containsKey(relay)) {
      continue;
    }
    final count = unreachableRounds[relay] ?? 0;
    unreachable(relay, max(count, skipped.failures), skipped.error);
  }
  for (final relay in acked) {
    errors.remove(relay);
    terminalErrors.remove(relay);
    unreachableRounds.remove(relay);
    identityRefusals.remove(relay);
  }
  errors.removeWhere((relay, _) => terminalErrors.containsKey(relay));

  final status = settledStatus(current.relays, acked, terminalErrors.keys);
  final resolved = current.pendingRelaySet == null;
  final delivered = resolved && status == QueuedPublishStatus.delivered;
  final failed = resolved && status == QueuedPublishStatus.failed;
  final tried = attempt.sent.isNotEmpty;
  bool unsettled(RelayUrl relay) =>
      !acked.contains(relay) && !terminalErrors.containsKey(relay);
  final retried = attempt.sent.any(attempt.owed.contains);
  final leftOwed = retried && attempt.owed.any(unsettled);
  final newRound = attempt.startedAt >= current.nextAttemptAt;
  final onlineFailures = leftOwed && !attempt.offline && newRound
      ? current.onlineFailures + 1
      : current.onlineFailures;
  final int? nextAttemptAt;
  if (status != QueuedPublishStatus.pending) {
    nextAttemptAt = attempt.startedAt;
  } else if (leftOwed) {
    final delay = attempt.offline ? initialBackoff : backoff(onlineFailures);
    nextAttemptAt = now + delay.inMilliseconds;
  } else if (attempt.waiting.isNotEmpty &&
      current.relays
          .where((relay) => unsettled(relay) && !elsewhere.contains(relay))
          .every(attempt.waiting.containsKey)) {
    nextAttemptAt = attempt.waiting.values.map((w) => w.retryAt).reduce(min);
  } else {
    nextAttemptAt = null;
  }
  final heldBack = {
    if (now < current.nextAttemptAt) ...current.heldBackRelays,
    ...attempt.sent,
    ...attempt.waiting.keys,
  }.where(unsettled);
  final forcedLeft = [
    for (final relay in current.forcedRelays ?? const <RelayUrl>[])
      if (!attempt.sent.contains(relay) ||
          attempt.pushes[relay] != current.pushes[relay])
        relay,
  ];

  return current.copyWith(
    ackedRelays: acked.toList(growable: false),
    lastErrors: errors,
    terminalErrors: terminalErrors,
    unreachableRounds: unreachableRounds,
    identityRefusals: identityRefusals,
    attempts: tried ? current.attempts + 1 : null,
    onlineFailures: onlineFailures,
    firstAttemptAt: tried
        ? (current.firstAttemptAt ?? attempt.startedAt)
        : null,
    lastAttemptAt: tried ? attempt.startedAt : null,
    nextAttemptAt: nextAttemptAt,
    deliveredAt: delivered ? (current.deliveredAt ?? now) : null,
    failedAt: failed ? (current.failedAt ?? now) : null,
    clearFailed: !failed,
    forcedRelays: forcedLeft,
    clearForcedRelays: forcedLeft.isEmpty,
    heldBackRelays: heldBack.toList(growable: false),
  );
}

/// [current] with the terminal timestamps its acks and refusals give, and
/// without a push to no relay, or null when that changes nothing.
QueuedPublish? settle(QueuedPublish current, int now) {
  final status = settledStatus(
    current.relays,
    current.ackedRelays,
    current.terminalErrors.keys,
  );
  final resolved = current.pendingRelaySet == null;
  final setDelivered =
      resolved &&
      status == QueuedPublishStatus.delivered &&
      current.deliveredAt == null;
  final setFailed =
      resolved &&
      status == QueuedPublishStatus.failed &&
      current.failedAt == null;
  final emptyPush = current.forcedRelays?.isEmpty ?? false;
  if (!setDelivered && !setFailed && !emptyPush) return null;
  return current.copyWith(
    deliveredAt: setDelivered ? now : null,
    failedAt: setFailed ? now : null,
    clearFailed: setDelivered,
    clearForcedRelays: emptyPush,
  );
}

/// `delivered` once every relay acked, `failed` once every relay acked or
/// refused for good with at least one refusal, `pending` otherwise.
QueuedPublishStatus settledStatus(
  List<RelayUrl> relays,
  Iterable<RelayUrl> ackedRelays,
  Iterable<RelayUrl> terminalRelays,
) {
  if (relays.isEmpty) return QueuedPublishStatus.failed;
  final acked = ackedRelays.toSet();
  final terminal = terminalRelays.toSet();
  if (relays.every(acked.contains)) return QueuedPublishStatus.delivered;
  final allSettled = relays.every(
    (relay) => acked.contains(relay) || terminal.contains(relay),
  );
  return allSettled && relays.any(terminal.contains)
      ? QueuedPublishStatus.failed
      : QueuedPublishStatus.pending;
}

/// Why the queue cut a relay off an event itself, as opposed to a refusal of
/// the relay.
enum CutOff {
  /// The relay stayed unreachable while online. One answer, for any event,
  /// reopens it.
  unreachable('max-inaccessible-attempts:'),

  /// The relay kept asking for an identity the auth policy did not give,
  /// which depends on the event and its account.
  identity('max-identity-refusals:');

  /// What starts the terminal error of a relay cut off this way.
  final String prefix;

  const CutOff(this.prefix);

  /// Why [terminalError] cut its relay off, or null for a refusal.
  static CutOff? of(String terminalError) => values
      .where((cutOff) => terminalError.startsWith(cutOff.prefix))
      .firstOrNull;
}

/// The relays [record] cut off, for [why] alone when given.
List<RelayUrl> cutOffRelays(QueuedPublish record, [CutOff? why]) => [
  for (final MapEntry(key: relay, value: error)
      in record.terminalErrors.entries)
    if (CutOff.of(error) case final cutOff? when why == null || cutOff == why)
      relay,
];

/// [record] with [relays] no longer cut off, retried at [now] from the first
/// round.
QueuedPublish reopen(QueuedPublish record, List<RelayUrl> relays, int now) =>
    record.copyWith(
      terminalErrors: {...record.terminalErrors}
        ..removeWhere((relay, _) => relays.contains(relay)),
      unreachableRounds: {...record.unreachableRounds}
        ..removeWhere((relay, _) => relays.contains(relay)),
      identityRefusals: {...record.identityRefusals}
        ..removeWhere((relay, _) => relays.contains(relay)),
      onlineFailures: 0,
      nextAttemptAt: now,
      clearFailed: true,
    );

/// [current] once cancelled at [now], by the deletion request [deletedBy] if
/// given: a pending record stops its retries and drops its relay set still to
/// resolve, and any record drops the push `republish` queued. Null when that
/// changes nothing.
QueuedPublish? cancelled(QueuedPublish current, int now, {String? deletedBy}) {
  if (current.status == QueuedPublishStatus.pending) {
    return current.copyWith(
      cancelledAt: now,
      deletedBy: deletedBy,
      clearPendingRelaySet: true,
      clearForcedRelays: true,
    );
  }
  if (current.forcedRelays == null) return null;
  return current.copyWith(clearForcedRelays: true);
}

/// Whether [event] is past its NIP-40 expiration at [now].
bool hasExpired(Nip01Event event, int now) =>
    switch (int.tryParse(event.getFirstTag('expiration') ?? '')) {
      final expiration? => expiration * 1000 <= now,
      null => false,
    };

/// [current] once its event expired: a pending or failed record is refused
/// for good by the relays that did not accept it, a relay cut off included,
/// and drops its relay set still to resolve. Any record drops the push
/// `republish` queued. Null when that changes nothing.
QueuedPublish? expire(QueuedPublish current, int now) {
  final before = current.status;
  if (before != QueuedPublishStatus.pending &&
      before != QueuedPublishStatus.failed) {
    return current.forcedRelays == null
        ? null
        : current.copyWith(clearForcedRelays: true);
  }
  if (before == QueuedPublishStatus.failed &&
      current.forcedRelays == null &&
      cutOffRelays(current).isEmpty) {
    return null;
  }
  final acked = current.ackedRelays.toSet();
  final terminalErrors = {
    for (final relay in current.relays)
      if (!acked.contains(relay))
        relay: switch (current.terminalErrors[relay]) {
          final refusal? when CutOff.of(refusal) == null => refusal,
          _ => _expired,
        },
  };
  final status = settledStatus(current.relays, acked, terminalErrors.keys);
  return current.copyWith(
    clearPendingRelaySet: true,
    resolutionError: current.pendingRelaySet == null
        ? null
        : 'the event expired before its relay set resolved',
    lastErrors: const {},
    terminalErrors: terminalErrors,
    unreachableRounds: const {},
    identityRefusals: const {},
    deliveredAt: status == QueuedPublishStatus.delivered
        ? (current.deliveredAt ?? now)
        : null,
    failedAt: status == QueuedPublishStatus.failed
        ? (current.failedAt ?? now)
        : null,
    clearForcedRelays: true,
  );
}

const _expired = 'expired: the event expired before this relay accepted it';

/// Whether the relay answered: it accepted the event, refused it, or asked
/// for an identity.
bool isAnswer(RelayPublishOutcome? outcome) => switch (outcome?.status) {
  RelayPublishStatus.accepted || RelayPublishStatus.refused => true,
  _ => asksForIdentity(outcome),
};

/// Whether the relay asked for an identity that the auth policy of the
/// publish does not give.
bool asksForIdentity(RelayPublishOutcome? outcome) =>
    outcome?.failure?.kind == RelayFailureKind.identityNotAllowed;

/// Why [outcome] refuses the event for good, or null when retrying may help.
String? terminalError(RelayPublishOutcome? outcome) => switch (outcome) {
  RelayPublishOutcome(status: RelayPublishStatus.refused, :final message) =>
    _hasTerminalPrefix(message) ? message : null,
  RelayPublishOutcome(:final failure?)
      when _terminalFailures.contains(failure.kind) =>
    '$failure',
  _ => null,
};

bool _hasTerminalPrefix(String message) {
  final prefixEnd = message.indexOf(':');
  if (prefixEnd <= 0) return false;
  final prefix = message.substring(0, prefixEnd).trim().toLowerCase();
  return _terminalOkFalsePrefixes.contains(prefix);
}

String retryableError(RelayPublishOutcome? outcome, String? publishError) =>
    switch (outcome) {
      null || RelayPublishOutcome(status: RelayPublishStatus.pending) =>
        publishError ?? 'no response',
      RelayPublishOutcome(status: RelayPublishStatus.timedOut) => 'timed out',
      RelayPublishOutcome(status: RelayPublishStatus.failed, :final failure) =>
        '${failure ?? 'failed'}',
      RelayPublishOutcome(:final message) =>
        message.isEmpty ? 'refused' : message,
    };

/// Whether [outcome] says the relay could not be reached, as opposed to a
/// relay that answered or an identity it could not use.
bool isUnreachable(RelayPublishOutcome? outcome, String? publishError) =>
    switch (outcome) {
      null => publishError == null,
      RelayPublishOutcome(
        status: RelayPublishStatus.pending || RelayPublishStatus.timedOut,
      ) =>
        true,
      RelayPublishOutcome(status: RelayPublishStatus.failed, :final failure) =>
        _unreachableFailures.contains(failure?.kind),
      _ => false,
    };

const _terminalOkFalsePrefixes = <String>{
  'blocked',
  'invalid',
  'mute',
  'pow',
  'restricted',
};

const _terminalFailures = <RelayFailureKind>{
  RelayFailureKind.blocked,
  RelayFailureKind.messageTooLong,
};

const _unreachableFailures = <RelayFailureKind>{
  RelayFailureKind.unreachable,
  RelayFailureKind.connectionLost,
  RelayFailureKind.requestEnded,
};
