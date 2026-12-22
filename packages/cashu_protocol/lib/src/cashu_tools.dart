import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dostr_secp256k1/dostr_secp256k1.dart';

import 'encoding.dart';
import 'entities/cashu_blinded_message.dart';
import 'entities/cashu_keyset.dart';
import 'entities/cashu_proof.dart';
import 'scalars.dart';

/// The calculations of the NUTs that belong to no single type: hash_to_curve,
/// keyset ids, mint quote signatures, amounts and fees.
class CashuTools {
  static const String _hashToCurveDomainSeparator =
      'Secp256k1_HashToCurve_Cashu_';
  static const String _mintQuoteSignatureDomainSeparator =
      'Cashu_MintQuoteSig_v1';

  /// Splits [value] into amounts that [keyset] has a key for, largest first,
  /// and gives them in ascending order: 5 is [1, 4] with keys for powers of two.
  ///
  /// Throws an [ArgumentError] when a part of [value] is left that no key can
  /// sign.
  static List<int> splitAmount(int value, {required CashuKeyset keyset}) {
    if (value < 0) throw ArgumentError.value(value, 'value', 'negative');
    final keyAmounts = {
      for (final pair in keyset.mintKeyPairs)
        if (pair.amount > 0) pair.amount,
    }.toList()..sort();

    final parts = <int>[];
    var rest = value;
    for (final amount in keyAmounts.reversed) {
      parts.addAll(List.filled(rest ~/ amount, amount));
      rest %= amount;
    }
    if (rest > 0) {
      throw ArgumentError.value(
        value,
        'value',
        'leaves $rest that no key of keyset ${keyset.id} can sign',
      );
    }
    return parts.reversed.toList();
  }

  static Secp256k1Point hashToCurve(String hash) {
    const maxAttempt = 65536;

    final msgHash = sha256.convert([
      ...utf8.encode(_hashToCurveDomainSeparator),
      ...utf8.encode(hash),
    ]).bytes;

    for (int counter = 0; counter < maxAttempt; counter++) {
      final counterBytes = Uint8List(4)
        ..buffer.asByteData().setUint32(0, counter, Endian.little);
      final x = sha256.convert([...msgHash, ...counterBytes]).bytes;

      final point = Secp256k1Point.fromSec1([2, ...x]);
      if (point != null) {
        return point;
      }
    }

    throw StateError('Failed to find a valid point after $maxAttempt attempts');
  }

  /// The NUT-20 signature of a mint request for [quote] and its
  /// [blindedMessagesOutputs], in their request order, with the private key
  /// the quote is locked to.
  static String createMintSignature({
    required String quote,
    required List<CashuBlindedMessage> blindedMessagesOutputs,
    required String privateKeyHex,
  }) {
    final message = BytesBuilder(copy: false)
      ..add(utf8.encode(_mintQuoteSignatureDomainSeparator));
    void addWithLength(List<int> bytes) {
      message
        ..add(Uint8List(4)..buffer.asByteData().setUint32(0, bytes.length))
        ..add(bytes);
    }

    addWithLength(utf8.encode(quote));
    for (final output in blindedMessagesOutputs) {
      addWithLength(minimalBigEndian(output.amount));
      addWithLength(hexToBytes(output.blindedMessage));
    }

    final messageHash = sha256.convert(message.takeBytes()).bytes;
    return signDigest(messageHash, privateKeyHex);
  }

  /// The id that [keys], public keys by amount, derive (NUT-02), in the version
  /// that [version] starts with: an id, or its first two digits. Null when that
  /// is not a version of NUT-02, as with the base64 ids of old mints.
  ///
  /// Throws a [FormatException] on a [unit] that a v3 keyset cannot have.
  static String? deriveKeysetId({
    required String version,
    required Map<BigInt, String> keys,
    required String unit,
    int inputFeePPK = 0,
    int? finalExpiry,
  }) {
    final amounts = keys.keys.toList()..sort();
    if (version.startsWith('00') && (version.length == 16 || version == '00')) {
      final hash = sha256.convert([
        for (final amount in amounts) ...hexToBytes(keys[amount]!),
      ]);
      return '00${hash.toString().substring(0, 14)}';
    }
    // A base64 id can start with the same digits.
    if (version.length != 66 && version.length != 2) return null;

    if (version.startsWith('01')) {
      final preimage = [
        [for (final amount in amounts) '$amount:${keys[amount]!.toLowerCase()}']
            .join(','),
        'unit:${unit.toLowerCase()}',
        if (inputFeePPK != 0) 'input_fee_ppk:$inputFeePPK',
        if (finalExpiry != null && finalExpiry != 0)
          'final_expiry:$finalExpiry',
      ].join('|');
      return '01${sha256.convert(utf8.encode(preimage))}';
    }

    if (!version.startsWith('02')) return null;
    if (!RegExp(r'^[a-z0-9_-]+$').hasMatch(unit)) {
      throw FormatException('Not the unit of a v3 keyset', unit);
    }
    List<int> framed(List<int> bytes) => [
      ...Uint8List(4)..buffer.asByteData().setUint32(0, bytes.length),
      ...bytes,
    ];
    final preimage = [
      ...framed([
        for (final amount in amounts) ...[
          ...framed(_minimalBytes(amount)),
          ...framed(hexToBytes(keys[amount]!)),
        ],
      ]),
      ...framed(utf8.encode(unit)),
      ...framed(minimalBigEndian(inputFeePPK)),
    ];
    return '02${sha256.convert(preimage)}';
  }

  static List<int> _minimalBytes(BigInt value) {
    if (value == BigInt.zero) return const [];
    final hex = value.toRadixString(16);
    return hexToBytes(hex.length.isOdd ? '0$hex' : hex);
  }

  /// The fee in the keyset's unit to spend [proofs] in one swap or melt
  /// (NUT-02): the inputs must add up to the outputs plus this fee.
  ///
  /// [inputFeePPKs] holds the `inputFeePPK` of each keyset by its id. Throws an
  /// [ArgumentError] when the keyset of a proof is missing.
  static int calculateInputFees({
    required List<CashuProof> proofs,
    required Map<String, int> inputFeePPKs,
  }) {
    final sum = proofs.fold(
      0,
      (sum, proof) =>
          sum +
          (inputFeePPKs[proof.keysetId] ??
              (throw ArgumentError(
                'no fee for keyset ${proof.keysetId}',
                'inputFeePPKs',
              ))),
    );
    return (sum + 999) ~/ 1000;
  }

  /// Sums the amounts of all proofs in the list. \
  /// Returns the total amount.
  static int sumOfProofs({required List<CashuProof> proofs}) {
    return proofs.fold(0, (sum, proof) => sum + proof.amount);
  }

  /// Calculates the number of blank outputs needed for a given fee reserve.
  static int calculateNumberOfBlankOutputs(int feeReserveSat) {
    if (feeReserveSat < 0) {
      throw ArgumentError.value(feeReserveSat, 'feeReserveSat', 'negative');
    }

    if (feeReserveSat == 0) {
      return 0;
    }

    // Not log(): it rounds up some powers of two, such as 2^29.
    var count = 1;
    for (var power = 2; power < feeReserveSat; power *= 2) {
      count++;
    }
    return count;
  }
}
