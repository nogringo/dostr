import 'cashu_blinded_signature.dart';
import 'cashu_quote.dart';

/// A melt quote (NUT-05): what paying [request] with ecash costs, fee reserve
/// included.
class CashuQuoteMelt {
  final String request;
  final String quoteId;
  final int amount;
  final int? feeReserve;

  /// The fees to choose from, for an onchain payment (NUT-30). Such a quote has
  /// no [feeReserve] of its own.
  final List<CashuMeltFeeOption> feeOptions;

  /// the one of [feeOptions] the melt selected
  final int? selectedFeeIndex;

  /// the onchain payment as `txid:vout`, once broadcast
  final String? outpoint;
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
    this.feeOptions = const [],
    this.selectedFeeIndex,
    this.outpoint,
  });

  /// What the proofs have to pay on top of their input fee: [amount] plus the
  /// fee reserve, the one of the option [feeIndex] when there are [feeOptions].
  ///
  /// Throws an [ArgumentError] when [feeIndex] is not one of [feeOptions].
  int total({int? feeIndex}) {
    if (feeOptions.isEmpty && feeIndex == null) {
      return amount + (feeReserve ?? 0);
    }
    final option = feeOptions
        .where((option) => option.index == feeIndex)
        .firstOrNull;
    if (option == null) {
      throw ArgumentError.value(feeIndex, 'feeIndex', 'not a fee option');
    }
    return amount + option.feeReserve;
  }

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
      feeOptions: _parseFeeOptions(json['fee_options']),
      selectedFeeIndex: json['selected_fee_index'] as int?,
      outpoint: json['outpoint'] as String?,
      feeReserve: (json['fee_reserve'] != null
          ? json['fee_reserve'] as int
          : 0),
      request:
          request ?? (json['request'] != null ? json['request'] as String : ''),
      mintUrl: mintUrl,
    );
  }

  factory CashuQuoteMelt.fromJson(Map<String, dynamic> json) {
    final expiry = json['expiry'] as int?;
    return CashuQuoteMelt(
      quoteId: json['quoteId'] as String,
      amount: json['amount'] as int,
      unit: json['unit'] as String,
      state: CashuQuoteState.fromValue(json['state'] as String),
      // ndk_cashu stored 0 for a quote that does not expire
      expiry: expiry == 0 ? null : expiry,
      paid: json['paid'] as bool,
      feeReserve: json['feeReserve'] as int?,
      request: json['request'] as String,
      mintUrl: json['mintUrl'] as String,
      paymentPreimage: json['paymentPreimage'] as String?,
      change: _parseChange(json['change']),
      feeOptions: _parseFeeOptions(json['feeOptions']),
      selectedFeeIndex: json['selectedFeeIndex'] as int?,
      outpoint: json['outpoint'] as String?,
    );
  }

  static List<CashuMeltFeeOption> _parseFeeOptions(Object? options) => [
    for (final option in options as List? ?? const [])
      CashuMeltFeeOption.fromJson(option as Map<String, dynamic>),
  ];

  static List<CashuBlindedSignature> _parseChange(Object? change) => [
    for (final signature in change as List? ?? const [])
      CashuBlindedSignature.fromServerMap(signature as Map),
  ];

  Map<String, Object> toJson() {
    return {
      'quoteId': quoteId,
      'amount': amount,
      'feeReserve': ?feeReserve,
      'paid': paid,
      'expiry': ?expiry,
      'mintUrl': mintUrl,
      'state': state.value,
      'unit': unit,
      'request': request,
      'paymentPreimage': ?paymentPreimage,
      if (feeOptions.isNotEmpty)
        'feeOptions': feeOptions.map((option) => option.toJson()).toList(),
      'selectedFeeIndex': ?selectedFeeIndex,
      'outpoint': ?outpoint,
      if (change.isNotEmpty)
        'change': change.map((signature) => signature.toJson()).toList(),
    };
  }
}

/// A fee that an onchain melt quote can be paid with (NUT-30).
class CashuMeltFeeOption {
  /// what `meltTokens` takes as its `feeIndex`
  final int index;

  /// the most the mint can charge, whose unused part comes back as change
  final int feeReserve;

  /// how many blocks the payment should take to confirm
  final int estimatedBlocks;

  CashuMeltFeeOption({
    required this.index,
    required this.feeReserve,
    required this.estimatedBlocks,
  });

  factory CashuMeltFeeOption.fromJson(Map<String, dynamic> json) =>
      CashuMeltFeeOption(
        index: json['fee_index'] as int,
        feeReserve: json['fee_reserve'] as int,
        estimatedBlocks: json['estimated_blocks'] as int,
      );

  Map<String, Object> toJson() => {
    'fee_index': index,
    'fee_reserve': feeReserve,
    'estimated_blocks': estimatedBlocks,
  };
}
