import 'dart:math';

import 'package:dostr_blossom_url/dostr_blossom_url.dart';

import 'blossom_http.dart';
import 'queued_upload.dart';
import 'unreachable_servers.dart';

/// What one attempt at a record did, server by server.
final class Attempt {
  /// The servers the record still owed when the attempt started.
  final List<BlossomServerUrl> owed;

  /// The owed servers left out while they wait out their backoff.
  final Map<BlossomServerUrl, UnreachableServer> waiting;

  /// The servers the attempt sent the blob to: those `reupload` forced and
  /// the owed servers not [waiting].
  final List<BlossomServerUrl> sent;

  /// The servers of [sent] whose answer, or lack of one, was saved as it
  /// came back.
  final Set<BlossomServerUrl> saved;

  /// What failed the attempt before the servers not [saved] could answer.
  final String? error;

  /// Whether the device was offline during the attempt, as far as the queue
  /// knows.
  final bool offline;

  final int startedAt;

  const Attempt({
    required this.owed,
    required this.waiting,
    required this.sent,
    required this.saved,
    required this.error,
    required this.offline,
    required this.startedAt,
  });
}

/// [current] once [attempt] is recorded: the error of each server still owed
/// an answer, the status, and when to try again. A record that `enqueue` or
/// `reupload` [madeDue] during the attempt stays due.
QueuedUpload recordAttempt(
  QueuedUpload current,
  Attempt attempt, {
  required int now,
  required bool madeDue,
  required Duration initialBackoff,
  required Duration Function(int failures) backoff,
}) {
  final errors = {...current.lastErrors};
  for (final server in attempt.sent) {
    if (!attempt.saved.contains(server) && current.awaitsAnswerFrom(server)) {
      errors[server] = attempt.error ?? 'no answer';
    }
  }
  final remaining = current.remainingServers.toSet();
  for (final MapEntry(key: server, value: skipped) in attempt.waiting.entries) {
    if (remaining.contains(server)) errors[server] = skipped.error;
  }

  final settled = current.answeredByAll;
  final owes = !settled || current.forcedServers != null;
  final tried = attempt.sent.isNotEmpty;
  final onlineFailures = tried && owes && !attempt.offline
      ? current.onlineFailures + 1
      : current.onlineFailures;
  final int nextAttemptAt;
  if (!owes) {
    nextAttemptAt = attempt.startedAt;
  } else if (madeDue) {
    nextAttemptAt = current.nextAttemptAt;
  } else if (tried) {
    final delay = attempt.offline ? initialBackoff : backoff(onlineFailures);
    nextAttemptAt = now + delay.inMilliseconds;
  } else if (attempt.waiting.isNotEmpty) {
    nextAttemptAt = attempt.waiting.values.map((w) => w.retryAt).reduce(min);
  } else {
    nextAttemptAt = current.nextAttemptAt;
  }

  return current.copyWith(
    lastErrors: errors,
    attempts: tried ? current.attempts + 1 : null,
    onlineFailures: onlineFailures,
    firstAttemptAt: tried
        ? (current.firstAttemptAt ?? attempt.startedAt)
        : null,
    lastAttemptAt: tried ? attempt.startedAt : null,
    nextAttemptAt: nextAttemptAt,
    deliveredAt: settled ? (current.deliveredAt ?? now) : null,
  );
}

/// [current] once [server] gave [answer] to the attempt that took the push
/// [push]. An ack or a refusal ends the push to [server] `reupload` queued,
/// when it is the one [push] counted. Null when the answer changes nothing.
QueuedUpload? recordAnswer(
  QueuedUpload current,
  BlossomServerUrl server,
  BlossomAnswer answer,
  int? push,
) {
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
}

/// [current] settled at [now] if every server answered, its push consumed
/// when it is the one [push] counted. Null when nothing changes.
QueuedUpload? settle(QueuedUpload current, int? push, int now) {
  final consumed = push != null && current.pushes == push;
  final settles = current.deliveredAt == null && current.answeredByAll;
  if (!consumed && !settles) return null;
  return current.copyWith(
    deliveredAt: settles ? now : null,
    clearForcedServers: consumed,
  );
}
