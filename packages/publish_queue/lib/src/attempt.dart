import 'dart:math';

import 'package:dostr_core/dostr_core.dart';

import 'queued_publish.dart';
import 'unreachable_relays.dart';

/// What one attempt at a record found, relay by relay.
final class Attempt {
  /// The push `PublishQueue.republish` queued, which this attempt consumes.
  final List<RelayUrl>? forced;

  /// The [QueuedPublishInternals.pushes] of the record when this attempt took
  /// [forced], or null when it took no push.
  final int? push;

  /// The relays the record still owed when the attempt started.
  final List<RelayUrl> owed;

  /// The owed relays left out while they wait out their backoff.
  final Map<RelayUrl, UnreachableRelay> waiting;

  /// The relays the event was sent to: [forced] and the owed relays not
  /// [waiting].
  final List<RelayUrl> sent;

  final Map<RelayUrl, RelayPublishOutcome> outcomes;

  /// The rounds in a row each sent relay was found unreachable while online,
  /// across every event, for those it was.
  final Map<RelayUrl, int> unreachableRounds;

  /// What the `PublishFn` threw, if it did.
  final String? publishError;

  /// Whether the device was offline during the attempt, as far as the queue
  /// knows.
  final bool offline;

  final int startedAt;

  const Attempt({
    required this.forced,
    required this.push,
    required this.owed,
    required this.waiting,
    required this.sent,
    required this.outcomes,
    required this.unreachableRounds,
    required this.publishError,
    required this.offline,
    required this.startedAt,
  });
}

/// [current] once [attempt] is recorded: what each relay did, the relays cut
/// off after [maxUnreachableRounds], the status, and when to try again.
QueuedPublish recordAttempt(
  QueuedPublish current,
  Attempt attempt, {
  required int now,
  required int maxUnreachableRounds,
  required Duration initialBackoff,
  required Duration Function(int failures) backoff,
}) {
  final acked = {...current.ackedRelays};
  final errors = {...current.lastErrors};
  final terminalErrors = {...current.terminalErrors};
  final unreachableRounds = {...current.unreachableRounds};

  void unreachable(RelayUrl relay, int rounds, String error) {
    unreachableRounds[relay] = rounds;
    if (rounds >= maxUnreachableRounds) {
      terminalErrors[relay] = '$_cutOffPrefix $error';
      errors.remove(relay);
    } else {
      errors[relay] = error;
    }
  }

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
      }
    } else if (!wasAcked && !wasTerminal) {
      // A relay that acked once keeps its ack through a later failure.
      final error = retryableError(outcome, attempt.publishError);
      if (isAnswer(outcome)) {
        unreachableRounds.remove(relay);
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
  }
  errors.removeWhere((relay, _) => terminalErrors.containsKey(relay));

  final status = settledStatus(current.relays, acked, terminalErrors.keys);
  final delivered = status == QueuedPublishStatus.delivered;
  final failed = status == QueuedPublishStatus.failed;
  final tried = attempt.sent.isNotEmpty;
  final retried = attempt.sent.any(attempt.owed.contains);
  final onlineFailures =
      retried && !attempt.offline && status == QueuedPublishStatus.pending
      ? current.onlineFailures + 1
      : current.onlineFailures;
  final int? nextAttemptAt;
  if (delivered || failed) {
    nextAttemptAt = attempt.startedAt;
  } else if (retried) {
    final delay = attempt.offline ? initialBackoff : backoff(onlineFailures);
    nextAttemptAt = now + delay.inMilliseconds;
  } else if (attempt.waiting.isNotEmpty) {
    nextAttemptAt = attempt.waiting.values.map((w) => w.retryAt).reduce(min);
  } else {
    nextAttemptAt = null;
  }

  return current.copyWith(
    ackedRelays: acked.toList(growable: false),
    lastErrors: errors,
    terminalErrors: terminalErrors,
    unreachableRounds: unreachableRounds,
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
    clearForcedRelays: attempt.push == current.pushes,
  );
}

/// [current] with the terminal timestamps its acks and refusals give, and
/// the push taken at [push] consumed, or null when that changes nothing.
QueuedPublish? settle(QueuedPublish current, int? push, int now) {
  final status = settledStatus(
    current.relays,
    current.ackedRelays,
    current.terminalErrors.keys,
  );
  final setDelivered =
      status == QueuedPublishStatus.delivered && current.deliveredAt == null;
  final setFailed =
      status == QueuedPublishStatus.failed && current.failedAt == null;
  final consumed = current.forcedRelays != null && current.pushes == push;
  if (!setDelivered && !setFailed && !consumed) return null;
  return current.copyWith(
    deliveredAt: setDelivered ? now : null,
    failedAt: setFailed ? now : null,
    clearFailed: setDelivered,
    clearForcedRelays: consumed,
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

const _cutOffPrefix = 'max-inaccessible-attempts:';

/// Whether [terminalError] cut its relay off for staying unreachable, as
/// opposed to a refusal.
bool isCutOff(String terminalError) => terminalError.startsWith(_cutOffPrefix);

/// The relays [record] cut off for staying unreachable.
List<RelayUrl> cutOffRelays(QueuedPublish record) => [
  for (final MapEntry(key: relay, value: error)
      in record.terminalErrors.entries)
    if (isCutOff(error)) relay,
];

/// [record] with [relays] no longer cut off, retried at [now] from the first
/// round.
QueuedPublish reopen(QueuedPublish record, List<RelayUrl> relays, int now) =>
    record.copyWith(
      terminalErrors: {...record.terminalErrors}
        ..removeWhere((relay, _) => relays.contains(relay)),
      unreachableRounds: {...record.unreachableRounds}
        ..removeWhere((relay, _) => relays.contains(relay)),
      onlineFailures: 0,
      nextAttemptAt: now,
      clearFailed: true,
    );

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
          final refusal? when !isCutOff(refusal) => refusal,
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

/// Whether the relay answered, accepting the event or not.
bool isAnswer(RelayPublishOutcome? outcome) => switch (outcome?.status) {
  RelayPublishStatus.accepted || RelayPublishStatus.refused => true,
  _ => false,
};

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
  RelayFailureKind.connectionFull,
  RelayFailureKind.requestEnded,
};
