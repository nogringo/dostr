import 'dart:math';

import 'package:dostr_blossom_url/dostr_blossom_url.dart';

import 'blossom_http.dart';
import 'queued_upload.dart';
import 'unreachable_servers.dart';

/// The failures it takes to give up on a server besides `giveUpAfter`, which
/// also runs while the app is closed or the device offline.
const _minFailures = 12;

/// What one attempt at a record did, server by server.
final class Attempt {
  /// The servers left out while they wait out their backoff.
  final Map<BlossomServerUrl, ServerWait> waiting;

  /// The servers the attempt sent the blob to: the owed servers and those
  /// `reupload` forced, save those [waiting].
  final List<BlossomServerUrl> sent;

  /// The servers of [sent] whose answer, or lack of one, was saved as it
  /// came back.
  final Set<BlossomServerUrl> saved;

  /// The servers of [saved] the whole blob was uploaded to for a
  /// [BlossomAnswer.isUploadDenial].
  final Set<BlossomServerUrl> denied;

  /// What failed the attempt before the servers not [saved] could answer.
  final String? error;

  /// Whether [error] is the signer of the record's account turning the
  /// signature down, or the app cancelling the request.
  final bool signerRefused;

  /// Whether [error] is the blob missing from the cache, or unreadable in it.
  final bool blobMissing;

  /// Whether the device was offline during the attempt, as far as the queue
  /// knows.
  final bool offline;

  /// Whether the device was online during the attempt, as far as the queue
  /// knows. Neither this nor [offline] when nothing tells.
  final bool online;

  final int startedAt;

  const Attempt({
    required this.waiting,
    required this.sent,
    required this.saved,
    required this.denied,
    required this.error,
    required this.signerRefused,
    this.blobMissing = false,
    required this.offline,
    required this.online,
    required this.startedAt,
  });
}

