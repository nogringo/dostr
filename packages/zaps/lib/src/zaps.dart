import 'dart:async';

import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:dostr_relay_url/dostr_relay_url.dart';
import 'package:dostr_signer/dostr_signer.dart';

import 'invoice_response.dart';
import 'lnurl.dart';
import 'lnurl_exception.dart';
import 'lnurl_response.dart';
import 'zap_receipt.dart';
import 'zap_request.dart';

/// The events relays hold for [filter], as they arrive, each with a verified
/// signature, as `RelayReqs` of `dostr_core` gives them. The stream ends once
/// the relays are done or [timeout] runs out.
typedef ZapsQuery =
    Stream<Nip01Event> Function(Filter filter, {required Duration timeout});

/// A live subscription: the [events] it receives, each with a verified
/// signature, and [close] to end it.
typedef ZapsSubscription = ({
  Stream<Nip01Event> events,
  Future<void> Function() close,
});

/// Opens a live subscription to [filter].
typedef ZapsSubscribe = ZapsSubscription Function(Filter filter);

/// A live subscription to zap receipts: the valid [receipts] it receives, and
/// [close] to end it.
typedef ZapReceiptsSubscription = ({
  Stream<ZapReceipt> receipts,
  Future<void> Function() close,
});

/// NIP-57 zaps: zap requests, the invoices that carry them, and the zap
/// receipts of a recipient.
class Zaps {
  final ZapsQuery _query;
  final ZapsSubscribe _subscribe;
  final Lnurl _lnurl;
  final EventVerifier _eventVerifier;

  /// [query] answers [fetchZappedReceipts], [subscribe]
  /// [subscribeToZapReceipts] and [lnurl] the invoices. [eventVerifier] checks
  /// that the sender of a zap signed the zap request its receipt carries.
  Zaps({
    required ZapsQuery query,
    required ZapsSubscribe subscribe,
    required Lnurl lnurl,
    required EventVerifier eventVerifier,
  }) : _query = query,
       _subscribe = subscribe,
       _lnurl = lnurl,
       _eventVerifier = eventVerifier;

  /// The invoice of [amountSats] that the LNURL-pay server at [lud16Link]
  /// issues.
  ///
  /// It carries [zapRequest] when the server supports zaps, and is a plain
  /// invoice otherwise: [InvoiceResponse.isZap] tells which. It carries
  /// [comment] when the server takes comments.
  ///
  /// Throws an [ArgumentError] when [zapRequest] is not signed or asks for
  /// another amount, and a [LnurlException] when there is no invoice to pay, as
  /// [Lnurl.fetchInvoice] and [Lnurl.getLnurlResponse] do.
  Future<InvoiceResponse> fetchInvoice({
    required String lud16Link,
    required int amountSats,
    ZapRequest? zapRequest,
    String? comment,
  }) async => _lnurl.fetchInvoice(
    lnurlResponse: await _lnurl.getLnurlResponse(lud16Link),
    amountSats: amountSats,
    zapRequest: zapRequest,
    comment: comment,
  );

  /// A zap request of [amountSats] to [pubkey], signed by [signer], that asks
  /// the recipient's LNURL server to publish its receipt to [relays].
  ///
  /// [lud16Link] is the link the invoice will be asked to, for the `lnurl` tag
  /// that NIP-57 recommends. [eventId] or [addressableId] zaps an event rather
  /// than a profile, and [eventKind] is the kind of that event. [comment] is the sender's message, and [pollOption] votes in a zap poll.
  /// Throws an [ArgumentError] when [amountSats] is negative.
  Future<ZapRequest> createZapRequest({
    required int amountSats,
    required NostrSigner signer,
    required String pubkey,
    String? lud16Link,
    String? eventId,
    String? addressableId,
    int? eventKind,
    String? comment,
    required Iterable<RelayUrl> relays,
    String? pollOption,
  }) async {
    if (amountSats < 0) {
      throw ArgumentError.value(
        amountSats,
        'amountSats',
        'must not be negative',
      );
    }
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
        if (pollOption != null) ['poll_option', pollOption],
      ],
      content: comment ?? '',
    );
    return ZapRequest.nip01Event(event: await signer.sign(zapRequest));
  }

  /// The valid receipts of the zaps to [pubkey], as they arrive. The stream
  /// ends once the relays are done or [timeout] runs out.
  ///
  /// [nostrPubkey] is the `nostrPubkey` of the recipient's LNURL server, from
  /// its [LnurlResponse]. Only receipts it signed are asked for, and only
  /// those that pass [ZapReceipt.isValid] with it and [recipientLnurl], and
  /// whose zap request is signed by its sender, come out. Receipts from a
  /// server the recipient left are not valid anymore.
  ///
  /// Pass [eventId] or [addressableId] for the zaps of one event.
  ///
  /// [since] and [until] bound [ZapReceipt.paidAt], in Unix seconds, both
  /// included. [limit] is the most receipts each relay returns, the newest
  /// ones, before the invalid ones are dropped.
  Stream<ZapReceipt> fetchZappedReceipts({
    required String pubkey,
    required String nostrPubkey,
    String? recipientLnurl,
    String? eventId,
    String? addressableId,
    int? since,
    int? until,
    int? limit,
    Duration timeout = const Duration(seconds: 10),
  }) {
    final filter = _receiptsFilter(
      pubkey: pubkey,
      nostrPubkey: nostrPubkey,
      eventId: eventId,
      addressableId: addressableId,
      since: since,
      until: until,
      limit: limit,
    );
    return _validReceipts(
      _query(filter, timeout: timeout),
      filter: filter,
      nostrPubkey: nostrPubkey,
      recipientLnurl: recipientLnurl,
    );
  }

  /// The valid receipts of the zaps to [pubkey] that arrive until the
  /// subscription is closed, as [fetchZappedReceipts] picks them.
  ZapReceiptsSubscription subscribeToZapReceipts({
    required String pubkey,
    required String nostrPubkey,
    String? recipientLnurl,
    String? eventId,
    String? addressableId,
  }) {
    final filter = _receiptsFilter(
      pubkey: pubkey,
      nostrPubkey: nostrPubkey,
      eventId: eventId,
      addressableId: addressableId,
    );
    final subscription = _subscribe(filter);
    return (
      receipts: _validReceipts(
        subscription.events,
        filter: filter,
        nostrPubkey: nostrPubkey,
        recipientLnurl: recipientLnurl,
      ),
      close: subscription.close,
    );
  }

  static Filter _receiptsFilter({
    required String pubkey,
    required String nostrPubkey,
    required String? eventId,
    required String? addressableId,
    int? since,
    int? until,
    int? limit,
  }) => Filter(
    kinds: [ZapReceipt.kKind],
    authors: [nostrPubkey],
    eTags: eventId != null ? [eventId] : null,
    aTags: addressableId != null ? [addressableId] : null,
    pTags: [pubkey],
    since: since,
    until: until,
    limit: limit,
  );

  Stream<ZapReceipt> _validReceipts(
    Stream<Nip01Event> events, {
    required Filter filter,
    required String nostrPubkey,
    required String? recipientLnurl,
  }) => events
      .where(filter.matches)
      .map(ZapReceipt.fromEvent)
      .where(
        (receipt) => receipt.isValid(
          nostrPubkey: nostrPubkey,
          recipientLnurl: recipientLnurl,
        ),
      )
      .asyncExpand((receipt) async* {
        if (await _eventVerifier.verify(receipt.zapRequest!)) yield receipt;
      });
}
