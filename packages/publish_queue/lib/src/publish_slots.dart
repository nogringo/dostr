import 'dart:async';
import 'dart:collection';

import 'package:dostr_core/dostr_core.dart' show RelayUrl;

/// At most [limit] publishes at once to each relay, handed out in the order
/// they were asked for. Each relay has its own, so that a slow one holds back
/// none of the others.
class PublishSlots {
  final int limit;
  final Map<RelayUrl, _RelaySlots> _relays = {};

  PublishSlots(this.limit);

  /// Takes a slot of [relay] and returns the function that gives it back, or
  /// null when none is free. Giving it back again does nothing.
  void Function()? tryAcquire(RelayUrl relay) {
    final slots = _relays[relay] ??= _RelaySlots();
    if (slots.held == limit) return null;
    slots.held++;
    return _releaseOf(relay);
  }

  /// Completes with the function that gives the slot back, as [tryAcquire]
  /// returns it, once one of [relay] is free.
  Future<void Function()> acquire(RelayUrl relay) {
    if (tryAcquire(relay) case final release?) return Future.value(release);
    final waiter = Completer<void Function()>();
    _relays[relay]!.waiting.add(waiter);
    return waiter.future;
  }

  void Function() _releaseOf(RelayUrl relay) {
    var held = true;
    return () {
      if (!held) return;
      held = false;
      final slots = _relays[relay]!;
      if (slots.waiting.isNotEmpty) {
        slots.waiting.removeFirst().complete(_releaseOf(relay));
      } else if (--slots.held == 0) {
        _relays.remove(relay);
      }
    };
  }
}

class _RelaySlots {
  int held = 0;
  final Queue<Completer<void Function()>> waiting = Queue();
}
