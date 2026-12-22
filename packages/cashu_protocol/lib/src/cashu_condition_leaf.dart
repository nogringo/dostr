import 'dart:typed_data';

import 'cashu_tools.dart';
import 'scalars.dart';

/// What a [CashuConditionLeaf] asks for (NUT-10).
enum CashuLeafType {
  /// signatures
  threshold(1),

  /// signatures, from a time on
  after(2),

  /// signatures and the preimage of a hash
  hashlock(3),

  /// Nothing can satisfy it: it ties the secret to 32 bytes of context.
  commit(4);

  final int value;

  const CashuLeafType(this.value);

  /// How a mint lists this type in `CashuMintNut.leaves` of NUT-10. Only lock
  /// with types it lists: it refuses to spend the others.
  String get id => '00${value.toRadixString(16).padLeft(2, '0')}';
}

const _requiredFields = {
  CashuLeafType.threshold: [_nField, _keysField],
  CashuLeafType.after: [_nField, _keysField, _timeField],
  CashuLeafType.hashlock: [_nField, _keysField, _hashField],
  CashuLeafType.commit: [_hashField],
};
const _nField = 2;
const _keysField = 4;
const _timeField = 6;
const _hashField = 8;

const _maxBodyLength = 512;
const _maxTime = 9007199254740991; // 2^53 - 1

/// One of the conditions that can spend a proof of a v3 keyset (NUT-10).
///
/// The constructors throw an [ArgumentError] on values that make no valid leaf.
class CashuConditionLeaf {
  final CashuLeafType type;

  /// how many of [keys] have to sign, 0 for a commit leaf
  final int requiredSignatures;

  /// compressed public keys as hex, empty for a commit leaf
  final List<String> keys;

  /// when an after leaf opens, in unix seconds
  final int? time;

  /// the SHA-256 digest of a hashlock leaf, or what a commit leaf holds, as hex
  final String? hash;

  /// This leaf as spend info and witnesses carry it, as hex.
  late final String serialized = _serialize();

  CashuConditionLeaf._(
    this.type, {
    this.requiredSignatures = 0,
    List<String> keys = const [],
    this.time,
    String? hash,
  }) : keys = List.unmodifiable(keys.map((key) => key.toLowerCase())),
       hash = hash?.toLowerCase() {
    try {
      _validate();
    } on FormatException catch (error) {
      throw ArgumentError(error.message);
    }
  }

  factory CashuConditionLeaf.threshold({
    required List<String> keys,
    int requiredSignatures = 1,
  }) => CashuConditionLeaf._(
    CashuLeafType.threshold,
    keys: keys,
    requiredSignatures: requiredSignatures,
  );

  /// [time] is in unix seconds.
  factory CashuConditionLeaf.after({
    required int time,
    required List<String> keys,
    int requiredSignatures = 1,
  }) => CashuConditionLeaf._(
    CashuLeafType.after,
    time: time,
    keys: keys,
    requiredSignatures: requiredSignatures,
  );

  /// [hash] is the SHA-256 digest of a 32-byte preimage.
  factory CashuConditionLeaf.hashlock({
    required String hash,
    required List<String> keys,
    int requiredSignatures = 1,
  }) => CashuConditionLeaf._(
    CashuLeafType.hashlock,
    hash: hash,
    keys: keys,
    requiredSignatures: requiredSignatures,
  );

  factory CashuConditionLeaf.commit({required String hash}) =>
      CashuConditionLeaf._(CashuLeafType.commit, hash: hash);

