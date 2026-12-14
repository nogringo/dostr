import 'package:dostr_blossom_url/dostr_blossom_url.dart';

import 'backoff.dart';

/// A server found unreachable while online: how many rounds in a row, the
/// last error, and when it can be tried again.
typedef UnreachableServer = ({int failures, String error, int retryAt});

/// The servers found unreachable while online, shared by every queued blob,
/// so that a dead server is tried once a round rather than once per blob.
class UnreachableServers {
  /// The longest wait [failed] is given.
  final Duration longestWait;

  final Map<BlossomServerUrl, UnreachableServer> _servers = {};

  UnreachableServers(this.longestWait);

  /// [server] if it waits for its next try at [now].
  UnreachableServer? waiting(BlossomServerUrl server, int now) =>
      switch (_servers[server]) {
        final unreachable?
            when !waitOver(unreachable.retryAt, now, longestWait) =>
          unreachable,
        _ => null,
      };

  /// Records that [server] could not be reached at [now]. Failures reported
  /// before its next try belong to the same round and count once. [delay]
  /// gives the wait after a number of failures.
  void failed(
    BlossomServerUrl server,
    String error,
    int now,
    Duration Function(int failures) delay,
  ) {
    if (waiting(server, now) != null) return;
    final failures = (_servers[server]?.failures ?? 0) + 1;
    _servers[server] = (
      failures: failures,
      error: error,
      retryAt: now + delay(failures).inMilliseconds,
    );
  }

  /// Forgets what was found about [server]: it is tried at the next attempt,
  /// from the first round.
  void forget(BlossomServerUrl server) => _servers.remove(server);

  void clear() => _servers.clear();
}
