import 'cashu_blinded_signature.dart';
import 'cashu_quote.dart';

/// A melt quote (NUT-05): what paying [request] with ecash costs, fee reserve
/// included.
class CashuQuoteMelt {
  final String request;
  final String quoteId;
  final int amount;
  final int? feeReserve;
  final bool paid;
  final int? expiry;
  final String mintUrl;
  final CashuQuoteState state;
  final String unit;

  /// the proof of payment, once paid
  final String? paymentPreimage;

  /// The NUT-08 change, once paid: unblind it with the outputs of the melt.
  final List<CashuBlindedSignature> change;

  CashuQuoteMelt({
    required this.quoteId,
    required this.amount,
    required this.feeReserve,
    required this.paid,
    required this.expiry,
    required this.mintUrl,
    required this.state,
    required this.unit,
    required this.request,
    this.paymentPreimage,
    this.change = const [],
  });

  factory CashuQuoteMelt.fromServerMap({
    required Map<String, dynamic> json,
    required String mintUrl,
    String? request,
  }) {
    final state = CashuQuoteState.fromValue(json['state'] as String);
    return CashuQuoteMelt(
      quoteId: json['quote'] as String,
      amount: json['amount'] as int,
      unit: json['unit'] as String,
      state: state,
      expiry: json['expiry'] as int?,
      paid: state == CashuQuoteState.paid,
      paymentPreimage: json['payment_preimage'] as String?,
      change: _parseChange(json['change']),
      feeReserve: (json['fee_reserve'] != null
          ? json['fee_reserve'] as int
          : 0),
      request:
          request ?? (json['request'] != null ? json['request'] as String : ''),
      mintUrl: mintUrl,
    );
  }

  factory CashuQuoteMelt.fromJson(Map<String, dynamic> json) {
    return CashuQuoteMelt(
      quoteId: json['quoteId'] as String,
      amount: json['amount'] as int,
      unit: json['unit'] as String,
      state: CashuQuoteState.fromValue(json['state'] as String),
      expiry: json['expiry'] as int?,
      paid: json['paid'] as bool,
      feeReserve: json['feeReserve'] as int?,
      request: json['request'] as String,
      mintUrl: json['mintUrl'] as String,
      paymentPreimage: json['paymentPreimage'] as String?,
      change: _parseChange(json['change']),
    );
  }

  static List<CashuBlindedSignature> _parseChange(Object? change) => [
    for (final signature in change as List? ?? const [])
      CashuBlindedSignature.fromServerMap(signature as Map),
  ];

  Map<String, Object> toJson() {
    return {
      'quoteId': quoteId,
      'amount': amount,
      'feeReserve': feeReserve ?? 0,
      'paid': paid,
      'expiry': expiry ?? 0,
      'mintUrl': mintUrl,
      'state': state.value,
      'unit': unit,
      'request': request,
      'paymentPreimage': ?paymentPreimage,
      if (change.isNotEmpty)
        'change': change.map((signature) => signature.toJson()).toList(),
    };
  }
}
