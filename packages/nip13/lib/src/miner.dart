import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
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

int _leadingZeroBitsOfBytes(List<int> bytes) {
  var bits = 0;
  for (final byte in bytes) {
    if (byte != 0) return bits + 8 - byte.bitLength;
    bits += 8;
  }
  return bits;
}

/// The most decimal digits of an int, on the VM.
const _maxDigits = 20;

/// Tries nonces on [event] until its id has [targetDifficulty] leading zero
/// bits.
///
/// It serializes the event once and only rewrites the nonce digits between
/// two tries.
final class Miner {
  final Nip01Event event;
  final int targetDifficulty;
  final int? maxIterations;

  final List<List<String>> _tags;
  final Uint8List _prefix;
  final Uint8List _suffix;
  final Uint8List _payload;
  final int _step;
  int _nonce;
  int _digits = 0;

  /// Counts the nonce up from 0.
  factory Miner(Nip01Event event, int targetDifficulty, int? maxIterations) {
    final tags = [
      for (final tag in event.tags)
        if (tag.isEmpty || tag[0] != 'nonce') tag,
    ];
    // The NIP-01 serialization, as Nip01Event hashes it, with an empty nonce.
    final serialized = json.encode([
      0,
      event.pubkey,
      event.createdAt,
      event.kind,
      [
        ...tags,
        ['nonce', '', '$targetDifficulty'],
      ],
      event.content,
    ]);
    final suffix = '","$targetDifficulty"]],${json.encode(event.content)}]';
    return Miner._(
      event,
      targetDifficulty,
      maxIterations,
      tags,
      utf8.encode(serialized.substring(0, serialized.length - suffix.length)),
      utf8.encode(suffix),
      0,
      1,
    );
  }

  Miner._(
    this.event,
    this.targetDifficulty,
    this.maxIterations,
    this._tags,
    this._prefix,
    this._suffix,
    this._nonce,
    this._step,
  ) : _payload = Uint8List(_prefix.length + _maxDigits + _suffix.length)
        ..setAll(0, _prefix);

  /// [count] miners that share out the nonces of this one, each taking every
  /// [count]-th nonce. Together they stop after [maxIterations] tries.
  List<Miner> split(int count) => [
    for (var k = 0; k < count; k++)
      Miner._(
        event,
        targetDifficulty,
        maxIterations,
        _tags,
        _prefix,
        _suffix,
        _nonce + k * _step,
        _step * count,
      ),
  ];

  /// The event with a new nonce when its id meets the target, or else null.
  /// Throws a [MiningLimitReachedException] once its next nonce is
  /// [maxIterations] or more.
  Nip01Event? tryNext() {
    final nonce = _nonce;
    final limit = maxIterations;
    if (limit != null && nonce >= limit) {
      throw MiningLimitReachedException(targetDifficulty, limit);
    }
    _nonce += _step;

    final digest = sha256.convert(
      Uint8List.sublistView(_payload, 0, _writeNonce(nonce)),
    );
    if (_leadingZeroBitsOfBytes(digest.bytes) < targetDifficulty) return null;
    return Nip01Event(
      pubkey: event.pubkey,
      kind: event.kind,
      tags: [
        ..._tags,
        ['nonce', '$nonce', '$targetDifficulty'],
      ],
      content: event.content,
      createdAt: event.createdAt,
    );
  }

  /// Writes [nonce] into the payload and returns the payload's length.
  int _writeNonce(int nonce) {
    var digits = 1;
    for (var rest = nonce ~/ 10; rest > 0; rest ~/= 10) {
      digits++;
    }
    final start = _prefix.length;
    if (digits != _digits) {
      _payload.setAll(start + digits, _suffix);
      _digits = digits;
    }
    for (var i = start + digits - 1, rest = nonce; i >= start; i--) {
      _payload[i] = 0x30 + rest % 10;
      rest ~/= 10;
    }
    return start + digits + _suffix.length;
  }

  /// Tries nonces until one meets the target.
  Nip01Event run() {
    while (true) {
      final mined = tryNext();
      if (mined != null) return mined;
    }
  }
}
