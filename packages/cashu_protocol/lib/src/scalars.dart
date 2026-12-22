import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dostr_secp256k1/dostr_secp256k1.dart';

import 'cashu_tools.dart';

/// The tagged hash of BIP-340 (NUT-00).
List<int> taggedHash(String tag, List<List<int>> parts) {
  final tagHash = sha256.convert(utf8.encode(tag)).bytes;
  return sha256.convert([
    ...tagHash,
    ...tagHash,
    for (final part in parts) ...part,
  ]).bytes;
}

String scalarToHex(BigInt scalar) => scalar.toRadixString(16).padLeft(64, '0');

BigInt bytesToScalar(List<int> bytes) => BigInt.parse(
  bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join(),
  radix: 16,
);

/// Throws a [FormatException] when [hex] is not 32 bytes between 1 and n - 1.
BigInt parseScalar(String hex) {
  final bytes = CashuTools.hexToBytes(hex);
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
  return CashuTools.pointFromHexString(hex);
}

String publicKeyOf(BigInt scalar) =>
    CashuTools.ecPointToHex(Secp256k1Point.generator * scalar);
