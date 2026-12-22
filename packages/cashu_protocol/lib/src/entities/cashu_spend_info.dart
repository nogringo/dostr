import '../cashu_tools.dart';

/// What the receiver of a v3 proof needs to spend it (NUT-00), as hex.
///
/// This package spends with [privateKey] only. The other fields, for the
/// spending conditions of NUT-10 and NUT-28, are kept from one token to the
/// next.
class CashuSpendInfo {
  /// `k`, the private key of the proof's secret: whoever has it can spend the
  /// proof
  final String? privateKey;

  /// `E`
  final String? ephemeralKey;

  /// `K`
  final String? internalKey;

  /// `u`
  final String? numsOffset;

  /// `tree`, the serialized condition leaves
  final List<String>? tree;

  CashuSpendInfo({
    this.privateKey,
    this.ephemeralKey,
    this.internalKey,
    this.numsOffset,
    this.tree,
  });

  /// Whether this is a [privateKey] and nothing else.
  bool get isBearer =>
      privateKey != null &&
      ephemeralKey == null &&
      internalKey == null &&
      numsOffset == null &&
      tree == null;

  factory CashuSpendInfo.fromV4Json(Map json) {
    String? hex(String key) => (json[key] as String?)?.toLowerCase();
    return CashuSpendInfo(
      privateKey: hex('k'),
      ephemeralKey: hex('e'),
      internalKey: hex('i'),
      numsOffset: hex('u'),
      tree: (json['t'] as List?)
          ?.map((leaf) => (leaf as String).toLowerCase())
          .toList(),
    );
  }

  Map<String, Object> toV4Json() => {
    if (privateKey case final key?) 'k': CashuTools.hexToBytes(key),
    if (ephemeralKey case final key?) 'e': CashuTools.hexToBytes(key),
    if (internalKey case final key?) 'i': CashuTools.hexToBytes(key),
    if (numsOffset case final offset?) 'u': CashuTools.hexToBytes(offset),
    if (tree case final tree?) 't': tree.map(CashuTools.hexToBytes).toList(),
  };
}
