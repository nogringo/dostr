import 'dart:convert';
import 'dart:typed_data';

import 'package:bip32_keys/bip32_keys.dart';
import 'package:crypto/crypto.dart';
import 'package:dostr_secp256k1/dostr_secp256k1.dart';

import 'bls12_381/curve.dart';
import 'cashu_key_derivation.dart';
import 'cashu_keypair.dart';
import 'cashu_seed.dart';
import 'cashu_tools.dart';
import 'keyset_version.dart';

/// What a NUT-13 derivation produces: a secret, a blinding factor or a quote
/// key.
enum DerivationType {
  secret(0),
  blindingFactor(1),
  quoteKey(2);

  final int value;

  const DerivationType(this.value);
}

/// [CashuKeyDerivation] in pure Dart: BIP-32 for `00` keyset ids, HMAC-SHA256
/// for `01` and `02` ones.
class DartCashuKeyDerivation implements CashuKeyDerivation {
  static const int derivationPurpose = 129372;
  static const int derivationCoinType = 0;

  DartCashuKeyDerivation();

  // Caches the constant `m/129373'/20'/0'/0'` prefix of the quote-key path
  // per seed so scanning many counters (e.g. quote-key recovery) doesn't
  // re-derive the master key and shared parent - each of which needs several
  // EC point computations - from scratch on every single counter.
  Uint8List? _cachedQuoteKeySeed;
  Bip32Keys? _cachedQuoteKeyParent;

  @override
  Future<CashuSeedDeriveSecretResult> deriveSecret({
    required Uint8List seedBytes,
    required int counter,
    required String keysetId,
  }) async {
    // Validate keysetId format
    final isValidHex = RegExp(r'^[a-fA-F0-9]+$').hasMatch(keysetId);
    if (!isValidHex) {
      throw Exception('Keyset ID must be valid hex');
    }

    // Choose derivation method based on keyset version
    if (keysetId.startsWith('00')) {
      return _deriveDeprecatedWithSeed(
        seed: seedBytes,
        keysetId: keysetId,
        counter: counter,
      );
    } else if (keysetId.startsWith('01')) {
      return _deriveModernWithSeed(
        seed: seedBytes,
        keysetId: keysetId,
        counter: counter,
      );
    } else if (isV3KeysetId(keysetId)) {
      return _deriveV3(seed: seedBytes, keysetId: keysetId, counter: counter);
    }

    throw Exception(
      'Unrecognized keyset ID version ${keysetId.substring(0, 2)}',
    );
  }

  @override
  Future<CashuKeypair> deriveQuoteKey({
    required Uint8List seedBytes,
    required int counter,
  }) async {
    final handle = _deriveQuoteKeyWithSeed(seed: seedBytes, counter: counter);
    return CashuKeypair.fromPrivateKeyHex(handle);
  }

  /// Deterministic derivation of a NUT-20 mint quote lock key.
  ///
  String _deriveQuoteKeyWithSeed({
    required Uint8List seed,
    required int counter,
  }) {
    // The `m/129373'/20'/0'/0'` prefix is the same for every counter derived
    // from a given seed, so it is cached and only the final (unhardened)
    // counter step is derived on each call.
    Bip32Keys parent;
    if (_cachedQuoteKeyParent != null && identical(seed, _cachedQuoteKeySeed)) {
      parent = _cachedQuoteKeyParent!;
    } else {
      parent = Bip32Keys.fromSeed(seed).derivePath("m/129373'/20'/0'/0'");
      _cachedQuoteKeySeed = seed;
      _cachedQuoteKeyParent = parent;
    }

    final child = parent.derivePath("$counter");

    return CashuTools.bytesToHex(child.private!);
  }

  /// Modern derivation method with explicit seed parameter
  static CashuSeedDeriveSecretResult _deriveModernWithSeed({
    required Uint8List seed,
    required String keysetId,
    required int counter,
  }) {
    final secret = _deriveV01WithSeed(
      seed: seed,
      keysetId: keysetId,
      counter: counter,
      derivationType: DerivationType.secret,
    );

    final blinding = _deriveV01WithSeed(
      seed: seed,
      keysetId: keysetId,
      counter: counter,
      derivationType: DerivationType.blindingFactor,
    );

    return CashuSeedDeriveSecretResult(
      secretHex: CashuTools.bytesToHex(secret),
      blindingHex: CashuTools.bytesToHex(blinding),
    );
  }

  /// Modern derivation method with explicit seed parameter
  static Uint8List _deriveV01WithSeed({
    required Uint8List seed,
    required String keysetId,
    required int counter,
    required DerivationType derivationType,
  }) {
    // Build message: "Cashu_KDF_HMAC_SHA256" || keysetId || counter || type
    final messageBuilder = BytesBuilder();

    // Add domain separator
    messageBuilder.add(utf8.encode('Cashu_KDF_HMAC_SHA256'));

    // Add keyset ID (hex to bytes)
    messageBuilder.add(CashuTools.hexToBytes(keysetId));

    // Add counter as big-endian 64-bit integer
    messageBuilder.add(_bigUint64BE(counter));

    // Add derivation type
    switch (derivationType) {
      case DerivationType.secret:
        messageBuilder.add([0x00]);
        break;
      case DerivationType.blindingFactor:
        messageBuilder.add([0x01]);
        break;
      case DerivationType.quoteKey:
        throw UnsupportedError(
          'quoteKey is derived via deriveQuoteKey(), not deriveSecret()',
        );
    }

    final message = messageBuilder.toBytes();

    // Compute HMAC-SHA256
    final hmacDigest = Uint8List.fromList(
      Hmac(sha256, seed).convert(message).bytes,
    );

    // For blinding factor, ensure it's a valid secp256k1 scalar
    if (derivationType == DerivationType.blindingFactor) {
      final x = _bytesToBigInt(hmacDigest);

      // Optimization: single subtraction instead of modulo
      // Probability of HMAC >= SECP256K1_N is ~2^-128
      if (x >= secp256k1Order) {
        return _bigIntToBytes(x - secp256k1Order);
      }

      if (x == BigInt.zero) {
        throw Exception('Derived invalid blinding scalar r == 0');
      }
    }

    return hmacDigest;
  }

