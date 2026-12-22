/// An invoice that a LNURL-pay server issued.
final class InvoiceResponse {
  /// the BOLT11 invoice to pay, whose amount is [amountSats]
  final String invoice;

  /// the amount asked for, in sats
  final int amountSats;

  /// The pubkey that signs the zap receipt once [invoice] is paid. Null when
  /// the invoice carries no zap request: paying it publishes no receipt.
  final String? nostrPubkey;

  const InvoiceResponse({
    required this.invoice,
    required this.amountSats,
    this.nostrPubkey,
  });

  /// Whether [invoice] carries a zap request.
  bool get isZap => nostrPubkey != null;
}
