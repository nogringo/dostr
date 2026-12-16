import 'dart:math';

import 'package:dostr_nip01/dostr_nip01.dart';

import 'mining_exception.dart';

/// The number of leading zero bits of [hex], up to its first character that
/// is not a hex digit.
int leadingZeroBits(String hex) {
  var bits = 0;
  for (var i = 0; i < hex.length; i++) {
    final nibble = int.tryParse(hex[i], radix: 16);
    if (nibble == null) return bits;
    if (nibble != 0) return bits + 4 - nibble.bitLength;
    bits += 4;
  }
  return bits;
}

/// Tries random nonces on [event] until its id has [targetDifficulty] leading
/// zero bits.
final class Miner {
  final Nip01Event event;
  final int targetDifficulty;
  final int? maxIterations;

  final List<List<String>> _tags;
  late final Random _random = Random();
  int _tries = 0;

  Miner(this.event, this.targetDifficulty, this.maxIterations)
    : _tags = [
        for (final tag in event.tags)
          if (tag.isEmpty || tag[0] != 'nonce') tag,
      ];

  /// The event with a new nonce when its id meets the target, or else null.
  /// Throws a [MiningLimitReachedException] once [maxIterations] nonces
  /// failed.
  Nip01Event? tryNext() {
    final limit = maxIterations;
    if (limit != null && _tries >= limit) {
      throw MiningLimitReachedException(targetDifficulty, limit);
    }
    _tries++;

    final mined = Nip01Event(
      pubkey: event.pubkey,
      kind: event.kind,
      tags: [
        ..._tags,
        ['nonce', '${_random.nextInt(0x100000000)}', '$targetDifficulty'],
      ],
      content: event.content,
      createdAt: event.createdAt,
    );
    return leadingZeroBits(mined.id) >= targetDifficulty ? mined : null;
  }

  /// Tries nonces until one meets the target.
  Nip01Event run() {
    while (true) {
      final mined = tryNext();
      if (mined != null) return mined;
    }
  }
}
