import 'dart:convert';
import 'dart:typed_data';

import 'package:dostr_secp256k1/dostr_secp256k1.dart';

import 'bls12_381/batch_weights.dart';
import 'bls12_381/curve.dart';
import 'bls12_381/hash_to_curve.dart';
import 'bls12_381/pairing.dart';
import 'cashu_exceptions.dart';
import 'cashu_key_derivation.dart';
import 'cashu_lock.dart';
import 'cashu_p2pk.dart';
import 'cashu_seed.dart';
import 'cashu_spend_paths.dart';
import 'cashu_tools.dart';
import 'encoding.dart';
import 'entities/cashu_blinded_message.dart';
import 'entities/cashu_blinded_signature.dart';
import 'entities/cashu_dleq.dart';
import 'entities/cashu_keyset.dart';
import 'entities/cashu_proof.dart';
import 'entities/cashu_spend_info.dart';
import 'keyset_version.dart';
import 'scalars.dart';

/// A blinded message `B_` as hex, with the blinding factor `r` that unblinds
/// its signature.
typedef BlindMessageResult = (String blindedMessageHex, BigInt r);

/// The blind signatures of NUT-00: blinds outputs and unblinds the mint's
/// signatures into proofs, on secp256k1 or on BLS12-381 for a v3 keyset.
class CashuBdhke {
  /// NUT-13 outputs for [amounts], one counter from [nextCounter] each. A
  /// reused counter derives an output the mint already signed.
  static Future<List<CashuBlindedMessageItem>> createBlindedMsgForAmounts({
    required String keysetId,
    required List<int> amounts,
    required CashuSeed cashuSeed,
    required CashuKeyDerivation cashuSeedSecretGenerator,
    required Future<int> Function() nextCounter,
  }) async {
    final seedBytes = Uint8List.fromList(cashuSeed.getSeedBytes());
    final items = <CashuBlindedMessageItem>[];

    for (final amount in amounts) {
      final derived = await cashuSeedSecretGenerator.deriveSecret(
        seedBytes: seedBytes,
        counter: await nextCounter(),
        keysetId: keysetId,
      );

      final (blindedMessageHex, r) = blindMessage(
        derived.secretHex,
        keysetId: keysetId,
        r: BigInt.parse(derived.blindingHex, radix: 16),
      );

      items.add(
        CashuBlindedMessageItem(
          blindedMessage: CashuBlindedMessage(
            id: keysetId,
            amount: amount,
            blindedMessage: blindedMessageHex,
          ),
          secret: derived.secretHex,
          r: r,
          secretKey: derived.secretKeyHex,
          amount: amount,
        ),
      );
    }

    return items;
  }

  /// An output of the v3 keyset [keysetId] that [lock] locks. Give each output
  /// a lock of its own. Older keysets go through [createP2pkMsg].
  ///
  /// The seed phrase cannot restore it: store it before the mint gets it.
  static CashuBlindedMessageItem createLockedMsg({
    required String keysetId,
    required int amount,
    required CashuLock lock,
  }) {
    if (!isV3KeysetId(keysetId)) {
      throw ArgumentError.value(keysetId, 'keysetId', 'not a v3 keyset');
    }
    final (blindedMessageHex, r) = blindMessage(
      lock.secret,
      keysetId: keysetId,
    );
    return CashuBlindedMessageItem(
      blindedMessage: CashuBlindedMessage(
        id: keysetId,
        amount: amount,
        blindedMessage: blindedMessageHex,
      ),
      secret: lock.secret,
      r: r,
      spendInfo: lock.spendInfo,
      amount: amount,
    );
  }

  /// An output of [keysetId], older than v3, that [lock] locks. Give each output
  /// a lock of its own.
  ///
  /// The seed phrase cannot restore it: store it before the mint gets it.
  static CashuBlindedMessageItem createP2pkMsg({
    required String keysetId,
    required int amount,
    required CashuP2pk lock,
  }) {
    if (isV3KeysetId(keysetId)) {
      throw ArgumentError.value(
        keysetId,
        'keysetId',
        'a v3 keyset, which takes a CashuLock',
      );
    }
    final (blindedMessageHex, r) = blindMessage(
      lock.secret,
      keysetId: keysetId,
    );
    return CashuBlindedMessageItem(
      blindedMessage: CashuBlindedMessage(
        id: keysetId,
        amount: amount,
        blindedMessage: blindedMessageHex,
      ),
      secret: lock.secret,
      r: r,
      amount: amount,
    );
  }

