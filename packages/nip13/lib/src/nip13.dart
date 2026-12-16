import 'package:dostr_nip01/dostr_nip01.dart';

import 'mine_web.dart' if (dart.library.isolate) 'mine_io.dart';
import 'miner.dart';
import 'mining_exception.dart';

class Nip13 {
  /// The number of leading zero bits of [eventId], up to its first character
  /// that is not a hex digit.
  static int getDifficulty(String eventId) => leadingZeroBits(eventId);

  static bool checkDifficulty(String eventId, int targetDifficulty) =>
      getDifficulty(eventId) >= targetDifficulty;

  /// Returns an unsigned copy of [event] with a `nonce` tag, replacing any
  /// existing one, whose id meets [targetDifficulty].
  ///
  /// Mining runs in its own isolate, and on the web on the main thread, in
  /// slices that leave the page responsive. It goes on until a nonce meets the
  /// target, unless [cancel] completes first, which throws a
  /// [MiningCancelledException], or [maxIterations] nonces fail, which throws
  /// a [MiningLimitReachedException]. A [targetDifficulty] outside 0 to 256,
  /// the bits of an id, throws a [RangeError].
  static Future<Nip01Event> mineEvent(
    Nip01Event event,
    int targetDifficulty, {
    int? maxIterations,
    Future<void>? cancel,
  }) async {
    RangeError.checkValueInInterval(
      targetDifficulty,
      0,
      256,
      'targetDifficulty',
    );
    return mine(Miner(event, targetDifficulty, maxIterations), cancel);
  }

  /// The target the first `nonce` tag of [event] commits to, or null when
  /// none does.
  static int? getTargetDifficultyFromEvent(Nip01Event event) {
    for (final tag in event.tags) {
      if (tag.length >= 3 && tag[0] == 'nonce') {
        return int.tryParse(tag[2]);
      }
    }
    return null;
  }

  /// True when [event] meets the target of its `nonce` tag, or has none. To
  /// require work from others, use [meetsMinimum].
  static bool validateEvent(Nip01Event event) {
    final targetDifficulty = getTargetDifficultyFromEvent(event);
    if (targetDifficulty == null) {
      return true;
    }

    return checkDifficulty(event.id, targetDifficulty);
  }

  /// Whether [event] has the work a client asking for [minimum] bits
  /// requires: an id of [minimum] bits or more, and no commitment to a lower
  /// target.
  ///
  /// NIP-13 lets a client reject an event that commits to a lower target than
  /// its minimum even when the id has the bits: a spammer aiming lower got
  /// lucky. An event with no committed target passes on its id, unless
  /// [requireCommitment] is true.
  static bool meetsMinimum(
    Nip01Event event,
    int minimum, {
    bool requireCommitment = false,
  }) {
    final target = getTargetDifficultyFromEvent(event);
    if (target == null ? requireCommitment : target < minimum) return false;
    return checkDifficulty(event.id, minimum);
  }
}
