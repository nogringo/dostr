import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_url_set/dostr_url_set.dart';

import 'attempt.dart';
import 'queued_publish.dart';

/// The urls a relay set resolved to, or why a list it depends on is
/// unavailable.
typedef Resolution = ({List<String> urls, String? unavailable});

/// Resolves [set] with [relayListFn], which may take as long as a signer
/// needs.
Future<Resolution> resolveRelaySet(UrlSet set, UrlListFn? relayListFn) async {
  if (relayListFn == null) {
    return (urls: const <String>[], unavailable: 'no relayListFn configured');
  }
  try {
    return switch (await resolveUrlSet(set, relayListFn)) {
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

/// [current] once [set], its relay set still to resolve, resolved to
/// [resolution] at [now]: its relays frozen, or a retry after [backoff] when
/// a list was unavailable. New relays are due at once, with the backoff of the
/// record reset. Null when `publish` changed the set meanwhile.
QueuedPublish? recordResolution(
  QueuedPublish current,
  UrlSet set,
  Resolution resolution, {
  required int now,
  required Duration Function(int attempts) backoff,
}) {
  if (current.pendingRelaySet != set) return null;
  if (resolution.unavailable case final reason?) {
    final attempts = current.resolutionAttempts + 1;
    return current.copyWith(
      resolutionAttempts: attempts,
      resolutionError: reason,
      nextResolutionAt: now + backoff(attempts).inMilliseconds,
    );
  }
  final merged = relayUrls([...current.relays, ...resolution.urls]);
  final grown = merged.any((relay) => !current.relays.contains(relay));
  final status = settledStatus(
    merged,
    current.ackedRelays,
    current.terminalErrors.keys,
  );
  final delivered = status == QueuedPublishStatus.delivered;
  final failed = status == QueuedPublishStatus.failed;
  return current.copyWith(
    relays: merged,
    clearPendingRelaySet: true,
    resolutionAttempts: 0,
    resolutionError: merged.isEmpty ? 'relay set resolved to no relay' : null,
    clearResolutionError: merged.isNotEmpty,
    onlineFailures: grown ? 0 : null,
    nextAttemptAt: grown ? now : null,
    deliveredAt: delivered ? (current.deliveredAt ?? now) : null,
    clearDelivered: !delivered,
    failedAt: failed ? (current.failedAt ?? now) : null,
    clearFailed: !failed,
  );
}

/// [pending] with the relays of [added] too, without naming a set twice.
UrlSet joinRelaySets(UrlSet pending, UrlSet added) => switch (pending) {
  _ when pending == added => pending,
  UnionUrls(:final sets) when sets.contains(added) => pending,
  UnionUrls(:final sets) => UrlSet.union([...sets, added]),
  _ => UrlSet.union([pending, added]),
};

/// [urls] normalized and deduplicated, without those that are not ws or wss
/// urls.
List<RelayUrl> relayUrls(Iterable<String> urls) =>
    {for (final url in urls) ?RelayUrl.tryParse(url)}.toList(growable: false);