/// [current] once [attempt] is recorded: the error of each server still owed
/// an answer, the status, and when to try again. A record that `enqueue` or
/// `reupload` [madeDue] during the attempt stays due. Another attempt at the
/// record may have been recorded since this one started, or be in flight, and
/// servers of this one may still wait their turn: it does not answer for these
/// servers, [elsewhere].
///
/// The servers of the attempt still owed are cut off, which settles the record
/// if it owes no other, when the signer refused, or when the attempt ran
/// online [giveUpAfter] after the first one that left a server owed and is at
/// least the twelfth to do so, unless its server set is still to resolve. An
/// attempt that found the blob missing from the cache, or unreadable in it,
/// counts as online, since no network brings it back. So does one that only
/// skipped servers found unreachable while online, or the records queued last
/// for a dead server would never count, but not one that skipped a server
/// asking for fewer requests, which may take the blob in its turn, or one that
/// denied the blob, which counted then.
///
/// A server that denied the blob once it was sent whole is left out for
/// [deniedBackoff], which grows with its own denials: a 500 as it comes back
/// from a long outage is a first denial. The record is due after [backoff],
/// or, when every server it owes is left out, once the first of their waits
/// ends.
QueuedUpload recordAttempt(
  QueuedUpload current,
  Attempt attempt, {
  required int now,
  required Set<BlossomServerUrl> elsewhere,
  required bool madeDue,
  required Duration initialBackoff,
  required Duration? giveUpAfter,
  required Duration Function(int failures) backoff,
  required Duration Function(int denials) deniedBackoff,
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
  final left = {
    for (final server in {...attempt.waiting.keys, ...attempt.sent})
      if (!elsewhere.contains(server) &&
          (remaining.contains(server) ||
              (current.forcedServers?.contains(server) ?? false)))
        server,
  };
  final owes = left.isNotEmpty;
  final tried = attempt.sent.isNotEmpty;
  final onlineFailures = tried && owes && !attempt.offline
      ? current.onlineFailures + 1
      : current.onlineFailures;
  final skippedDead = attempt.waiting.entries.any(
    (skipped) => left.contains(skipped.key) && skipped.value.unreachable,
  );
  final failingOnline =
      owes &&
      !madeDue &&
      (tried
          ? attempt.online || attempt.blobMissing
          : skippedDead && !attempt.offline);
  // A start ahead of now means the clock was set back.
  final counting = switch (current.failingSince) {
    final since? => since <= now,
    null => false,
  };
  final failingSince = counting
      ? current.failingSince
      : failingOnline
      ? attempt.startedAt
      : null;
  final failingAttempts =
      (counting ? current.failingAttempts : 0) + (failingOnline ? 1 : 0);
  final denials = {
    if (!madeDue)
      for (final server in attempt.denied)
        if (left.contains(server)) server: (current.denials[server] ?? 0) + 1,
  };
  final denied = {
    for (final MapEntry(key: server, value: count) in denials.entries)
      server: now + deniedBackoff(count).inMilliseconds,
  };
  final int nextAttemptAt;
  if (!current.owesServers) {
    nextAttemptAt = attempt.startedAt;
  } else if (madeDue) {
    nextAttemptAt = min(current.nextAttemptAt, now);
  } else if (owes) {
    final waits = [
      for (final server in {...remaining, ...?current.forcedServers})
        if (!elsewhere.contains(server))
          denied[server] ?? attempt.waiting[server]?.retryAt,
    ];
    final delay = attempt.offline ? initialBackoff : backoff(onlineFailures);
    nextAttemptAt = waits.contains(null)
        ? now + delay.inMilliseconds
        : waits.nonNulls.reduce(min);
  } else {
    nextAttemptAt = current.nextAttemptAt;
  }

  // One ahead of now means the clock was set back.
  final lastAttemptAt = switch (current.lastAttemptAt) {
    final last? when last <= now => max(last, attempt.startedAt),
    _ => attempt.startedAt,
  };

  final recorded = current.copyWith(
    lastErrors: errors,
    deniedUntil: {
      for (final MapEntry(key: server, value: end)
          in current.deniedUntil.entries)
        if (!attempt.sent.contains(server)) server: end,
      ...denied,
    },
    denials: {...current.denials, ...denials},
    attempts: tried ? current.attempts + 1 : null,
    onlineFailures: onlineFailures,
    failingSince: failingSince,
    failingAttempts: failingAttempts,
    clearFailingSince: failingSince == null,
    firstAttemptAt: tried
        ? min(current.firstAttemptAt ?? attempt.startedAt, attempt.startedAt)
        : null,
    lastAttemptAt: tried ? lastAttemptAt : null,
    nextAttemptAt: nextAttemptAt,
    heldBackServers: {
      if (now < current.nextAttemptAt) ...current.heldBackServers,
      ...left,
    }.toList(growable: false),
    deliveredAt: settled ? (current.deliveredAt ?? now) : null,
  );
  if (!owes || madeDue) return recorded;
  if (attempt.signerRefused) {
    return _cutOff(
      recorded,
      left,
      (_) => '$signerRefusedPrefix ${attempt.error}',
      now,
    );
  }
  if (current.pendingServerSet == null &&
      failingOnline &&
      giveUpAfter != null &&
      failingAttempts >= _minFailures &&
      now - failingSince! >= giveUpAfter.inMilliseconds) {
    return _cutOff(
      recorded,
      left,
      (server) => '$gaveUpPrefix ${errors[server] ?? 'no answer'}',
      now,
    );
  }
  return recorded;
}

/// [record] with the servers of [cut] cut off with the reason [reason] gives
/// each, a push `reupload` queued included, and settled at [now] if it owes no
/// other.
QueuedUpload _cutOff(
  QueuedUpload record,
  Set<BlossomServerUrl> cut,
  String Function(BlossomServerUrl server) reason,
  int now,
) {
  final forced = [
    for (final server in record.forcedServers ?? const <BlossomServerUrl>[])
      if (!cut.contains(server)) server,
  ];
  final left = record.copyWith(
    rejectedServers: {
      ...record.rejectedServers,
      for (final server in cut) server: reason(server),
    },
    lastErrors: {
      for (final MapEntry(:key, :value) in record.lastErrors.entries)
        if (!cut.contains(key)) key: value,
    },
    deniedUntil: {
      for (final MapEntry(:key, :value) in record.deniedUntil.entries)
        if (!cut.contains(key)) key: value,
    },
    denials: {
      for (final MapEntry(:key, :value) in record.denials.entries)
        if (!cut.contains(key)) key: value,
    },
    forcedServers: forced,
    clearForcedServers: forced.isEmpty,
  );
  return left.answeredByAll
      ? left.copyWith(deliveredAt: left.deliveredAt ?? now)
      : left;
}

/// [current] once [server] gave [answer] to the attempt that started with
/// [pushes], the [QueuedUploadInternals.pushes] of the record then. An ack or a
/// refusal ends the push to [server], unless `reupload` queued another since.
/// Null when the answer changes nothing.
QueuedUpload? recordAnswer(
  QueuedUpload current,
  BlossomServerUrl server,
  BlossomAnswer answer,
  Map<BlossomServerUrl, int> pushes,
) {
  if (!answer.isSuccess && !current.awaitsAnswerFrom(server)) return null;
  final errors = Map.of(current.lastErrors);
  if (!answer.isSuccess && !answer.isRefusal) {
    return current.copyWith(
      lastErrors: errors..[server] = '$answer',
      heldBackServers: {...current.heldBackServers, server}.toList(),
    );
  }
  final rejected = Map.of(current.rejectedServers);
  if (answer.isSuccess) {
    rejected.remove(server);
  } else {
    rejected[server] = '$answer';
  }
  final ended =
      pushes[server] == current.pushes[server] &&
      (current.forcedServers?.contains(server) ?? false);
  final forced = ended ? ([...?current.forcedServers]..remove(server)) : null;
  return current.copyWith(
    ackedServers: answer.isSuccess
        ? {...current.ackedServers, server}.toList()
        : null,
    lastErrors: errors..remove(server),
    rejectedServers: rejected,
    denials: Map.of(current.denials)..remove(server),
    forcedServers: forced,
    clearForcedServers: forced != null && forced.isEmpty,
  );
}

/// [current] settled at [now] if every server answered, and without a push to
/// no server. Null when nothing changes.
QueuedUpload? settle(QueuedUpload current, int now) {
  final emptyPush = current.forcedServers?.isEmpty ?? false;
  final settles = current.deliveredAt == null && current.answeredByAll;
  if (!emptyPush && !settles) return null;
  return current.copyWith(
    deliveredAt: settles ? now : null,
    clearForcedServers: emptyPush,
  );
}
