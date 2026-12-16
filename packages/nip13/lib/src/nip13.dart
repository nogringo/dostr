import 'package:dostr_nip01/dostr_nip01.dart';

import 'mine_web.dart' if (dart.library.isolate) 'mine_io.dart';
import 'miner.dart';
import 'mining_exception.dart';

/// NIP-13 proof of work: mines an event to a target difficulty, measures the
/// difficulty of an id, and checks an event against a minimum.
abstract final class Nip13 {
  static final _decimal = RegExp(r'^[0-9]+$');

  /// The number of leading zero bits of [eventId], up to its first character
  /// that is not a hex digit.
  static int getDifficulty(String eventId) => leadingZeroBits(eventId);

  /// Whether [eventId] has [targetDifficulty] leading zero bits or more.
  static bool checkDifficulty(String eventId, int targetDifficulty) =>
      getDifficulty(eventId) >= targetDifficulty;

  /// Returns an unsigned copy of [event] with a `nonce` tag, replacing any
  /// existing one, whose id meets [targetDifficulty].
  ///
  /// Mining runs in [isolates] isolates that share out the nonces, and on the
  /// web on the main thread, in slices that leave the page responsive. It
  /// goes on until a nonce meets the target, unless [cancel] completes first,
  /// which throws a [MiningCancelledException], or [maxIterations] nonces
  /// fail, which throws a [MiningLimitReachedException].
  ///
  /// A [targetDifficulty] outside 0 to 256, the bits of an id, throws a
  /// [RangeError], and so do a [maxIterations] or [isolates] below 1.
  static Future<Nip01Event> mineEvent(
    Nip01Event event,
    int targetDifficulty, {
    int? maxIterations,
    int isolates = 1,
    Future<void>? cancel,
  }) async {
    RangeError.checkValueInInterval(
      targetDifficulty,
      0,
      256,
      'targetDifficulty',
    );
    if (maxIterations != null && maxIterations < 1) {
      throw RangeError.range(maxIterations, 1, null, 'maxIterations');
    }
    if (isolates < 1) throw RangeError.range(isolates, 1, null, 'isolates');
    return mine(
      Miner(event, targetDifficulty, maxIterations),
      isolates,
      cancel,
    );
  }

  /// The target the first `nonce` tag of [event] commits to, or null when
  /// it commits to none, even if a later `nonce` tag does. A target that is
  /// not a decimal number, such as `0x20` or ` 20`, counts as none.
  static int? getTargetDifficultyFromEvent(Nip01Event event) {
    for (final tag in event.tags) {
      if (tag.firstOrNull != 'nonce') continue;
      final target = tag.elementAtOrNull(2);
      if (target == null || !_decimal.hasMatch(target)) return null;
      return int.tryParse(target);
    }
    return null;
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
