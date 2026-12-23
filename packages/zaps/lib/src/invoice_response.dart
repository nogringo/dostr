/// An invoice that a LNURL-pay server issued.
final class InvoiceResponse {
  /// the BOLT11 invoice to pay, whose amount is [amountSats]
  final String invoice;

  /// the amount asked for, in sats
  final int amountSats;

  /// The pubkey that the server says signs the zap receipt once [invoice] is
  /// paid. Null when the server got no zap request: paying the invoice
  /// publishes no receipt.
  final String? nostrPubkey;

  const InvoiceResponse({
    required this.invoice,
    required this.amountSats,
    this.nostrPubkey,
  });

  /// Whether the server says it supports zaps and got the zap request.
  ///
  /// The description hash of [invoice] is not compared to the zap request, so
  /// the receipt may never come.
  bool get isZap => nostrPubkey != null;
}
