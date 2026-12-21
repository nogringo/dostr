import 'package:dostr_core/dostr_core.dart' show RelayUrl;

import 'backoff.dart';

/// A relay found unreachable while online: how many rounds in a row, the
/// last error, and when it can be tried again.
typedef UnreachableRelay = ({int failures, String error, int retryAt});

/// The relays found unreachable while online, shared by every queued event,
/// so that a dead relay is tried once a round rather than once per event.
class UnreachableRelays {
  /// The longest wait [failed] is given.
  final Duration longestWait;

  final Map<RelayUrl, UnreachableRelay> _relays = {};

  UnreachableRelays(this.longestWait);

  /// [relay] if it waits for its next try at [now].
  UnreachableRelay? waiting(RelayUrl relay, int now) =>
      switch (_relays[relay]) {
        final unreachable?
            when !waitOver(unreachable.retryAt, now, longestWait) =>
          unreachable,
        _ => null,
      };

  /// Whether [relay] has not answered since it was found unreachable.
  bool contains(RelayUrl relay) => _relays.containsKey(relay);

  /// Records that [relay] could not be reached at [now] and returns its
  /// failures. Failures reported before its next try belong to the same
  /// round and count once. [delay] gives the wait after a number of failures.
  int failed(
    RelayUrl relay,
    String error,
    int now,
    Duration Function(int failures) delay,
  ) {
    if (waiting(relay, now) case final previous?) return previous.failures;
    final failures = (_relays[relay]?.failures ?? 0) + 1;
    _relays[relay] = (
      failures: failures,
      error: error,
      retryAt: now + delay(failures).inMilliseconds,
    );
    return failures;
  }

  /// Forgets what was found about [relay]: it is tried at the next attempt,
  /// from the first round.
  void forget(RelayUrl relay) => _relays.remove(relay);

  void clear() => _relays.clear();
}