  /// Blinds [secret] for the curve that the keyset [keysetId] signs with. On a
  /// v3 keyset, [secret] is a public key as hex.
  static BlindMessageResult blindMessage(
    String secret, {
    required String keysetId,
    BigInt? r,
  }) {
    if (isV3KeysetId(keysetId)) {
      final factor = r ?? _randomBlsScalar();
      final y = hashToCurveG1(hexToBytes(secret));
      return (bytesToHex((y * factor).toBytes()), factor);
    }

    final Y = CashuTools.hashToCurve(secret);

    r ??= randomScalar();

    final blindedMessage = Y + Secp256k1Point.generator * r;
    if (blindedMessage.isInfinity) {
      throw StateError('Failed to compute blinded message');
    }

    final String blindedMessageHex = pointToHex(blindedMessage);
    return (blindedMessageHex, r);
  }

  static BigInt _randomBlsScalar() {
    while (true) {
      final scalar = randomScalar();
      if (scalar < blsOrder) return scalar;
    }
  }

  /// Unblinds a signature of a keyset older than v3.
  static Secp256k1Point unblindingSignature({
    required String cHex,
    required String kHex,
    required BigInt r,
  }) {
    final cPoint = pointFromHex(cHex);
    final K = pointFromHex(kHex);
    return cPoint - K * r;
  }

  /// The proofs of a swap or a mint. The mint returns [mintSignatures] in the
  /// order it got the outputs, so the i-th one signs the i-th of
  /// [blindedMessages].
  ///
  /// Throws a [FormatException] when the mint did not sign every output for the
  /// amount it asks: [unblindBlankOutputs] still unblinds what it signed.
  ///
  /// Throws a [CashuInvalidSignatureException] when a signature is not one of
  /// [mintPublicKeys]. That is always checked on a v3 keyset, and on an older
  /// one when the mint sent a DLEQ proof (NUT-12).
  static List<CashuProof> unblindSignatures({
    required List<CashuBlindedSignature> mintSignatures,
    required List<CashuBlindedMessageItem> blindedMessages,
    required CashuKeyset mintPublicKeys,
  }) {
    if (mintSignatures.length != blindedMessages.length) {
      throw FormatException(
        'The mint returned ${mintSignatures.length} signatures for '
        '${blindedMessages.length} outputs',
      );
    }
    for (final (i, signature) in mintSignatures.indexed) {
      final asked = blindedMessages[i].blindedMessage.amount;
      if (signature.amount != asked) {
        throw FormatException(
          'The mint signed ${signature.amount} instead of $asked for the '
          'output at index $i',
        );
      }
    }
    return unblindBlankOutputs(
      mintSignatures: mintSignatures,
      blindedMessages: blindedMessages,
      mintPublicKeys: mintPublicKeys,
    );
  }

  /// The proofs of outputs whose amounts the mint tells: NUT-08 change, which
  /// can have fewer signatures than [blindedMessages]. Restored outputs go
  /// through [unblindRestored].
  ///
  /// The i-th of [mintSignatures] signs the i-th of [blindedMessages]. Throws as
  /// [unblindSignatures] does, but does not compare the amounts: check their sum
  /// against what you expect.
  static List<CashuProof> unblindBlankOutputs({
    required List<CashuBlindedSignature> mintSignatures,
    required List<CashuBlindedMessageItem> blindedMessages,
    required CashuKeyset mintPublicKeys,
  }) {
    if (mintSignatures.length > blindedMessages.length) {
      throw FormatException(
        'The mint returned ${mintSignatures.length} signatures for '
        '${blindedMessages.length} outputs',
      );
    }

    final keysByAmount = {
      for (final keyPair in mintPublicKeys.mintKeyPairs)
        keyPair.amount: keyPair.pubkey,
    };

    final proofs = [
      for (final (i, signature) in mintSignatures.indexed)
        _unblind(
          signature,
          blindedMessages[i],
          mintPublicKeys.id,
          keysByAmount,
        ),
    ];
    if (isV3KeysetId(mintPublicKeys.id) &&
        !_verifyV3Signatures(proofs, keysByAmount)) {
      throw CashuInvalidSignatureException(
        'a signature is not one of keyset ${mintPublicKeys.id}',
      );
    }
    return proofs;
  }

