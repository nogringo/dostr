import 'dart:async';
import 'dart:collection';

import 'package:dostr_blossom_url/dostr_blossom_url.dart';

/// At most [limit] uploads at once to each server, handed out in the order
/// they were asked for. Each server has its own, so that a slow one holds back
/// none of the others.
class UploadSlots {
  final int limit;
  final Map<BlossomServerUrl, _ServerSlots> _servers = {};

  UploadSlots(this.limit);

  /// Whether a slot of [server] is free.
  bool isFree(BlossomServerUrl server) => (_servers[server]?.held ?? 0) < limit;

  /// Completes with the function that gives the slot back, once one of
  /// [server] is free. One [resumed] goes before those that had none yet.
  Future<void Function()> acquire(
    BlossomServerUrl server, {
    bool resumed = false,
  }) {
    final slots = _servers[server] ??= _ServerSlots();
    if (slots.held < limit) {
      slots.held++;
      return Future.value(() => _release(server));
    }
    final waiter = Completer<void Function()>();
    (resumed ? slots.resuming : slots.waiting).add(waiter);
    return waiter.future;
  }

  void _release(BlossomServerUrl server) {
    final slots = _servers[server]!;
    final next = slots.resuming.isNotEmpty ? slots.resuming : slots.waiting;
    if (next.isNotEmpty) {
      next.removeFirst().complete(() => _release(server));
    } else if (--slots.held == 0) {
      _servers.remove(server);
    }
  }
}

class _ServerSlots {
  int held = 0;
  final Queue<Completer<void Function()>> waiting = Queue();
  final Queue<Completer<void Function()>> resuming = Queue();
}
