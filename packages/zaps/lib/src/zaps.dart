import 'package:dostr_relay_url/dostr_relay_url.dart';
import 'package:dostr_signer/dostr_signer.dart';

import 'invoice_response.dart';
import 'lnurl.dart';
import 'lnurl_exception.dart';
import 'lnurl_response.dart';
import 'sendable_amount.dart';
import 'zap_request.dart';

/// Sends NIP-57 zaps: signs the zap requests and fetches the invoices that
/// carry them. Paying the invoice is up to the wallet.
class Zaps {
  final Lnurl _lnurl;

  /// [lnurl] reaches the LNURL servers of the recipients.
  Zaps({required Lnurl lnurl}) : _lnurl = lnurl;

  /// The invoice to pay to zap [amountSats] to [pubkey], whose LNURL-pay server
  /// is at [lud16Link].
  ///
  /// When the server supports zaps, the invoice carries a zap request that
  /// [signer] signs, see [createZapRequest] for its parameters. Otherwise
  /// [signer] is not asked and the invoice is a plain one:
  /// [InvoiceResponse.isZap] tells which. [comment] also goes to a server that
  /// takes comments (LUD-12), cut to the length it takes.
  ///
  /// The server is asked for its limits before [signer] is asked to sign, unless
  /// [lnurlResponse] gives them: what [Lnurl.getLnurlResponse] returned for
  /// [lud16Link], when the app has it already.
  /// Throws an [ArgumentError] when [amountSats] is negative or [relays] is
  /// empty, and a [LnurlException] when there is no invoice to pay, as
  /// [Lnurl.getLnurlResponse] and [Lnurl.fetchInvoice] do. What [signer] throws
  /// goes through.
  Future<InvoiceResponse> fetchInvoice({
    required String lud16Link,
    required int amountSats,
    required NostrSigner signer,
    required String pubkey,
    required Iterable<RelayUrl> relays,
    String? eventId,
    String? addressableId,
    int? eventKind,
    String? comment,
    LnurlResponse? lnurlResponse,
  }) async {
    RangeError.checkNotNegative(amountSats, 'amountSats');
    _requireRelays(relays);
    final server = lnurlResponse ?? await _lnurl.getLnurlResponse(lud16Link);
    requireSendable(amountSats * 1000, server);
    return _lnurl.fetchInvoice(
      lnurlResponse: server,
      amountSats: amountSats,
      zapRequest: server.supportsZaps
          ? await createZapRequest(
              amountSats: amountSats,
              signer: signer,
              pubkey: pubkey,
              lud16Link: lud16Link,
              eventId: eventId,
              addressableId: addressableId,
              eventKind: eventKind,
              comment: comment,
              relays: relays,
            )
          : null,
      comment: comment,
    );
  }

  /// A zap request of [amountSats] to [pubkey], signed by [signer], that asks
  /// the recipient's LNURL server to publish its receipt to [relays].
  ///
  /// [fetchInvoice] makes its own. This one is for [Lnurl.fetchInvoice].
  ///
  /// [lud16Link] is the link the invoice will be asked to, for the `lnurl` tag
  /// that NIP-57 recommends. [eventId] or [addressableId] zaps an event rather
  /// than a profile, and [eventKind] is the kind of that event. [comment] is
  /// the sender's message.
  /// Throws an [ArgumentError] when [amountSats] is negative or [relays] is
  /// empty: the server would have nowhere to publish the receipt.
  static Future<ZapRequest> createZapRequest({
    required int amountSats,
    required NostrSigner signer,
    required String pubkey,
    required Iterable<RelayUrl> relays,
    String? lud16Link,
    String? eventId,
    String? addressableId,
    int? eventKind,
    String? comment,
  }) async {
    RangeError.checkNotNegative(amountSats, 'amountSats');
    _requireRelays(relays);
    final zapRequest = ZapRequest(
      pubkey: signer.publicKey,
      tags: [
        ['relays', ...relays],
        ['amount', '${amountSats * 1000}'],
        if (lud16Link != null) ['lnurl', Lnurl.encodeLink(lud16Link)],
        ['p', pubkey],
        if (eventId != null) ['e', eventId],
        if (addressableId != null) ['a', addressableId],
        if (eventKind != null) ['k', '$eventKind'],
      ],
      content: comment ?? '',
    );
    return ZapRequest.nip01Event(event: await signer.sign(zapRequest));
  }

  static void _requireRelays(Iterable<RelayUrl> relays) {
    if (relays.isEmpty) {
      throw ArgumentError.value(relays, 'relays', 'must not be empty');
    }
  }
}