  static CashuSeedDeriveSecretResult _deriveV3({
    required Uint8List seed,
    required String keysetId,
    required int counter,
  }) {
    final scope = CashuTools.hexToBytes(keysetId);
    if (scope.length != 33) {
      throw ArgumentError.value(keysetId, 'keysetId', 'must be a full id');
    }
    if (counter < 0) throw ArgumentError.value(counter, 'counter');

    Uint8List derive(DerivationType type, BigInt order) {
      for (var attempt = 0; attempt < 1 << 16; attempt++) {
        final digest = Uint8List.fromList(
          Hmac(sha256, seed).convert([
            ...utf8.encode('Cashu_KDF_HMAC_SHA256'),
            ..._uint32BE(scope.length),
            ...scope,
            ..._bigUint64BE(counter),
            type.value,
            ..._uint32BE(attempt),
          ]).bytes,
        );
        final value = _bytesToBigInt(digest);
        if (value > BigInt.zero && value < order) return digest;
      }
      throw StateError('No valid scalar');
    }

    final secretKey = CashuTools.bytesToHex(
      derive(DerivationType.secret, secp256k1Order),
    );
    return CashuSeedDeriveSecretResult(
      secretHex: CashuKeypair.fromPrivateKeyHex(secretKey).publicKey,
      blindingHex: CashuTools.bytesToHex(
        derive(DerivationType.blindingFactor, blsOrder),
      ),
      secretKeyHex: secretKey,
    );
  }

  static Uint8List _uint32BE(int value) =>
      Uint8List(4)..buffer.asByteData().setUint32(0, value);

  /// Deprecated BIP32-based derivation with explicit seed parameter
  static CashuSeedDeriveSecretResult _deriveDeprecatedWithSeed({
    required Uint8List seed,
    required String keysetId,
    required int counter,
  }) {
    final masterKey = Bip32Keys.fromSeed(seed);

    final keysetIdInt = _keysetIdToIntStatic(keysetId);

    // Derive shared parent path once
    final sharedParent = masterKey.derivePath(
      "m/$derivationPurpose'/$derivationCoinType'/$keysetIdInt'/$counter'",
    );

    // Then derive final step separately
    final pathKeySecret = sharedParent.derivePath("0");
    final pathKeyBlinding = sharedParent.derivePath("1");

    final pathKeySecretHex = CashuTools.bytesToHex(pathKeySecret.private!);
    final pathKeyBlindingHex = CashuTools.bytesToHex(pathKeyBlinding.private!);

    return CashuSeedDeriveSecretResult(
      secretHex: pathKeySecretHex,
      blindingHex: pathKeyBlindingHex,
    );
  }

  static int _keysetIdToIntStatic(String keysetId) {
    BigInt number = BigInt.parse(keysetId, radix: 16);

    //BigInt modulus = BigInt.from(2).pow(31) - BigInt.one;
    /// precalculated for 2^31 - 1
    BigInt modulus = BigInt.from(2147483647);

    BigInt keysetIdInt = number % modulus;

    return keysetIdInt.toInt();
  }

  /// Convert bytes to BigInt (big-endian)
  static BigInt _bytesToBigInt(Uint8List bytes) {
    BigInt result = BigInt.zero;
    for (int i = 0; i < bytes.length; i++) {
      result = (result << 8) | BigInt.from(bytes[i]);
    }
    return result;
  }

  /// Convert BigInt to bytes (big-endian, 32 bytes)
  static Uint8List _bigIntToBytes(BigInt value) {
    final result = <int>[];
    var temp = value;

    while (temp > BigInt.zero) {
      result.insert(0, (temp & BigInt.from(0xff)).toInt());
      temp = temp >> 8;
    }

    // Pad to 32 bytes
    while (result.length < 32) {
      result.insert(0, 0);
    }

    return Uint8List.fromList(result);
  }

  /// Convert integer to big-endian 64-bit bytes - web-compatible
  static Uint8List _bigUint64BE(int value) {
    final buffer = Uint8List(8);

    // Manually split into high and low 32-bit parts
    // This works on both VM and Web
    final high = (value ~/ 0x100000000) & 0xFFFFFFFF;
    final low = value & 0xFFFFFFFF;

    // Write high 32 bits (big-endian)
    buffer[0] = (high >> 24) & 0xff;
    buffer[1] = (high >> 16) & 0xff;
    buffer[2] = (high >> 8) & 0xff;
    buffer[3] = high & 0xff;

    // Write low 32 bits (big-endian)
    buffer[4] = (low >> 24) & 0xff;
    buffer[5] = (low >> 16) & 0xff;
    buffer[6] = (low >> 8) & 0xff;
    buffer[7] = low & 0xff;

    return buffer;
  }
}
