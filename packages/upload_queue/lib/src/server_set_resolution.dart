import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_url_set/dostr_url_set.dart';

import 'queued_upload.dart';

/// The urls a server set resolved to, or why a list it depends on is
/// unavailable.
typedef Resolution = ({List<String> urls, String? unavailable});

/// Resolves [set] with [serverListFn], which may take as long as a signer
/// needs.
Future<Resolution> resolveServerSet(UrlSet set, UrlListFn? serverListFn) async {
  if (serverListFn == null) {
    return (urls: const <String>[], unavailable: 'no serverListFn configured');
  }
  try {
    return switch (await resolveUrlSet(set, serverListFn)) {
      UrlsResolved(:final urls) => (urls: urls, unavailable: null),
      UrlsUnavailable(:final reason) => (
        urls: const <String>[],
        unavailable: reason,
      ),
    };
  } catch (e) {
    return (urls: const <String>[], unavailable: e.toString());
  }
}

/// [current] once [set], its server set still to resolve, resolved to
/// [resolution] at [now]: its servers frozen, or a retry after [backoff] when
/// a list was unavailable or no server came out of it. New servers are due at
/// once, with the backoff of the record reset. Null when `enqueue` changed the
/// set meanwhile.
QueuedUpload? recordResolution(
  QueuedUpload current,
  UrlSet set,
  Resolution resolution, {
  required int now,
  required Duration Function(int attempts) backoff,
}) {
  if (current.pendingServerSet != set) return null;
  final merged = serverUrls([...current.servers, ...resolution.urls]);
  if (resolution.unavailable != null || merged.isEmpty) {
    final attempts = current.resolutionAttempts + 1;
    return current.copyWith(
      resolutionAttempts: attempts,
      resolutionError:
          resolution.unavailable ?? 'server set resolved to no server',
      nextResolutionAt: now + backoff(attempts).inMilliseconds,
    );
  }
  final grown = merged.any((server) => !current.servers.contains(server));
  final resolved = current.copyWith(
    servers: merged,
    clearPendingServerSet: true,
    resolutionAttempts: 0,
    clearResolutionError: true,
    onlineFailures: grown ? 0 : null,
    clearFailingSince: grown,
    nextAttemptAt: grown ? now : null,
  );
  return resolved.answeredByAll
      ? resolved.copyWith(deliveredAt: resolved.deliveredAt ?? now)
      : resolved.copyWith(clearDelivered: true);
}

/// [pending] with the servers of [added] too, without naming a set twice.
UrlSet joinServerSets(UrlSet pending, UrlSet added) => switch (pending) {
  _ when pending == added => pending,
  UnionUrls(:final sets) when sets.contains(added) => pending,
  UnionUrls(:final sets) => UrlSet.union([...sets, added]),
  _ => UrlSet.union([pending, added]),
};

/// [urls] normalized and deduplicated, without those
/// `BlossomServerUrl.tryParse` refuses.
List<BlossomServerUrl> serverUrls(Iterable<String> urls) => {
  for (final url in urls) ?BlossomServerUrl.tryParse(url),
}.toList(growable: false);
