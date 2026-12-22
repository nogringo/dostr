import 'dart:typed_data';

import 'package:dostr_secp256k1/dostr_secp256k1.dart';

import 'cashu_condition_leaf.dart';
import 'cashu_tools.dart';
import 'scalars.dart';

/// How the secret of a v3 proof commits to its spending conditions (NUT-10):
/// the tree of the leaves and the key tweaked by its root. Everything is hex.
abstract final class CashuNutroot {
  /// The point `H`, of which nobody knows the private key.
  static const String numsPoint =
      '0250929b74c1a04954b78b4b6035e97a5e078a5a0f28ec96d547bfee9ace803ac0';

  static const int maxLeaves = 8;

  static String leafHash(CashuConditionLeaf leaf) => _hex(
    taggedHash('Cashu_NutrootLeaf', [CashuTools.hexToBytes(leaf.serialized)]),
  );

  /// The root of the tree of [leaves], whose order does not matter.
  ///
  /// Throws an [ArgumentError] when there are none, or more than [maxLeaves].
  static String merkleRoot(List<CashuConditionLeaf> leaves) =>
      _fold(leaves, 0).root;

  /// The sibling hashes from the leaf at [index] of [leaves] to the root.
  static List<String> merklePath(List<CashuConditionLeaf> leaves, int index) =>
      _fold(leaves, RangeError.checkValidIndex(index, leaves)).path;

  static ({String root, List<String> path}) _fold(
    List<CashuConditionLeaf> leaves,
    int index,
  ) {
    if (leaves.isEmpty || leaves.length > maxLeaves) {
      throw ArgumentError('must hold 1 to $maxLeaves leaves', 'leaves');
    }
    // The order of lowercase hex is the one of the bytes.
    var level = leaves.map(leafHash).toList();
    final target = level[index];
    level.sort();
    var position = level.indexOf(target);

    final path = <String>[];
    while (level.length > 1) {
      final sibling = position ^ 1;
      if (sibling < level.length) path.add(level[sibling]);
      position ~/= 2;
      level = [
        for (var i = 0; i < level.length; i += 2)
          i + 1 < level.length ? _branch(level[i], level[i + 1]) : level[i],
      ];
    }
    return (root: level.single, path: path);
  }

  static String _branch(String a, String b) {
    final sorted = [a, b]..sort();
    return _hex(
      taggedHash(
        'Cashu_NutrootBranch',
        sorted.map(CashuTools.hexToBytes).toList(),
      ),
    );
  }

  /// `t`, what the internal key is tweaked by. Without [merkleRoot] it is the
  /// empty tweak, for a key that commits to no conditions.
  static BigInt tweak(String internalKey, [String? merkleRoot]) =>
      bytesToScalar(
        taggedHash('Cashu_NutrootTweak', [
          CashuTools.hexToBytes(internalKey),
          if (merkleRoot != null) CashuTools.hexToBytes(merkleRoot),
        ]),
      ) %
      secp256k1Order;

  /// The secret that commits [internalKey] to the tree of [merkleRoot].
  static String tweakedKey(String internalKey, [String? merkleRoot]) {
    final point =
        parseCompressedPoint(internalKey) +
        Secp256k1Point.generator * tweak(internalKey, merkleRoot);
    if (point.isInfinity) {
      throw FormatException('Not a usable internal key', internalKey);
    }
    return CashuTools.ecPointToHex(point);
  }

  /// `K`, an internal key that nobody can sign with, from a secret random
  /// [offset] `u`.
  static String numsKey(String offset) => CashuTools.ecPointToHex(
    CashuTools.pointFromHexString(numsPoint) +
        Secp256k1Point.generator * parseScalar(offset),
  );

  /// What the signatures of [leaf] sign, for an input whose digest is
  /// [inputDigest].
  static Uint8List scriptDigest(
    List<int> inputDigest,
    CashuConditionLeaf leaf,
  ) => Uint8List.fromList(
    taggedHash('Cashu_NutrootScript', [
      inputDigest,
      CashuTools.hexToBytes(leafHash(leaf)),
    ]),
  );

  static String _hex(List<int> bytes) =>
      CashuTools.bytesToHex(Uint8List.fromList(bytes));
}
