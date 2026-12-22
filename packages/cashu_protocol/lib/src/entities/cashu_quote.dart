import '../cashu_keypair.dart';

/// A mint quote (NUT-04): the [request] to pay before the mint signs ecash.
///
/// Some requests can be paid several times, such as an onchain address (NUT-30).
/// Their quote can be minted from again after each payment, up to [amountPaid]
/// minus [amountIssued], so it goes from issued back to paid.
class CashuQuote {
  final String quoteId;
  final String request;

  /// What to pay, or null when the payer chooses: an onchain address (NUT-30) or
  /// a BOLT12 offer without an amount (NUT-25).
  final int? amount;

  final String unit;
  final CashuQuoteState state;

  /// The key that signs the mint request (NUT-20), or null when the quote was
  /// fetched by its id: the mint only knows its [pubkey].
  final CashuKeypair? quoteKey;

  /// The derivation counter of [quoteKey]. Null when the quote was fetched by
  /// its id, or when the key was not derived from the seed, which then cannot
  /// recover it.
  final int? quoteKeyCounter;

  /// The public key that the mint says it locked the quote to, or null when it
  /// says none.
  final String? pubkey;

  /// Unix timestamp in seconds until which [request] can be paid, or null when
  /// it does not expire.
  final int? expiry;

  /// What was paid for this quote so far, or null when the mint does not say.
  final int? amountPaid;

  /// What the mint issued for this quote so far, or null when it does not say.
  final int? amountIssued;

  /// Unix timestamp in seconds of the last change of the quote, or null when the
  /// mint does not say. An answer with a lower one than the quote you stored is
  /// stale: do not replace the quote with it (NUT-04).
  final int? updatedAt;

  final String mintUrl;

  CashuQuote({
    required this.quoteId,
    required this.request,
    this.amount,
    required this.unit,
    required this.state,
    this.expiry,
    required this.mintUrl,
    this.quoteKey,
    this.quoteKeyCounter,
    this.pubkey,
    this.amountPaid,
    this.amountIssued,
    this.updatedAt,
  });

  factory CashuQuote.fromServerMap({
    required Map<String, dynamic> map,
    required String mintUrl,
    CashuKeypair? quoteKey,
    int? quoteKeyCounter,
  }) {
    return CashuQuote(
      quoteId: map['quote'] as String,
      request: map['request'] as String,
      amount: map['amount'] as int?,
      unit: map['unit'] as String,
      state: CashuQuoteState.fromMintQuote(map),
      expiry: map['expiry'] as int?,
      amountPaid: map['amount_paid'] as int?,
      amountIssued: map['amount_issued'] as int?,
      updatedAt: map['updated_at'] as int?,
      mintUrl: mintUrl,
      quoteKey: quoteKey,
      quoteKeyCounter: quoteKeyCounter,
      pubkey: map['pubkey'] as String?,
    );
  }

  factory CashuQuote.fromJson(Map<String, dynamic> json) {
    final quoteKey = json['quoteKey'] as Map<String, dynamic>?;
    final quoteKeyCounter = json['quoteKeyCounter'] as int?;
    return CashuQuote(
      quoteId: json['quoteId'] as String,
      request: json['request'] as String,
      amount: json['amount'] as int?,
      unit: json['unit'] as String,
      state: CashuQuoteState.fromValue(json['state'] as String),
      expiry: json['expiry'] as int?,
      amountPaid: json['amountPaid'] as int?,
      amountIssued: json['amountIssued'] as int?,
      updatedAt: json['updatedAt'] as int?,
      mintUrl: json['mintUrl'] as String,
      quoteKey: quoteKey == null ? null : CashuKeypair.fromJson(quoteKey),
      // ndk_cashu stored -1 for a key that is not from the seed
      quoteKeyCounter: quoteKeyCounter == -1 ? null : quoteKeyCounter,
      pubkey: json['pubkey'] as String?,
    );
  }

  Map<String, Object> toJson() {
    return {
      'quoteId': quoteId,
      'request': request,
      'amount': ?amount,
      'unit': unit,
      'state': state.value,
      'expiry': ?expiry,
      'amountPaid': ?amountPaid,
      'amountIssued': ?amountIssued,
      'updatedAt': ?updatedAt,
      'mintUrl': mintUrl,
      'quoteKey': ?quoteKey?.toJson(),
      'quoteKeyCounter': ?quoteKeyCounter,
      'pubkey': ?pubkey,
    };
  }

  CashuQuote copyWith({
    CashuQuoteState? state,
    CashuKeypair? quoteKey,
    int? quoteKeyCounter,
    int? amountPaid,
    int? amountIssued,
    int? updatedAt,
  }) {
    return CashuQuote(
      quoteId: quoteId,
      request: request,
      amount: amount,
      unit: unit,
      state: state ?? this.state,
      expiry: expiry,
      amountPaid: amountPaid ?? this.amountPaid,
      amountIssued: amountIssued ?? this.amountIssued,
      updatedAt: updatedAt ?? this.updatedAt,
      mintUrl: mintUrl,
      quoteKey: quoteKey ?? this.quoteKey,
      quoteKeyCounter: quoteKeyCounter ?? this.quoteKeyCounter,
      pubkey: pubkey,
    );
  }
}

/// Whether a mint or melt quote is unpaid, pending or paid, and for a mint
/// quote whether everything paid was issued.
enum CashuQuoteState {
  unpaid('UNPAID'),

  pending('PENDING'),

  paid('PAID'),

  issued('ISSUED');

  final String value;

  const CashuQuoteState(this.value);

  /// The state of a mint quote as the mint returns it. `amount_paid` and
  /// `amount_issued` replace `state`, which is deprecated (NUT-23).
  factory CashuQuoteState.fromMintQuote(Map<String, dynamic> map) {
    final paid = map['amount_paid'] as int?;
    final issued = map['amount_issued'] as int?;
    if (paid == null || issued == null) {
      return CashuQuoteState.fromValue(map['state'] as String);
    }
    if (paid == 0) return CashuQuoteState.unpaid;
    return issued < paid ? CashuQuoteState.paid : CashuQuoteState.issued;
  }

  /// Throws a [FormatException] on a state that is not one of the NUTs.
  factory CashuQuoteState.fromValue(String value) {
    return CashuQuoteState.values.firstWhere(
      (t) => t.value == value,
      orElse: () => throw FormatException('Unknown quote state', value),
    );
  }
}
