import '../cashu_token_encoder.dart';
import '../encoding.dart';
import 'cashu_proof.dart';

/// A Cashu token: proofs from one mint, in one unit, with a memo.
class CashuToken {
  final List<CashuProof> proofs;

  /// user msg
  final String memo;

  final String unit;

  final String mintUrl;

  CashuToken({
    required this.proofs,
    required this.memo,
    required this.unit,
    required this.mintUrl,
  });

  /// This token with every short keyset id replaced with the one of [keysetIds]
  /// it stands for (NUT-00). Mints only know full ids, so resolve a received
  /// token against `getKeysets` before anything else.
  ///
  /// Throws a [FormatException] when an id stands for none of [keysetIds], or
  /// for several.
  CashuToken resolveKeysetIds(Iterable<String> keysetIds) {
    final known = keysetIds.toSet();
    String resolve(String id) {
      if (known.contains(id)) return id;
      final matches = [
        // ids of 8 bytes are v1 ones, which have no short form
        if (id.length == 16 && !id.startsWith('00'))
          ...known.where((full) => full.startsWith(id)),
      ];
      if (matches.length != 1) {
        throw FormatException(
          matches.isEmpty ? 'Unknown keyset id' : 'Ambiguous short keyset id',
          id,
        );
      }
      return matches.single;
    }

    return CashuToken(
      proofs: [
        for (final proof in proofs)
          proof.copyWith(keysetId: resolve(proof.keysetId)),
      ],
      memo: memo,
      unit: unit,
      mintUrl: mintUrl,
    );
  }

  Map toV4Json() {
    Map<String, List<Map>> allProofs = <String, List<Map>>{};

    for (final proof in proofs) {
      final keysetId = proof.keysetId;
      final proofMaps = allProofs.putIfAbsent(keysetId, () => <Map>[]);
      proofMaps.add(proof.toV4Json());
    }

    final proofMap = allProofs.entries
        .map((entry) => {"i": hexToBytes(entry.key), "p": entry.value})
        .toList();

    return {
      'm': mintUrl,
      'u': unit,
      if (memo.isNotEmpty) 'd': memo,
      't': proofMap,
    };
  }

  String toV4TokenString() {
    return CashuTokenEncoder.encodeTokenV4(token: this);
  }

  factory CashuToken.fromV4Json(Map json) {
    final mint = json['m'];
    final unit = json['u'];
    if (mint is! String || mint.isEmpty || unit is! String || unit.isEmpty) {
      throw const FormatException('Mint URL or unit is missing or empty');
    }
    final memo = json['d']?.toString() ?? '';
    final tokensJson = json['t'];

    if (tokensJson is! List) {
      throw const FormatException('Invalid token format: "t" should be a list');
    }

    final myProofs = List<CashuProof>.empty(growable: true);

    for (final tokenJson in tokensJson) {
      // cbor turns byte strings into uppercase hex, mints use lowercase
      final keysetId = (tokenJson['i'] as String).toLowerCase();

      final proofsJson = tokenJson['p'] as List<dynamic>? ?? [];

      for (final proofJson in proofsJson) {
        final myProof = CashuProof.fromV4Json(
          json: proofJson as Map,
          keysetId: keysetId,
        );
        myProofs.add(myProof);
      }
    }

    return CashuToken(mintUrl: mint, proofs: myProofs, memo: memo, unit: unit);
  }
}
