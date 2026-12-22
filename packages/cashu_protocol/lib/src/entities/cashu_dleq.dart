import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dostr_secp256k1/dostr_secp256k1.dart';

import '../cashu_tools.dart';

/// The proof that a mint signed with the key it publishes (NUT-12), on a
/// keyset older than v3.
class CashuDleq {
  /// the challenge, as hex
  final String e;

  /// the response, as hex
  final String s;

  /// The blinding factor, as hex. Whoever receives the proof needs it to verify
  /// it, and the mint does not send it.
  final String? r;

  CashuDleq({required this.e, required this.s, this.r});

  factory CashuDleq.fromJson(Map json) => CashuDleq(
    e: _scalarHex(json['e'] as String),
    s: _scalarHex(json['s'] as String),
    r: json['r'] == null ? null : _scalarHex(json['r'] as String),
  );

  static String _scalarHex(String hex) => hex.toLowerCase().padLeft(64, '0');

  Map<String, Object> toJson() => {'e': e, 's': s, 'r': ?r};

  Map<String, Object> toV4Json() => {
    'e': CashuTools.hexToBytes(e),
    's': CashuTools.hexToBytes(s),
    if (r case final r?) 'r': CashuTools.hexToBytes(r),
  };

  /// Whether [mintKey] signed [blindedMessage] into [blindedSignature].
  bool verify({
    required Secp256k1Point mintKey,
    required Secp256k1Point blindedMessage,
    required Secp256k1Point blindedSignature,
  }) {
    final challenge = BigInt.tryParse(e, radix: 16);
    final response = BigInt.tryParse(s, radix: 16);
    if (challenge == null || response == null) return false;

    final r1 = Secp256k1Point.generator * response - mintKey * challenge;
    final r2 = blindedMessage * response - blindedSignature * challenge;
    if (r1.isInfinity || r2.isInfinity) return false;
    final hash = sha256.convert(
      utf8.encode(
        [r1, r2, mintKey, blindedSignature]
            .map((point) => CashuTools.ecPointToHex(point, compressed: false))
            .join(),
      ),
    );
    return hash.toString() == e.padLeft(64, '0');
  }
}
