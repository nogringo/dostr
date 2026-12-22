import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dostr_secp256k1/dostr_secp256k1.dart';

import 'encoding.dart';

final Random _random = Random.secure();

/// The tagged hash of BIP-340 (NUT-00).
List<int> taggedHash(String tag, List<List<int>> parts) {
  final tagHash = sha256.convert(utf8.encode(tag)).bytes;
  return sha256.convert([
    ...tagHash,
    ...tagHash,
    for (final part in parts) ...part,
  ]).bytes;
}

/// The BIP-340 signature of [digest], as hex, always the same for a key: a
/// request sent again must be identical for the mint to find its cached answer
/// (NUT-19).
String signDigest(List<int> digest, String privateKeyHex) => bytesToHex(
  Schnorr.sign(digest, hexToBytes(privateKeyHex), auxRand: Uint8List(32)),
);

String scalarToHex(BigInt scalar) => scalar.toRadixString(16).padLeft(64, '0');

BigInt bytesToScalar(List<int> bytes) =>
    BigInt.parse(bytesToHex(bytes), radix: 16);

/// A uniformly random secp256k1 scalar in `[1, n - 1]`.
BigInt randomScalar() {
  while (true) {
    final scalar = bytesToScalar(
      List.generate(32, (_) => _random.nextInt(256)),
    );
    if (scalar > BigInt.zero && scalar < secp256k1Order) return scalar;
  }
}

/// The point that [hex] encodes in SEC1. Throws a [FormatException] when it
/// encodes no point of secp256k1.
Secp256k1Point pointFromHex(String hex) =>
    Secp256k1Point.fromSec1(hexToBytes(hex)) ??
    (throw FormatException('Not a secp256k1 point', hex));

String pointToHex(Secp256k1Point point) => bytesToHex(point.toSec1());

/// Throws a [FormatException] when [hex] is not 32 bytes between 1 and n - 1.
BigInt parseScalar(String hex) {
  final bytes = hexToBytes(hex);
  final scalar = bytes.length == 32 ? bytesToScalar(bytes) : BigInt.zero;
  if (scalar == BigInt.zero || scalar >= secp256k1Order) {
    throw const FormatException('Not a secp256k1 private key');
  }
  return scalar;
}

/// Throws a [FormatException] when [hex] is not a compressed point.
Secp256k1Point parseCompressedPoint(String hex) {
  if (hex.length != 66) {
    throw FormatException('Not a compressed public key', hex);
  }
  return pointFromHex(hex);
}

String publicKeyOf(BigInt scalar) =>
    pointToHex(Secp256k1Point.generator * scalar);
