import 'package:dostr_blossom_url/dostr_blossom_url.dart';

import 'blossom_http.dart';
import 'queued_upload.dart';

/// What one attempt at a record did, server by server.
final class Attempt {
  /// The servers the attempt sent the blob to: those `reupload` forced and
  /// those the record still owed.
  final List<BlossomServerUrl> sent;

  /// The servers of [sent] whose answer, or lack of one, was saved as it
  /// came back.
  final Set<BlossomServerUrl> saved;

  /// What failed the attempt before the servers not [saved] could answer.
  final String? error;

  final int startedAt;

  const Attempt({
    required this.sent,
    required this.saved,
    required this.error,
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
  required Duration Function(int attempts) backoff,
}) {
  final errors = {...current.lastErrors};
  for (final server in attempt.sent) {
    if (!attempt.saved.contains(server) && current.awaitsAnswerFrom(server)) {
      errors[server] = attempt.error ?? 'no answer';
    }
  }
  final attempts = current.attempts + 1;
  final settled = current.answeredByAll;
  return current.copyWith(
    lastErrors: errors,
    attempts: attempts,
    firstAttemptAt: current.firstAttemptAt ?? attempt.startedAt,
    lastAttemptAt: attempt.startedAt,
    nextAttemptAt: settled && current.forcedServers == null
        ? attempt.startedAt
        : madeDue
        ? current.nextAttemptAt
        : now + backoff(attempts).inMilliseconds,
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
