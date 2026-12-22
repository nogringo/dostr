import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dostr_secp256k1/dostr_secp256k1.dart';

import 'cashu_condition_leaf.dart';
import 'cashu_nutroot.dart';
import 'cashu_p2bk.dart';
import 'cashu_tools.dart';
import 'entities/cashu_proof.dart';
import 'entities/cashu_spend_info.dart';
import 'scalars.dart';

/// The ways to spend a v3 proof, and those that some private keys give
/// (NUT-10, NUT-28).
class CashuSpendPaths {
  /// The private key of the secret, when it can be derived. It spends the proof
  /// alone and at any time.
  ///
  /// Never send it in a token: for a proof locked to a key, whoever locked it
  /// can work out the private key of the receiver from it.
  final String? privateKey;

  /// The conditions, each of which is enough to spend. Empty when there are
  /// none, or when the proof does not disclose them.
  final List<CashuConditionLeaf> leaves;

  /// Whether nobody can spend without satisfying one of [leaves].
  final bool isScriptOnly;

  final String? _internalKey;
  final Map<String, String> _privateKeys;

  CashuSpendPaths._({
    required this.privateKey,
    this.leaves = const [],
    this.isScriptOnly = false,
    String? internalKey,
    Map<String, String> privateKeys = const {},
  }) : _internalKey = internalKey,
       _privateKeys = privateKeys;

  /// Reads the `spendInfo` of [proof], with the [privateKeys] of the wallet
  /// that the proof may be locked to.
  ///
  /// Throws a [FormatException] when it does not match the secret, or holds a
  /// condition this package does not know: do not accept such a proof. One
  /// locked to someone else without conditions does not match either, as only
  /// its receiver can check it.
  factory CashuSpendPaths.of(
    CashuProof proof, {
    List<String> privateKeys = const [],
  }) {
    final own = privateKeys.map(parseScalar).toList();
    // Both signs: a key can be known by its x coordinate only.
    final byPublicKey = {
      for (final key in own)
        for (final scalar in [secp256k1Order - key, key])
          publicKeyOf(scalar): scalarToHex(scalar),
    };

    final info = proof.spendInfo;
    if (info == null || info.isEmpty) {
      return CashuSpendPaths._(privateKey: byPublicKey[proof.secret]);
    }
    return _read(proof.secret, info, own, byPublicKey);
  }

  static CashuSpendPaths _read(
    String secret,
    CashuSpendInfo info,
    List<BigInt> own,
    Map<String, String> byPublicKey,
  ) {
    final CashuSpendInfo(
      privateKey: bearerKey,
      :ephemeralKey,
      :internalKey,
      :numsOffset,
      :tree,
    ) = info;
    if (bearerKey != null && (ephemeralKey != null || numsOffset != null) ||
        numsOffset != null && (tree == null || internalKey == null) ||
        tree != null &&
            (tree.isEmpty || tree.length > CashuNutroot.maxLeaves)) {
      throw const FormatException('Invalid spend info');
    }
    if (internalKey != null) parseCompressedPoint(internalKey);
    if (ephemeralKey != null) parseCompressedPoint(ephemeralKey);

    final leaves = [...?tree?.map(CashuConditionLeaf.parse)];
    final root = leaves.isEmpty ? null : CashuNutroot.merkleRoot(leaves);

    final sharedSecrets = [
      if (ephemeralKey != null)
        for (final key in own)
          (key, sharedSecret(ephemeralKey, scalarToHex(key))),
    ];
    Map<String, String> blinded(int slot) => {
      for (final (key, shared) in sharedSecrets)
        ...candidates(shared, key, slot),
    };

    CashuSpendPaths? build(
      String key,
      String? scalar, {
      bool allowBare = true,
    }) {
      final isBare = root == null && allowBare && key == secret;
      if (!isBare && CashuNutroot.tweakedKey(key, root) != secret) return null;
      final slots = leaves.fold(0, (sum, leaf) => sum + leaf.keys.length);
      return CashuSpendPaths._(
        privateKey: scalar == null || isBare
            ? scalar
            : _tweak(scalar, CashuNutroot.tweak(key, root)),
        leaves: List.unmodifiable(leaves),
        isScriptOnly: numsOffset != null,
        internalKey: key,
        privateKeys: {
          ...byPublicKey,
          // By value and not by position: the leaves may come in any order.
          for (var slot = 1; slot <= slots; slot++) ...blinded(slot),
        },
      );
    }

    Never mismatch() =>
        throw const FormatException('The spend info does not match the secret');

    if (bearerKey != null || numsOffset != null) {
      final key = bearerKey != null
          ? publicKeyOf(parseScalar(bearerKey))
          : CashuNutroot.numsKey(numsOffset!);
      if (internalKey != null && internalKey != key) mismatch();
      return build(key, bearerKey) ?? mismatch();
    }

    for (final MapEntry(key: key, value: scalar) in blinded(0).entries) {
      if (internalKey != null && internalKey != key) continue;
      if (build(key, scalar) case final paths?) return paths;
    }
    if (internalKey == null) mismatch();
    return build(internalKey, byPublicKey[internalKey], allowBare: false) ??
        mismatch();
  }

