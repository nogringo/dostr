import '../encoding.dart';

/// What the receiver of a v3 proof needs to spend it (NUT-00), as hex.
///
/// `CashuLock` makes the one of a proof with spending conditions (NUT-10,
/// NUT-28), and `CashuSpendPaths` reads it.
class CashuSpendInfo {
  /// `k`, the private key of the proof's secret: whoever has it can spend the
  /// proof
  final String? privateKey;

  /// `E`, from which the receiver derives their private key (NUT-28)
  final String? ephemeralKey;

  /// `K`, the key that the secret is built from
  final String? internalKey;

  /// `u`, which proves that nobody has the private key of [internalKey]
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

  bool get isEmpty =>
      privateKey == null &&
      ephemeralKey == null &&
      internalKey == null &&
      numsOffset == null &&
      tree == null;

  factory CashuSpendInfo.fromJson(Map json) => CashuSpendInfo(
    privateKey: json['privateKey'] as String?,
    ephemeralKey: json['ephemeralKey'] as String?,
    internalKey: json['internalKey'] as String?,
    numsOffset: json['numsOffset'] as String?,
    tree: (json['tree'] as List?)?.cast<String>().toList(),
  );

  /// Holds the [privateKey] in clear.
  Map<String, Object> toJson() => {
    'privateKey': ?privateKey,
    'ephemeralKey': ?ephemeralKey,
    'internalKey': ?internalKey,
    'numsOffset': ?numsOffset,
    'tree': ?tree,
  };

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
    if (privateKey case final key?) 'k': hexToBytes(key),
    if (ephemeralKey case final key?) 'e': hexToBytes(key),
    if (internalKey case final key?) 'i': hexToBytes(key),
    if (numsOffset case final offset?) 'u': hexToBytes(offset),
    if (tree case final tree?) 't': tree.map(hexToBytes).toList(),
  };
}
