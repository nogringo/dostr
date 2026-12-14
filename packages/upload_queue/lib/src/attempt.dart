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

  /// Whether [error] is the signer of the record's account turning the
  /// signature down, or the app cancelling the request.
  final bool signerRefused;

  /// Whether [error] is the blob missing from the cache.
  final bool blobMissing;

  /// Whether the device was offline during the attempt, as far as the queue
  /// knows.
  final bool offline;

  /// Whether the device was online during the attempt, as far as the queue
  /// knows. Neither this nor [offline] when nothing tells.
  final bool online;

  final int startedAt;

  const Attempt({
    required this.owed,
    required this.waiting,
    required this.sent,
    required this.saved,
    required this.error,
    required this.signerRefused,
    this.blobMissing = false,
    required this.offline,
    required this.online,
    required this.startedAt,
  });
}

/// What starts the reason of a server cut off because the signer of the
/// record's account turned the signature down.
const signerRefusedPrefix = 'signer-refused:';

/// What starts the reason of a server cut off once `giveUpAfter` passed.
const gaveUpPrefix = 'gave-up:';

/// Whether [reason], from `rejectedServers`, is a cut-off of the queue
/// rather than a refusal of the server.
bool isCutOff(String reason) =>
    reason.startsWith(signerRefusedPrefix) || reason.startsWith(gaveUpPrefix);

/// [current] once [attempt] is recorded: the error of each server still owed
/// an answer, the status, and when to try again. A record that `enqueue` or
/// `reupload` [madeDue] during the attempt stays due.
///
/// The servers still owed are cut off, and the record settles, when the
/// signer refused, or when the attempt ran online [giveUpAfter] after the
/// first one that left a server owed. An attempt that found the blob missing
/// from the cache counts as online, since no network brings it back.
QueuedUpload recordAttempt(
  QueuedUpload current,
  Attempt attempt, {
  required int now,
  required bool madeDue,
  required Duration initialBackoff,
  required Duration? giveUpAfter,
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
  final failingOnline =
      tried && owes && (attempt.online || attempt.blobMissing) && !madeDue;
  final failingSince = switch (current.failingSince) {
    // A start ahead of the attempt means the clock was set back.
    final since? when since <= attempt.startedAt => since,
    _ when failingOnline => attempt.startedAt,
    _ => null,
  };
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

  final recorded = current.copyWith(
    lastErrors: errors,
    attempts: tried ? current.attempts + 1 : null,
    onlineFailures: onlineFailures,
    failingSince: failingSince,
    clearFailingSince: failingSince == null,
    firstAttemptAt: tried
        ? (current.firstAttemptAt ?? attempt.startedAt)
        : null,
    lastAttemptAt: tried ? attempt.startedAt : null,
    nextAttemptAt: nextAttemptAt,
    deliveredAt: settled ? (current.deliveredAt ?? now) : null,
  );
  if (!owes || madeDue || current.pendingServerSet != null) return recorded;
  if (attempt.signerRefused) {
    return _cutOff(
      recorded,
      (_) => '$signerRefusedPrefix ${attempt.error}',
      now,
    );
  }
  if (failingOnline &&
      giveUpAfter != null &&
      now - failingSince! >= giveUpAfter.inMilliseconds) {
    return _cutOff(
      recorded,
      (server) => '$gaveUpPrefix ${errors[server] ?? 'no answer'}',
      now,
    );
  }
  return recorded;
}

/// [record] settled at [now], every server it still owes an answer cut off
/// with the reason [reason] gives it, a push `reupload` queued included.
QueuedUpload _cutOff(
  QueuedUpload record,
  String Function(BlossomServerUrl server) reason,
  int now,
) {
  final cut = {...record.remainingServers, ...?record.forcedServers};
  return record.copyWith(
    rejectedServers: {
      ...record.rejectedServers,
      for (final server in cut) server: reason(server),
    },
    lastErrors: {
      for (final MapEntry(:key, :value) in record.lastErrors.entries)
        if (!cut.contains(key)) key: value,
    },
    clearForcedServers: true,
    deliveredAt: record.deliveredAt ?? now,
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
