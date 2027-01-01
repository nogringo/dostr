import 'package:dostr_blossom_url/dostr_blossom_url.dart';

import 'backoff.dart';

/// A server found unavailable while online: how many rounds in a row, the
/// last error, when it can be tried again, and whether it only asks for fewer
/// requests.
typedef UnreachableServer = ({
  int failures,
  String error,
  int retryAt,
  bool busy,
});

/// The servers found unavailable while online, unreachable or asking for
/// fewer requests, shared by every queued blob, so that such a server is
/// tried once a round rather than once per blob.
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
      error: error,
      retryAt: now + (pause < longestWait ? pause : longestWait).inMilliseconds,
      busy: busy,
    );
  }

  /// Forgets what was found about [server]: it is tried at the next attempt,
  /// from the first round.
  void forget(BlossomServerUrl server) => _servers.remove(server);

  void clear() => _servers.clear();
}
