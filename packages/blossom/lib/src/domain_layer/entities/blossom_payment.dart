import 'package:dostr_blossom_url/dostr_blossom_url.dart';

/// What a server asks to be paid before it serves a request [BUD-07].
class BlossomPaymentRequest {
  final BlossomServerUrl serverUrl;

  /// the HTTP method of the request the server wants paid, such as `PUT`
  final String method;

  /// the url of that request
  final Uri url;

  /// the NUT-24 payment request of the `X-Cashu` header, null when the server
  /// does not take Cashu
  final String? cashu;

  /// the BOLT-11 invoice of the `X-Lightning` header, null when the server
  /// does not take Lightning
  final String? lightning;

  /// the server's `X-Reason` header, to show the user but never to branch on
  final String? reason;

  const BlossomPaymentRequest({
    required this.serverUrl,
    required this.method,
    required this.url,
    this.cashu,
    this.lightning,
    this.reason,
  });
}

/// The proof of a payment, which the request is sent again with [BUD-07].
class BlossomPayment {
  /// the header the server asked with, which carries the proof back
  final String header;

  final String proof;

  /// paid with Cashu: [token] is a serialized `cashuB` token [NUT-24]
  const BlossomPayment.cashu(String token) : header = 'X-Cashu', proof = token;

  /// paid with Lightning: [preimage] is the preimage of the invoice
  const BlossomPayment.lightning(String preimage)
    : header = 'X-Lightning',
      proof = preimage;
}

/// Pays what [request] asks and gives the proof, or null to leave the request
/// refused.
typedef BlossomPaymentHandler =
    Future<BlossomPayment?> Function(BlossomPaymentRequest request);
