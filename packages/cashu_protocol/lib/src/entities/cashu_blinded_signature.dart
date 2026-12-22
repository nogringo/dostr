import 'cashu_dleq.dart';

/// The mint's signature `C_` on a blinded message (NUT-00).
class CashuBlindedSignature {
  CashuBlindedSignature({
    required this.id,
    required this.amount,
    required this.blindedSignature,
    this.dleq,
  });

  final String id;
  final int amount;

  /// C_ blinded signature
  final String blindedSignature;

  /// the mint's proof that it used its published key (NUT-12)
  final CashuDleq? dleq;

  factory CashuBlindedSignature.fromServerMap(Map json) {
    return CashuBlindedSignature(
      id: json['id'],
      amount: json['amount'] is int
          ? json['amount']
          : int.tryParse(json['amount']) ?? 0,
      blindedSignature: json['C_'] ?? '',
      dleq: json['dleq'] == null
          ? null
          : CashuDleq.fromJson(json['dleq'] as Map),
    );
  }

  Map<String, Object> toJson() => {
    'id': id,
    'amount': amount,
    'C_': blindedSignature,
    'dleq': ?dleq?.toJson(),
  };

  @override
  String toString() {
    return '${super.toString()}, id: $id, amount: $amount, blindedSignature: $blindedSignature';
  }
}
