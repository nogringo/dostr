import 'package:dostr_nip01/dostr_nip01.dart';

import 'miner.dart';
import 'mining_exception.dart';

/// How long [mine] holds the main thread before it lets the page render and
/// handle input: half a frame at 60 Hz, which leaves the rest to the page.
const _slice = Duration(milliseconds: 8);

/// The web has no isolates: [miner] runs on the main thread, in slices with
/// the event loop free between them, whatever [isolates] asks for.
Future<Nip01Event> mine(Miner miner, int isolates, Future<void>? cancel) async {
  var cancelled = false;
  cancel?.whenComplete(() => cancelled = true).ignore();

  final watch = Stopwatch()..start();
  while (true) {
    // A timer rather than a microtask, so that the browser renders in between.
    await Future<void>.delayed(Duration.zero);
    if (cancelled) throw const MiningCancelledException();

    watch.reset();
    while (watch.elapsed < _slice) {
      final mined = miner.tryNext();
      if (mined != null) return mined;
    }
  }
}