  /// Throws a [FormatException] on anything but a valid leaf of a known type.
  factory CashuConditionLeaf.parse(String serialized) {
    final bytes = CashuTools.hexToBytes(serialized);
    FormatException invalid(String reason) =>
        FormatException('Invalid condition leaf: $reason', serialized);

    if (bytes.length < 2 || bytes[0] != 0) throw invalid('unknown version');
    final type = CashuLeafType.values
        .where((type) => type.value == bytes[1])
        .firstOrNull;
    if (type == null) throw invalid('unknown type');

    final fields = <int, Uint8List>{};
    var previous = -1;
    for (var offset = 2; offset < bytes.length;) {
      if (offset + 3 > bytes.length) throw invalid('truncated');
      final field = bytes[offset];
      final start = offset + 3;
      final end = start + (bytes[offset + 1] << 8 | bytes[offset + 2]);
      if (end > bytes.length) throw invalid('truncated');
      if (field <= previous) throw invalid('fields out of order');
      fields[previous = field] = bytes.sublist(start, end);
      offset = end;
    }
    final required = _requiredFields[type]!;
    if (fields.length != required.length ||
        !required.every(fields.containsKey)) {
      throw invalid('wrong fields');
    }

    final n = fields[_nField];
    if (n != null && n.length != 1) throw invalid('wrong threshold');
    final keys = fields[_keysField] ?? Uint8List(0);
    if (keys.length % 33 != 0) throw invalid('wrong keys');
    final time = fields[_timeField];
    if (time != null && (time.length > 7 || time.firstOrNull == 0)) {
      throw invalid('wrong time');
    }

    try {
      return CashuConditionLeaf._(
        type,
        requiredSignatures: n?.single ?? 0,
        keys: [
          for (var i = 0; i < keys.length; i += 33)
            CashuTools.bytesToHex(keys.sublist(i, i + 33)),
        ],
        // Multiplication, not shifts: shifts are 32-bit on the web.
        time: time?.fold<int>(0, (value, byte) => value * 256 + byte),
        hash: switch (fields[_hashField]) {
          final hash? => CashuTools.bytesToHex(hash),
          null => null,
        },
      );
    } on ArgumentError catch (error) {
      throw invalid('${error.message}');
    }
  }

  /// This leaf with each of [keys] replaced by what [replace] gives for it.
  CashuConditionLeaf mapKeys(String Function(String key) replace) =>
      CashuConditionLeaf._(
        type,
        requiredSignatures: requiredSignatures,
        keys: keys.map(replace).toList(),
        time: time,
        hash: hash,
      );

  void _validate() {
    if (type != CashuLeafType.commit) {
      if (requiredSignatures < 1 || requiredSignatures > keys.length) {
        throw const FormatException(
          'the threshold must be between 1 and the number of keys',
        );
      }
      for (final key in keys) {
        parseCompressedPoint(key);
      }
      if ({for (final key in keys) key.substring(2)}.length != keys.length) {
        throw const FormatException('a key is listed twice');
      }
    }
    if (time case final time? when time < 0 || time > _maxTime) {
      throw const FormatException('the time is out of range');
    }
    if (hash case final hash? when CashuTools.hexToBytes(hash).length != 32) {
      throw const FormatException('the hash must be 32 bytes');
    }
    // The body is the serialized leaf without its version byte.
    if (serialized.length ~/ 2 - 1 > _maxBodyLength) {
      throw const FormatException('the leaf is too long');
    }
  }

  String _serialize() {
    final bytes = BytesBuilder()..add([0, type.value]);
    void add(int field, List<int> value) => bytes
      ..add([field, value.length >> 8, value.length & 0xff])
      ..add(value);

    if (type != CashuLeafType.commit) {
      add(_nField, [requiredSignatures]);
      add(_keysField, keys.expand(CashuTools.hexToBytes).toList());
    }
    if (time case final time?) {
      add(_timeField, CashuTools.minimalBigEndian(time));
    }
    if (hash case final hash?) add(_hashField, CashuTools.hexToBytes(hash));
    return CashuTools.bytesToHex(bytes.takeBytes());
  }

  @override
  bool operator ==(Object other) =>
      other is CashuConditionLeaf && other.serialized == serialized;

  @override
  int get hashCode => serialized.hashCode;
}
