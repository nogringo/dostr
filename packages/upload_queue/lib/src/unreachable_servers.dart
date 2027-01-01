import 'package:dostr_blossom_url/dostr_blossom_url.dart';

import 'backoff.dart';

/// Why an attempt leaves a server out: its last error, when it can be tried
/// again, and whether it is unreachable rather than answering, to ask for
/// fewer requests or to deny the blob.
typedef ServerWait = ({String error, int retryAt, bool unreachable});

/// The servers found unavailable while online, unreachable or asking for
/// fewer requests, shared by every queued blob, so that such a server is
/// tried once a round rather than once per blob.
class UnreachableServers {
  /// The longest wait [failed] is given.
  final Duration longestWait;

  /// How many rounds in a row each was unavailable, and its wait.
  final Map<BlossomServerUrl, ({int failures, ServerWait wait})> _servers = {};

  UnreachableServers(this.longestWait);

  /// The wait of [server] if it is not over at [now].
  ServerWait? waiting(BlossomServerUrl server, int now) =>
      switch (_servers[server]?.wait) {
        final wait? when !waitOver(wait.retryAt, now, longestWait) => wait,
        _ => null,
      };

  /// Records that [server] was unavailable at [now]. Failures reported
  /// before its next try belong to the same round and count once. [delay]
  /// gives the wait after a number of failures, unless the server asked for
  /// [wait], which stops at [longestWait]. A [busy] server answered, asking
  /// for fewer requests.
  void failed(
    BlossomServerUrl server,
    String error,
    int now,
    Duration Function(int failures) delay, {
    required bool busy,
    Duration? wait,
  }) {
    if (waiting(server, now) != null) return;
    final failures = (_servers[server]?.failures ?? 0) + 1;
    final pause = wait ?? delay(failures);
    _servers[server] = (
      failures: failures,
      wait: (
        error: error,
        retryAt:
            now + (pause < longestWait ? pause : longestWait).inMilliseconds,
        unreachable: !busy,
      ),
    );
  }

  /// Forgets what was found about [server]: it is tried at the next attempt,
  /// from the first round.
  void forget(BlossomServerUrl server) => _servers.remove(server);

  void clear() => _servers.clear();
}
