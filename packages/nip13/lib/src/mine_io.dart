import 'dart:async';
import 'dart:isolate';

import 'package:dostr_nip01/dostr_nip01.dart';

import 'miner.dart';
import 'mining_exception.dart';

/// Runs [miner] split across [isolates] new isolates, all killed once one of
/// them finds a nonce or [cancel] completes.
Future<Nip01Event> mine(Miner miner, int isolates, Future<void>? cancel) {
  final result = Completer<Nip01Event>();
  final parts = miner.split(isolates);
  final ports = [for (final _ in parts) RawReceivePort()];
  final running = <Isolate>[];
  var limitsReached = 0;

  void finish(void Function() complete) {
    if (result.isCompleted) return;
    for (final port in ports) {
      port.close();
    }
    for (final isolate in running) {
      isolate.kill(priority: Isolate.immediate);
    }
    complete();
  }

  for (final port in ports) {
    port.handler = (Object? message) {
      port.close();
      switch (message) {
        case [final Nip01Event event]:
          finish(() => result.complete(event));
        case [final MiningLimitReachedException error, final StackTrace stack]:
          if (++limitsReached == parts.length) {
            finish(() => result.completeError(error, stack));
          }
        case [final Object error, final StackTrace stack]:
          finish(() => result.completeError(error, stack));
        case [final Object? error, final Object? stack]:
          final remote = RemoteError('$error', '$stack');
          finish(() => result.completeError(remote, remote.stackTrace));
        default:
          finish(
            () => result.completeError(
              RemoteError('A mining isolate ended without a result', ''),
            ),
          );
      }
    };
  }

  cancel
      ?.whenComplete(
        () => finish(
          () => result.completeError(const MiningCancelledException()),
        ),
      )
      .ignore();

  Future<void> spawnAll() async {
    try {
      for (final (i, part) in parts.indexed) {
        // Isolate.run cannot be killed, hence the spawn: same protocol, see its source.
        final isolate = await Isolate.spawn(
          _run,
          (part, ports[i].sendPort),
          onError: ports[i].sendPort,
          onExit: ports[i].sendPort,
          errorsAreFatal: true,
          debugName: 'nip13 mining',
        );
        if (result.isCompleted) {
          isolate.kill(priority: Isolate.immediate);
          break;
        }
        running.add(isolate);
      }
    } catch (error, stack) {
      finish(() => result.completeError(error, stack));
    }
  }

  // Not awaited, so that the caller listens before a cancel can fail result.
  unawaited(spawnAll());
  return result.future;
}

void _run((Miner, SendPort) job) {
  final (miner, port) = job;
  List<Object> message;
  try {
    message = [miner.run()];
  } catch (error, stack) {
    message = [error, stack];
  }
  Isolate.exit(port, message);
}