  /// The proofs of a restore (NUT-09), from the [restoredOutputs] and the
  /// [mintSignatures] that the mint answers with.
  ///
  /// The mint leaves out the outputs it never signed, so each signature goes to
  /// the one of [blindedMessages] that has the same `B_`. The proofs come in the
  /// order of the answer.
  ///
  /// Throws a [FormatException] when the answer has an output that is not one of
  /// [blindedMessages], has one twice, or has not one signature for each. Throws
  /// a [CashuInvalidSignatureException] as [unblindSignatures] does.
  static List<CashuProof> unblindRestored({
    required List<CashuBlindedMessage> restoredOutputs,
    required List<CashuBlindedSignature> mintSignatures,
    required List<CashuBlindedMessageItem> blindedMessages,
    required CashuKeyset mintPublicKeys,
  }) {
    if (mintSignatures.length != restoredOutputs.length) {
      throw FormatException(
        'The mint returned ${mintSignatures.length} signatures for '
        '${restoredOutputs.length} restored outputs',
      );
    }
    final itemsByMessage = {
      for (final item in blindedMessages)
        item.blindedMessage.blindedMessage.toLowerCase(): item,
    };
    return unblindBlankOutputs(
      mintSignatures: mintSignatures,
      blindedMessages: [
        for (final output in restoredOutputs)
          itemsByMessage.remove(output.blindedMessage.toLowerCase()) ??
              (throw FormatException(
                'The mint restored an output that was not asked, or twice',
                output.blindedMessage,
              )),
      ],
      mintPublicKeys: mintPublicKeys,
    );
  }

  static CashuProof _unblind(
    CashuBlindedSignature signature,
    CashuBlindedMessageItem message,
    String keysetId,
    Map<int, String> keysByAmount,
  ) {
    if (signature.id != keysetId) {
      throw FormatException(
        'The mint signed with keyset ${signature.id} instead of $keysetId',
      );
    }
    final mintPubkey = keysByAmount[signature.amount];
    if (mintPubkey == null) {
      throw FormatException(
        'No key for amount ${signature.amount} in keyset $keysetId',
      );
    }

    if (isV3KeysetId(keysetId)) {
      final blinded = BlsG1.fromBytes(hexToBytes(signature.blindedSignature));
      if (blinded == null) {
        throw CashuInvalidSignatureException('not a point of G1');
      }
      return CashuProof(
        secret: message.secret,
        amount: signature.amount,
        unblindedSig: bytesToHex(
          (blinded * message.r.modInverse(blsOrder)).toBytes(),
        ),
        keysetId: keysetId,
        spendInfo:
            message.spendInfo ??
            (message.secretKey == null
                ? null
                : CashuSpendInfo(privateKey: message.secretKey)),
      );
    }

    final dleq = signature.dleq;
    if (dleq != null &&
        !dleq.verify(
          mintKey: pointFromHex(mintPubkey),
          blindedMessage: pointFromHex(message.blindedMessage.blindedMessage),
          blindedSignature: pointFromHex(signature.blindedSignature),
        )) {
      throw CashuInvalidSignatureException(
        'the DLEQ proof does not match keyset $keysetId',
      );
    }

    final unblindedSig = unblindingSignature(
      cHex: signature.blindedSignature,
      kHex: mintPubkey,
      r: message.r,
    );
    if (unblindedSig.isInfinity) {
      throw CashuInvalidSignatureException('unblinds to no point');
    }

    return CashuProof(
      secret: message.secret,
      amount: signature.amount,
      unblindedSig: pointToHex(unblindedSig),
      keysetId: keysetId,
      dleq: dleq == null
          ? null
          : CashuDleq(
              e: dleq.e,
              s: dleq.s,
              r: message.r.toRadixString(16).padLeft(64, '0'),
            ),
    );
  }