  static String? _tweak(String scalar, BigInt tweak) {
    final tweaked = (parseScalar(scalar) + tweak) % secp256k1Order;
    return tweaked == BigInt.zero ? null : scalarToHex(tweaked);
  }

  /// The private keys that can sign for [leaf], in the order of its keys.
  List<String> privateKeysOf(CashuConditionLeaf leaf) => [
    for (final key in leaf.keys) ?_privateKeys[key],
  ];

  /// Whether [witness] can spend the proof now.
  bool canSpend({List<String> preimages = const [], DateTime? now}) =>
      privateKey != null || _openLeaf(preimages, now) != null;

  /// The witness that spends the input whose digest is [inputDigest], with the
  /// [privateKey] or else the first of [leaves] that the private keys and the
  /// [preimages], as hex, satisfy. Null when there is none.
  ///
  /// [now] defaults to the clock of the device, and the mint goes by its own.
  String? witness(
    List<int> inputDigest, {
    List<String> preimages = const [],
    DateTime? now,
  }) {
    if (privateKey case final key?) {
      return jsonEncode({
        'signatures': [_sign(inputDigest, key)],
      });
    }
    final open = _openLeaf(preimages, now);
    if (open == null) return null;
    final (leaf, preimage) = open;
    return scriptWitness(
      inputDigest,
      leaf: leaf,
      signatures: [
        for (final key in privateKeysOf(leaf).take(leaf.requiredSignatures))
          signLeaf(inputDigest, leaf, key),
      ],
      preimage: preimage,
    );
  }

  /// The signature of [leaf] with one of its keys, for the input whose digest
  /// is [inputDigest]. When a leaf needs several signers, each one makes theirs
  /// and [scriptWitness] puts them together.
  static String signLeaf(
    List<int> inputDigest,
    CashuConditionLeaf leaf,
    String privateKey,
  ) => _sign(CashuNutroot.scriptDigest(inputDigest, leaf), privateKey);

  static String _sign(List<int> digest, String privateKey) =>
      CashuTools.bytesToHex(
        Schnorr.sign(digest, CashuTools.hexToBytes(privateKey)),
      );

  /// The witness that spends through [leaf] the input whose digest is
  /// [inputDigest], with [signatures] in any order.
  ///
  /// Throws an [ArgumentError] when [leaf] is not one of [leaves], when too few
  /// of its keys signed, or when it needs another [preimage].
  String scriptWitness(
    List<int> inputDigest, {
    required CashuConditionLeaf leaf,
    required List<String> signatures,
    String? preimage,
  }) {
    final index = leaves.indexOf(leaf);
    if (index < 0 || leaf.type == CashuLeafType.commit) {
      throw ArgumentError('not a leaf that spends this proof', 'leaf');
    }
    if (leaf.type == CashuLeafType.hashlock
        ? preimage == null || !_opens(preimage, leaf)
        : preimage != null) {
      throw ArgumentError('not the one of the leaf', 'preimage');
    }

    final digest = CashuNutroot.scriptDigest(inputDigest, leaf);
    // The mint wants them in the order of the keys.
    final ordered = [
      for (final key in leaf.keys)
        ?signatures
            .where(
              (signature) => Schnorr.verify(
                digest,
                CashuTools.hexToBytes(signature),
                CashuTools.hexToBytes(key).sublist(1),
              ),
            )
            .firstOrNull,
    ];
    if (ordered.length < leaf.requiredSignatures) {
      throw ArgumentError(
        '${ordered.length} valid of the ${leaf.requiredSignatures} needed',
        'signatures',
      );
    }

    return jsonEncode({
      'leaf': leaf.serialized,
      'control': {
        'K': _internalKey,
        'path': CashuNutroot.merklePath(leaves, index),
      },
      'signatures': ordered,
      'preimage': ?preimage,
    });
  }

  (CashuConditionLeaf, String?)? _openLeaf(
    List<String> preimages,
    DateTime? now,
  ) {
    final seconds = (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
    for (final leaf in leaves) {
      if (leaf.type == CashuLeafType.commit ||
          privateKeysOf(leaf).length < leaf.requiredSignatures ||
          (leaf.time ?? 0) > seconds) {
        continue;
      }
      if (leaf.type != CashuLeafType.hashlock) return (leaf, null);
      final preimage = preimages
          .where((preimage) => _opens(preimage, leaf))
          .firstOrNull;
      if (preimage != null) return (leaf, preimage);
    }
    return null;
  }

  static bool _opens(String preimage, CashuConditionLeaf leaf) {
    final bytes = CashuTools.hexToBytes(preimage);
    return bytes.length == 32 && sha256.convert(bytes).toString() == leaf.hash;
  }
}
