import 'cashu_condition_leaf.dart';
import 'cashu_nutroot.dart';
import 'cashu_p2bk.dart';
import 'cashu_tools.dart';
import 'entities/cashu_spend_info.dart';
import 'scalars.dart';

/// The secret of an output of a v3 keyset that someone else, or some
/// conditions, can spend (NUT-10, NUT-28).
///
/// Make one for each output: two outputs with the same lock have the same
/// secret, and the mint only takes one of them.
class CashuLock {
  /// the secret to blind
  final String secret;

  /// What the receiver needs to spend the proof. It travels in the token.
  final CashuSpendInfo spendInfo;

  CashuLock._(this.secret, this.spendInfo);

  /// Locks to [publicKey], which can spend at any time. [leaves] are other ways
  /// to spend, such as a refund after a time.
  ///
  /// Public keys are compressed: put `02` in front of a Nostr one. [publicKey]
  /// is always blinded, so the mint does not see it. The keys of [leaves] are
  /// only when they are in [blindedKeys]: their owners have to expect it.
  ///
  /// Throws an [ArgumentError] when a key is invalid or one of [blindedKeys] is
  /// in no leaf. [ephemeralPrivateKey] is for test vectors only.
  factory CashuLock.toKey(
    String publicKey, {
    List<CashuConditionLeaf> leaves = const [],
    Set<String> blindedKeys = const {},
    String? ephemeralPrivateKey,
  }) {
    _checkKey(publicKey);
    final ephemeral = ephemeralPrivateKey ?? _randomKey();
    final internalKey = CashuP2bk.blindPublicKey(
      publicKey: publicKey,
      ephemeralPrivateKey: ephemeral,
      slot: 0,
    );
    final tree = _blind(leaves, blindedKeys, ephemeral);
    return CashuLock._(
      tree.isEmpty
          ? internalKey
          : CashuNutroot.tweakedKey(internalKey, CashuNutroot.merkleRoot(tree)),
      CashuSpendInfo(
        ephemeralKey: publicKeyOf(parseScalar(ephemeral)),
        internalKey: tree.isEmpty ? null : internalKey,
        tree: _serialize(tree),
      ),
    );
  }

  /// Locks to [leaves] only: nobody can spend without satisfying one.
  ///
  /// Throws an [ArgumentError] when none of [leaves] can be spent, or one of
  /// [blindedKeys] is in no leaf. [numsOffset] and [ephemeralPrivateKey] are for
  /// test vectors only.
  factory CashuLock.toConditions(
    List<CashuConditionLeaf> leaves, {
    Set<String> blindedKeys = const {},
    String? numsOffset,
    String? ephemeralPrivateKey,
  }) {
    if (leaves.every((leaf) => leaf.type == CashuLeafType.commit)) {
      throw ArgumentError('must hold one that can be spent', 'leaves');
    }
    final offset = numsOffset ?? _randomKey();
    final internalKey = CashuNutroot.numsKey(offset);
    final ephemeral = blindedKeys.isEmpty
        ? null
        : ephemeralPrivateKey ?? _randomKey();
    final tree = ephemeral == null
        ? leaves
        : _blind(leaves, blindedKeys, ephemeral);
    return CashuLock._(
      CashuNutroot.tweakedKey(internalKey, CashuNutroot.merkleRoot(tree)),
      CashuSpendInfo(
        ephemeralKey: ephemeral == null
            ? null
            : publicKeyOf(parseScalar(ephemeral)),
        internalKey: internalKey,
        numsOffset: offset,
        tree: _serialize(tree),
      ),
    );
  }

  static String _randomKey() => scalarToHex(CashuTools.randomScalar());

  static List<String>? _serialize(List<CashuConditionLeaf> tree) =>
      tree.isEmpty ? null : [for (final leaf in tree) leaf.serialized];

  static void _checkKey(String key) {
    try {
      parseCompressedPoint(key);
    } on FormatException {
      throw ArgumentError.value(key, 'publicKey', 'not a compressed key');
    }
  }

  static List<CashuConditionLeaf> _blind(
    List<CashuConditionLeaf> leaves,
    Set<String> blindedKeys,
    String ephemeral,
  ) {
    final toBlind = {for (final key in blindedKeys) key.toLowerCase()};
    final unknown = toBlind.difference({
      for (final leaf in leaves) ...leaf.keys,
    });
    if (unknown.isNotEmpty) {
      throw ArgumentError.value(unknown, 'blindedKeys', 'in no leaf');
    }

    var slot = 0;
    return [
      for (final leaf in leaves)
        leaf.mapKeys((key) {
          slot++;
          return toBlind.contains(key)
              ? CashuP2bk.blindPublicKey(
                  publicKey: key,
                  ephemeralPrivateKey: ephemeral,
                  slot: slot,
                )
              : key;
        }),
    ];
  }
}
