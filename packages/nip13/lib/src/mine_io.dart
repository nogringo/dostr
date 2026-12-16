import 'dart:async';
import 'dart:isolate';

import 'package:dostr_nip01/dostr_nip01.dart';

import 'miner.dart';
import 'mining_exception.dart';

/// Runs [miner] in a new isolate, killed once [cancel] completes.
Future<Nip01Event> mine(Miner miner, Future<void>? cancel) async {
  final result = Completer<Nip01Event>();
  final port = RawReceivePort();
  port.handler = (Object? message) {
    port.close();
    switch (message) {
      case [final Nip01Event event]:
        result.complete(event);
      case [final Object error, final StackTrace stack]:
        result.completeError(error, stack);
      case [final Object? error, final Object? stack]:
        final remote = RemoteError('$error', '$stack');
        result.completeError(remote, remote.stackTrace);
      default:
        result.completeError(
          RemoteError('The mining isolate ended without a result', ''),
        );
    }
  };

  final Isolate isolate;
  try {
    // Isolate.run cannot be killed, hence the spawn: same protocol, see its source.
    isolate = await Isolate.spawn(
      _run,
      (miner, port.sendPort),
      onError: port.sendPort,
      onExit: port.sendPort,
      errorsAreFatal: true,
      debugName: 'nip13 mining',
    );
  } catch (_) {
    port.close();
    rethrow;
  }

  cancel?.whenComplete(() {
    if (result.isCompleted) return;
    port.close();
    isolate.kill(priority: Isolate.immediate);
    result.completeError(const MiningCancelledException());
  }).ignore();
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
