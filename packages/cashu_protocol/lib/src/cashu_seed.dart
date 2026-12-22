import 'package:bip39_mnemonic/bip39_mnemonic.dart';

import 'entities/cashu_user_seedphrase.dart';

/// A NUT-13 secret and its blinding factor, as hex.
class CashuSeedDeriveSecretResult {
  final String secretHex;
  final String blindingHex;

  /// The private key of the secret, on a v3 keyset, whose secrets are public
  /// keys. Null on an older one.
  final String? secretKeyHex;

  CashuSeedDeriveSecretResult({
    required this.secretHex,
    required this.blindingHex,
    this.secretKeyHex,
  });
}

/// The BIP-39 seed that NUT-13 secrets are derived from.
class CashuSeed {
  static const int derivationPurpose = 129372;
  static const int derivationCoinType = 0;

  Mnemonic? _userSeedPhrase;
  List<int> _cachedSeed = [];

  /// Throws when [userSeedPhrase] is invalid.
  CashuSeed({CashuUserSeedphrase? userSeedPhrase}) {
    if (userSeedPhrase != null) {
      setSeedPhrase(
        seedPhrase: userSeedPhrase.seedPhrase,
        language: userSeedPhrase.language,
        passphrase: userSeedPhrase.passphrase,
      );
    }
  }

  /// set the user seed phrase
  /// ? calling this function is expensive because it computes the seed
  /// throws an exception if the seed phrase is invalid
  void setSeedPhrase({
    required String seedPhrase,
    Language language = Language.english,
    String passphrase = '',
  }) {
    _userSeedPhrase = Mnemonic.fromSentence(
      seedPhrase,
      language,
      passphrase: passphrase,
    );

    _cachedSeed = _userSeedPhrase!.seed;
  }

  Mnemonic getSeedPhrase() {
    _seedCheck();
    return _userSeedPhrase!;
  }

  List<int> getSeedBytes() {
    _seedCheck();
    return _cachedSeed;
  }

  /// generate a new seed phrase
  /// optionally specify the language, passphrase and length
  /// returns the generated seed phrase
  static String generateSeedPhrase({
    Language language = Language.english,
    String passphrase = '',
    MnemonicLength length = MnemonicLength.words24,
  }) {
    final seed = Mnemonic.generate(
      language,
      length: length,
      passphrase: passphrase,
    );

    return seed.sentence;
  }

  bool get isSeedPhraseSet => _userSeedPhrase != null;

  void _seedCheck() {
    if (!isSeedPhraseSet) {
      throw Exception('Seed phrase is not set');
    }
    if (_cachedSeed.isEmpty) {
      throw Exception('Seed bytes are not computed');
    }
  }

  static int keysetIdToInt(String keysetId) {
    BigInt number = BigInt.parse(keysetId, radix: 16);

    //BigInt modulus = BigInt.from(2).pow(31) - BigInt.one;
    /// precalculated for 2^31 - 1
    BigInt modulus = BigInt.from(2147483647);

    BigInt keysetIdInt = number % modulus;

    return keysetIdInt.toInt();
  }
}
