import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dostr_secp256k1/dostr_secp256k1.dart';

import 'entities/cashu_blinded_message.dart';
import 'entities/cashu_keyset.dart';
import 'entities/cashu_proof.dart';

/// Cashu helpers: secp256k1 points, hash_to_curve, amounts, keysets and mint
/// URLs.
class CashuTools {
  static const String apiVersion = 'v1';
  static const String hashToCurveDomainSeparator =
      'Secp256k1_HashToCurve_Cashu_';
  static const String _mintQuoteSignatureDomainSeparator =
      'Cashu_MintQuoteSig_v1';

  static final Random _random = Random.secure();

  static String composeUrl({
    required String mintUrl,
    required String path,
    String version = '$apiVersion/',
  }) {
    return '$mintUrl/$version$path';
  }

  /// Splits an amount into a list of powers of two.
  /// eg, 5 will be split into [1, 4]
  // No shifts: they are 32-bit on the web.
  static List<int> splitAmount(int value) {
    return [
      for (var power = 1; value > 0; power *= 2, value ~/= 2)
        if (value.isOdd) power,
    ];
  }

  static Secp256k1Point hashToCurve(String hash) {
    const maxAttempt = 65536;

    final msgHash = sha256.convert([
      ...utf8.encode(hashToCurveDomainSeparator),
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

    throw Exception('Failed to find a valid point after $maxAttempt attempts');
  }

  /// The point that [hexString] encodes in SEC1. Throws a [FormatException]
  /// when it encodes no point of secp256k1.
  static Secp256k1Point pointFromHexString(String hexString) {
    return Secp256k1Point.fromSec1(hexToBytes(hexString)) ??
        (throw FormatException('Not a secp256k1 point', hexString));
  }

  static String ecPointToHex(Secp256k1Point point, {bool compressed = true}) {
    return bytesToHex(point.toSec1(compressed: compressed));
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
    return bytesToHex(Schnorr.sign(messageHash, hexToBytes(privateKeyHex)));
  }

  /// [value] in as few bytes as it takes, none for 0.
  // Division, not shifts: shifts are 32-bit on the web.
  static List<int> minimalBigEndian(int value) {
    final bytes = <int>[];
    for (var rest = value; rest > 0; rest ~/= 256) {
      bytes.insert(0, rest % 256);
    }
    return bytes;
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

  static Uint8List randomBytes(int length) =>
      Uint8List.fromList(List.generate(length, (_) => _random.nextInt(256)));

  /// A uniformly random secp256k1 scalar in `[1, n - 1]`.
  static BigInt randomScalar() {
    while (true) {
      final scalar = BigInt.parse(bytesToHex(randomBytes(32)), radix: 16);
      if (scalar > BigInt.zero && scalar < secp256k1Order) return scalar;
    }
  }

  static Uint8List hexToBytes(String hex) {
    if (hex.length.isOdd) {
      throw FormatException('Hex string has an odd length', hex);
    }
    final bytes = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = _hexDigit(hex, 2 * i) << 4 | _hexDigit(hex, 2 * i + 1);
    }
    return bytes;
  }

  static int _hexDigit(String hex, int index) {
    final digit = int.tryParse(hex[index], radix: 16);
    if (digit == null) throw FormatException('Invalid hex digit', hex, index);
    return digit;
  }

  static String bytesToHex(Uint8List bytes) {
    return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join('');
  }

  /// Filters keysets by unit and returns the active keyset.
  /// Throws an exception if no keysets are found with the specified unit
  /// or if no active keyset is found.
  static CashuKeyset filterKeysetsByUnitActive({
    required List<CashuKeyset> keysets,
    required String unit,
  }) {
    final keysetsFiltered = keysets
        .where((keyset) => keyset.unit == unit)
        .toList();

    if (keysetsFiltered.isEmpty) {
      throw Exception('No keysets found with unit: $unit');
    }

    try {
      return keysetsFiltered.firstWhere((keyset) => keyset.active);
    } catch (_) {
      throw Exception('No active keyset found for unit: $unit');
    }
  }

  /// filters keysets by unit
  static List<CashuKeyset> filterKeysetsByUnit({
    required List<CashuKeyset> keysets,
    required String unit,
  }) {
    return keysets.where((keyset) => keyset.unit == unit).toList();
  }

  /// Sums the amounts of all proofs in the list. \
  /// Returns the total amount.
  static int sumOfProofs({required List<CashuProof> proofs}) {
    return proofs.fold(0, (sum, proof) => sum + proof.amount);
  }

  /// Calculates the number of blank outputs needed for a given fee reserve.
  static int calculateNumberOfBlankOutputs(int feeReserveSat) {
    if (feeReserveSat < 0) {
      throw Exception("Fee reserve can't be negative.");
    }

    if (feeReserveSat == 0) {
      return 0;
    }

    return max((log(feeReserveSat) / ln2).ceil(), 1);
  }

  static List<CashuProof> filterProofsByUnit({
    required List<CashuProof> proofs,
    required String unit,
    required List<CashuKeyset> keysets,
  }) {
    return proofs.where((proof) {
      final keyset = keysets.firstWhere(
        (keyset) => keyset.id == proof.keysetId,
        orElse: () => throw Exception('Keyset not found for proof: $proof'),
      );
      return keyset.unit == unit;
    }).toList();
  }
}
