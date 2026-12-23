/// Nostr zaps (NIP-57): zap requests, LNURL-pay invoices, zap receipts and
/// zap splits.
///
/// ```dart
/// final lnurl = Lnurl(transport: HttpLnurlTransport(http.Client()));
///
/// final invoice = await Zaps(lnurl: lnurl).fetchInvoice(
///   lud16Link: Lnurl.linkFromLud16('name@domain.com')!,
///   amountSats: 21,
///   signer: signer,
///   pubkey: pubkey,
///   relays: relays,
/// );
///
/// final receipts =
///     await ZapReceipts(
///           query: query,
///           subscribe: subscribe,
///           eventVerifier: const Bip340EventVerifier(),
///         )
///         .fetchZappedReceipts(pubkey: pubkey, nostrPubkey: nostrPubkey)
///         .toList();
/// ```
library;

export 'src/bolt11.dart';
export 'src/http_lnurl_transport.dart';
export 'src/invoice_response.dart';
export 'src/lnurl.dart';
export 'src/lnurl_exception.dart';
export 'src/lnurl_response.dart';
export 'src/lnurl_transport.dart';
export 'src/zap_receipt.dart';
export 'src/zap_receipts.dart';
export 'src/zap_recipient.dart';
export 'src/zap_request.dart';
export 'src/zap_split.dart';
export 'src/zaps.dart';
