import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'curve.dart';

/// The weight of each proof in the batch verification of NUT-00, from its
/// compressed signature and mint key, and its secret.
List<BigInt> blsBatchWeights(
  List<(List<int> signature, List<int> mintKey, List<int> secret)> proofs,
) {
  final challenge = sha256.convert([
    ...utf8.encode('Cashu_BLS_Batch_v1'),
    for (final (signature, mintKey, secret) in proofs) ...[
      ...signature,
      ...mintKey,
      ..._uint32(secret.length),
      ...secret,
    ],
  ]).bytes;

  return [for (var i = 0; i < proofs.length; i++) _weight(challenge, i)];
}

BigInt _weight(List<int> challenge, int index) {
  for (var counter = 0; ; counter++) {
    final hash = sha256.convert([
      ...challenge,
      ..._uint32(index),
      ..._uint32(counter),
    ]);
    final weight = BigInt.parse(hash.toString(), radix: 16);
    if (weight > BigInt.zero && weight < blsOrder) return weight;
  }
}

Uint8List _uint32(int value) =>
    Uint8List(4)..buffer.asByteData().setUint32(0, value);
