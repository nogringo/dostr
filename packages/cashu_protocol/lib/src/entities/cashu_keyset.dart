import '../cashu_tools.dart';

/// A mint keyset: its id, unit, input fee and the public key for each amount
/// (NUT-01, NUT-02).
class CashuKeyset {
  final String id;
  final String mintUrl;
  final String unit;
  final bool active;
  final int inputFeePPK;

  /// when the mint may stop honoring the keyset, in unix seconds
  final int? finalExpiry;
  final Set<CashuMintKeyPair> mintKeyPairs;
  int? fetchedAt;

  CashuKeyset({
    required this.id,
    required this.mintUrl,
    required this.unit,
    required this.active,
    required this.inputFeePPK,
    required this.mintKeyPairs,
    this.finalExpiry,
    this.fetchedAt,
  }) {
    fetchedAt ??= DateTime.now().millisecondsSinceEpoch ~/ 1000;
  }

  /// Throws an [ArgumentError] when the responses are about two keysets, and a
  /// [FormatException] when the id is not the one that the keys derive (NUT-02):
  /// the mint may be giving each user other keys, to tell them apart. An id of
  /// a version older than NUT-02 has nothing to check.
  factory CashuKeyset.fromResponses({
    required CashuKeysetResponse keysetResponse,
    required CashuKeysResponse keysResponse,
  }) {
    if (keysetResponse.id != keysResponse.id ||
        keysetResponse.mintUrl != keysResponse.mintUrl ||
        keysetResponse.unit != keysResponse.unit) {
      throw ArgumentError('Keyset and keys responses do not match');
    }
    final derivedId = CashuTools.deriveKeysetId(
      version: keysetResponse.id,
      keys: keysResponse.allKeys,
      unit: keysetResponse.unit,
      inputFeePPK: keysetResponse.inputFeePPK,
      finalExpiry: keysetResponse.finalExpiry,
    );
    if (derivedId != null && derivedId != keysetResponse.id) {
      throw FormatException(
        'The id of a keyset of ${keysetResponse.mintUrl} is not the one of its '
        'keys, $derivedId',
        keysetResponse.id,
      );
    }

    return CashuKeyset(
      id: keysetResponse.id,
      mintUrl: keysetResponse.mintUrl,
      unit: keysetResponse.unit,
      active: keysetResponse.active,
      inputFeePPK: keysetResponse.inputFeePPK,
      finalExpiry: keysetResponse.finalExpiry,
      mintKeyPairs: keysResponse.mintKeyPairs,
    );
  }

  factory CashuKeyset.fromJson(Map<String, dynamic> json) {
    return CashuKeyset(
      id: json['id'] as String,
      mintUrl: json['mintUrl'] as String,
      unit: json['unit'] as String,
      active: json['active'] as bool,
      inputFeePPK: json['inputFeePPK'] as int,
      mintKeyPairs: (json['mintKeyPairs'] as List<dynamic>)
          .map(
            (e) => CashuMintKeyPair(
              amount: e['amount'] as int,
              pubkey: e['pubkey'] as String,
            ),
          )
          .toSet(),
      finalExpiry: json['finalExpiry'] as int?,
      fetchedAt: json['fetchedAt'] as int?,
    );
  }

  Map<String, Object?> toJson() {
    return {
      'id': id,
      'mintUrl': mintUrl,
      'unit': unit,
      'active': active,
      'inputFeePPK': inputFeePPK,
      'mintKeyPairs': mintKeyPairs
          .map((pair) => {'amount': pair.amount, 'pubkey': pair.pubkey})
          .toList(),
      'finalExpiry': ?finalExpiry,
      'fetchedAt': fetchedAt,
    };
  }
}

/// The mint public key that signs [amount] in a keyset.
class CashuMintKeyPair {
  final int amount;
  final String pubkey;

  CashuMintKeyPair({required this.amount, required this.pubkey});
}

/// A keyset as `GET /v1/keysets` lists it, without its keys (NUT-02).
class CashuKeysetResponse {
  final String id;
  final String mintUrl;
  final String unit;
  final bool active;
  final int inputFeePPK;

  /// when the mint may stop honoring the keyset, in unix seconds
  final int? finalExpiry;

  CashuKeysetResponse({
    required this.id,
    required this.mintUrl,
    required this.unit,
    required this.active,
    required this.inputFeePPK,
    this.finalExpiry,
  });

  factory CashuKeysetResponse.fromServerMap({
    required Map<String, dynamic> map,
    required String mintUrl,
  }) {
    return CashuKeysetResponse(
      id: map['id'] as String,
      mintUrl: mintUrl,
      unit: map['unit'] as String,
      active: map['active'] as bool,
      inputFeePPK: map['input_fee_ppk'] as int? ?? 0,
      finalExpiry: map['final_expiry'] as int?,
    );
  }
}

/// The keys of a keyset, as `GET /v1/keys` returns them (NUT-01).
class CashuKeysResponse {
  final String id;
  final String mintUrl;
  final String unit;
  final Set<CashuMintKeyPair> mintKeyPairs;

  /// Every key by its amount, those that [mintKeyPairs] leaves out included:
  /// the keyset id commits to all of them.
  final Map<BigInt, String> allKeys;

  CashuKeysResponse({
    required this.id,
    required this.mintUrl,
    required this.unit,
    required this.mintKeyPairs,
    Map<BigInt, String>? allKeys,
  }) : allKeys =
           allKeys ??
           {
             for (final pair in mintKeyPairs)
               BigInt.from(pair.amount): pair.pubkey,
           };

  factory CashuKeysResponse.fromServerMap({
    required Map<String, dynamic> map,
    required String mintUrl,
  }) {
    final mintKeyPairs = <CashuMintKeyPair>{};
    final keys = map['keys'] as Map<String, dynamic>;

    for (final entry in keys.entries) {
      /// some mints have keysets with values like: 9223372036854775808, larger then int max \
      /// even accounting for fiat values these proofs are unrealistic \
      /// => skipped
      final amount = int.tryParse(entry.key);
      if (amount != null) {
        mintKeyPairs.add(CashuMintKeyPair(amount: amount, pubkey: entry.value));
      }
    }

    return CashuKeysResponse(
      id: map['id'] as String,
      mintUrl: mintUrl,
      unit: map['unit'] as String,
      mintKeyPairs: mintKeyPairs,
      allKeys: {
        for (final MapEntry(:key, :value) in keys.entries)
          BigInt.parse(key): value as String,
      },
    );
  }
}