  /// Whether a received [proof] is worth its amount, without asking the mint:
  /// it can still be spent already.
  ///
  /// On a v3 keyset, that is a signature of [keyset] and a way to spend the
  /// proof now: the private key it carries, or the [privateKeys] of the wallet
  /// and the [preimages] it knows. Others may be able to spend it too: before
  /// keeping such a proof instead of swapping it, check its [CashuSpendPaths].
  ///
  /// On an older keyset, that is a valid DLEQ proof (NUT-12). Null when the
  /// proof has none, or one without its blinding factor: only the mint can tell.
  /// A P2PK secret (NUT-11) also needs [privateKeys] that can spend it now, and
  /// others may be able to as well: read [CashuP2pk.parse] before keeping it.
  /// Null with other spending conditions, such as a hashlock or `SIG_ALL`, which
  /// are not checked.
  static bool? verifyProof({
    required CashuProof proof,
    required CashuKeyset keyset,
    List<String> privateKeys = const [],
    List<String> preimages = const [],
  }) {
    if (proof.keysetId != keyset.id) return false;
    final mintPubkey = keyset.mintKeyPairs
        .where((pair) => pair.amount == proof.amount)
        .firstOrNull
        ?.pubkey;
    if (mintPubkey == null) return false;

    try {
      if (isV3KeysetId(keyset.id)) {
        return CashuSpendPaths.of(
              proof,
              privateKeys: privateKeys,
            ).canSpend(preimages: preimages) &&
            _verifyV3Signatures([proof], {proof.amount: mintPubkey});
      }

      final dleq = proof.dleq;
      final factor = dleq?.r;
      if (dleq == null || factor == null) return null;
      final r = BigInt.parse(factor, radix: 16);
      final mintKey = pointFromHex(mintPubkey);
      final isSigned = dleq.verify(
        mintKey: mintKey,
        blindedMessage:
            CashuTools.hashToCurve(proof.secret) + Secp256k1Point.generator * r,
        blindedSignature: pointFromHex(proof.unblindedSig) + mintKey * r,
      );
      if (!isSigned || !_mayHoldConditions(proof.secret)) return isSigned;
      final lock = CashuP2pk.parse(proof.secret);
      if (lock == null || lock.isSigAll || !_hasOneReading(proof.secret)) {
        return null;
      }
      return lock.canSpend(privateKeys: privateKeys);
    } on FormatException {
      return false;
    }
  }

  // Not jsonDecode: the parser of a mint can accept what Dart refuses.
  static bool _mayHoldConditions(String secret) =>
      secret.trimLeft().startsWith('[');

  // A field given twice could be read as another lock by the mint.
  static bool _hasOneReading(String json) {
    String withoutSpaces(String text) => text.replaceAll(RegExp(r'\s'), '');
    return withoutSpaces(json) == withoutSpaces(jsonEncode(jsonDecode(json)));
  }

  // Batch verification of NUT-00
  static bool _verifyV3Signatures(
    List<CashuProof> proofs,
    Map<int, String> keysByAmount,
  ) {
    if (proofs.isEmpty) return true;
    final keys = {
      for (final amount in {for (final proof in proofs) proof.amount})
        amount: hexToBytes(keysByAmount[amount]!),
    };
    final secrets = [for (final proof in proofs) hexToBytes(proof.secret)];
    final signatures = [
      for (final proof in proofs) hexToBytes(proof.unblindedSig),
    ];
    final weights = blsBatchWeights([
      for (final (i, proof) in proofs.indexed)
        (signatures[i], keys[proof.amount]!, secrets[i]),
    ]);

    BlsG1? signatureSum;
    final secretSums = <int, BlsG1>{};
    for (final (i, proof) in proofs.indexed) {
      final signature = BlsG1.fromBytes(signatures[i]);
      if (signature == null) return false;
      final weighted = signature * weights[i];
      signatureSum = signatureSum == null ? weighted : signatureSum + weighted;
      final y = hashToCurveG1(secrets[i]) * weights[i];
      secretSums.update(proof.amount, (sum) => sum + y, ifAbsent: () => y);
    }

    final pairs = [(-signatureSum!, BlsG2.generator)];
    for (final MapEntry(key: amount, value: sum) in secretSums.entries) {
      final key = BlsG2.fromBytes(keys[amount]!);
      if (key == null) return false;
      pairs.add((sum, key));
    }
    return isPairingProductOne(pairs);
  }
}
