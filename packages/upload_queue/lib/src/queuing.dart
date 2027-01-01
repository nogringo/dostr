import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_url_set/dostr_url_set.dart';

import 'queued_upload.dart';
import 'server_set_resolution.dart';

/// The record of the blob [sha256] queued at [now] under [account] for
/// [servers], and [pendingSet] when it needs a lookup: a new one, or
/// [existing] with them merged in, due at once with its backoff reset, that
/// of the servers that denied the blob included. The servers the queue cut off
/// itself are owed the blob again.
QueuedUpload enqueued(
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
    rejectedServers: {
      for (final MapEntry(:key, :value) in existing.rejectedServers.entries)
        if (rejectionCauseOf(value) == RejectionCause.server) key: value,
    },
    contentType: existing.contentType == null ? contentType : null,
    pendingServerSet: pending == null || pendingSet == null
        ? pending ?? pendingSet
        : joinServerSets(pending, pendingSet),
    resolutionAttempts: pendingSet == null ? null : 0,
    clearResolutionError: pendingSet != null,
    deniedUntil: const {},
    denials: const {},
    onlineFailures: 0,
    clearFailingSince: true,
    nextAttemptAt: now,
    nextResolutionAt: pendingSet == null ? null : now,
  );
  return merged.answeredByAll
      ? merged.copyWith(deliveredAt: merged.deliveredAt ?? now)
      : merged.copyWith(clearDelivered: true);
}

/// [current] once `reupload` pushes its blob again at [now]: to every
/// server it lists when [server] is null, or else to [server], which joins
/// its servers if new. The refusals of those servers are cleared, and the
/// backoff reset. [push] numbers that push, see
/// [QueuedUploadInternals.pushes].
QueuedUpload pushedAgain(
  QueuedUpload current,
  BlossomServerUrl? server,
  int now, {
  required int push,
}) {
  if (server == null) {
    return current.copyWith(
      forcedServers: current.servers.isEmpty ? null : List.of(current.servers),
      rejectedServers: const {},
      pushes: {for (final server in current.servers) server: push},
      deniedUntil: const {},
      denials: const {},
      onlineFailures: 0,
      clearFailingSince: true,
      nextAttemptAt: now,
      clearDelivered: current.rejectedServers.isNotEmpty,
    );
  }
  final isNew = !current.servers.contains(server);
  final wasRejected = current.rejectedServers.containsKey(server);
  return current.copyWith(
    servers: isNew ? [...current.servers, server] : null,
    forcedServers: {...?current.forcedServers, server}.toList(),
    rejectedServers: Map.of(current.rejectedServers)..remove(server),
    pushes: {...current.pushes, server: push},
    deniedUntil: const {},
    denials: const {},
    onlineFailures: 0,
    clearFailingSince: true,
    nextAttemptAt: now,
    clearDelivered: isNew || wasRejected,
  );
}
