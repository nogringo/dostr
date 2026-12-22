import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dostr_secp256k1/dostr_secp256k1.dart';

import 'cashu_tools.dart';
import 'scalars.dart';

/// Pay-to-Blinded-Key (NUT-28): public keys that only their owner recognizes,
/// so that the mint cannot link the proofs locked to them. Everything is hex.
abstract final class CashuP2bk {
  /// The scalar that blinds the key at [slot], 0 for the internal key and then
  /// one for each key of the leaves.
  ///
  /// The sender gives the receiver's [publicKey] and the ephemeral
  /// [privateKey], and the receiver the ephemeral [publicKey] and their own
  /// [privateKey].
  static BigInt blindingScalar({
    required String publicKey,
    required String privateKey,
    required int slot,
  }) => _blindingScalar(sharedSecret(publicKey, privateKey), slot);

  /// `P'`, the receiver's [publicKey] blinded for [slot].
  static String blindPublicKey({
    required String publicKey,
    required String ephemeralPrivateKey,
    required int slot,
  }) {
    final blinded =
        parseCompressedPoint(publicKey) +
        Secp256k1Point.generator *
            blindingScalar(
              publicKey: publicKey,
              privateKey: ephemeralPrivateKey,
              slot: slot,
            );
    if (blinded.isInfinity) {
      throw StateError('The ephemeral key blinds to no key: use another one');
    }
    return CashuTools.ecPointToHex(blinded);
  }

  /// The private key of [blindedKey], which blinds the public key of
  /// [privateKey] for [slot], or null when it blinds another one.
  static String? derivePrivateKey({
    required String blindedKey,
    required String privateKey,
    required String ephemeralKey,
    required int slot,
  }) => candidates(
    sharedSecret(ephemeralKey, privateKey),
    parseScalar(privateKey),
    slot,
  )[blindedKey];
}

/// The x coordinate of the ECDH point, `Zx`.
List<int> sharedSecret(String publicKey, String privateKey) =>
    (parseCompressedPoint(publicKey) * parseScalar(privateKey))
        .toSec1(compressed: true)
        .sublist(1);

/// The two keys that [privateKey] can be blinded to for [slot], as public key
/// to private key: that of its public key, and that of the same one with an
/// even y, which is how Nostr knows it.
Map<String, String> candidates(
  List<int> sharedSecret,
  BigInt privateKey,
  int slot,
) {
  final blinding = _blindingScalar(sharedSecret, slot);
  return {
    for (final key in [privateKey, secp256k1Order - privateKey])
      if ((key + blinding) % secp256k1Order case final scalar
          when scalar != BigInt.zero)
        publicKeyOf(scalar): scalarToHex(scalar),
  };
}

BigInt _blindingScalar(List<int> sharedSecret, int slot) {
  RangeError.checkValueInInterval(slot, 0, 255, 'slot');
  final message = [...utf8.encode('Cashu_P2BK_v1'), ...sharedSecret, slot];
  for (final input in [
    message,
    [...message, 0xff],
  ]) {
    final scalar = bytesToScalar(sha256.convert(input).bytes);
    if (scalar > BigInt.zero && scalar < secp256k1Order) return scalar;
  }
  throw StateError('The ephemeral key gives no blinding: use another one');
}
