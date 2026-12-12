import 'dart:async';
import 'dart:collection';

/// Lets at most [max] sockets open at once, and the others wait their turn in
/// order. Null lets them all open. Internal to dostr_core.
class SocketOpenings {
  SocketOpenings(this.max);

  final int? max;
  int _opening = 0;
  final _waiting = Queue<Completer<void>>();

  /// Null when a socket may open now, or completes once it may. Each turn
  /// taken goes back with [free].
  Future<void>? take() {
    final max = this.max;
    if (max == null || _opening < max) {
      _opening++;
      return null;
    }
    final turn = Completer<void>();
    _waiting.add(turn);
    return turn.future;
  }

  /// Ends a turn that [take] gave, which goes to the next socket waiting.
  void free() {
    if (_waiting.isNotEmpty) {
      _waiting.removeFirst().complete();
    } else {
      _opening--;
    }
  }
}
