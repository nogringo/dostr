import 'dart:async';

import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:rxdart/rxdart.dart';

import 'lnurl_response.dart';
import 'zap_receipt.dart';

/// The events relays hold for [filter], as they arrive, each with a verified
/// signature, as `RelayReqs` of `dostr_core` gives them. The stream ends once
/// the relays are done or [timeout] runs out.
typedef ZapReceiptEventsQuery =
    Stream<Nip01Event> Function(Filter filter, {required Duration timeout});

/// A live subscription: the [events] it receives, each with a verified
/// signature, and [close] to end it.
typedef ZapReceiptEventsSubscription = ({
  Stream<Nip01Event> events,
  Future<void> Function() close,
});

/// Opens a live subscription to [filter].
typedef ZapReceiptEventsSubscribe =
    ZapReceiptEventsSubscription Function(Filter filter);

/// A live subscription to zap receipts: the valid [receipts] it receives, and
/// [close] to end it.
typedef ZapReceiptsSubscription = ({
  Stream<ZapReceipt> receipts,
  Future<void> Function() close,
});

/// Reads the NIP-57 zap receipts of a recipient.
class ZapReceipts {
  final ZapReceiptEventsQuery? _query;
  final ZapReceiptEventsSubscribe? _subscribe;
  final EventVerifier _eventVerifier;

  /// [query] answers [fetchZappedReceipts] and [subscribe]
  /// [subscribeToZapReceipts]. Leave out the one the app does not need: its
  /// method throws an [UnsupportedError]. Both may give an event several times.
  /// [eventVerifier] checks that the sender of a zap signed the zap request its
  /// receipt carries.
  ZapReceipts({
    ZapReceiptEventsQuery? query,
    ZapReceiptEventsSubscribe? subscribe,
    required EventVerifier eventVerifier,
  }) : _query = query,
       _subscribe = subscribe,
       _eventVerifier = eventVerifier;

  /// The valid receipts of the zaps to [pubkey], as they arrive, one per zap
  /// request: a server could otherwise make many zaps out of the one its sender
  /// signed. The stream ends once the relays are done or [timeout] runs out.
  ///
  /// [nostrPubkey] is the `nostrPubkey` of the recipient's LNURL server, from
  /// its [LnurlResponse]. Only receipts it signed are asked for, and only
  /// those that pass [ZapReceipt.verify] with it and [recipientLnurl] come out.
  /// Receipts from a server the recipient left are not valid anymore.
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
    final query =
        _query ?? (throw UnsupportedError('fetchZappedReceipts needs a query'));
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
      query(filter, timeout: timeout),
      filter: filter,
      pubkey: pubkey,
      nostrPubkey: nostrPubkey,
      recipientLnurl: recipientLnurl,
      eventId: eventId,
      addressableId: addressableId,
    );
  }

  /// The valid receipts of the zaps to [pubkey], as [fetchZappedReceipts] picks
  /// them, until the subscription is closed: the ones the relays hold, then each
  /// new one as it arrives.
  ///
  /// [since] leaves out the zaps paid before it, in Unix seconds, by the clock of
  /// the LNURL server: leave it a margin. [limit] is the most receipts each relay
  /// returns of the ones it holds, the newest ones.
  /// Without either, each relay returns all it holds, up to its own cap.
  ZapReceiptsSubscription subscribeToZapReceipts({
    required String pubkey,
    required String nostrPubkey,
    String? recipientLnurl,
    String? eventId,
    String? addressableId,
    int? since,
    int? limit,
  }) {
    final subscribe =
        _subscribe ??
        (throw UnsupportedError('subscribeToZapReceipts needs a subscribe'));
    final filter = _receiptsFilter(
      pubkey: pubkey,
      nostrPubkey: nostrPubkey,
      eventId: eventId,
      addressableId: addressableId,
      since: since,
      limit: limit,
    );
    final subscription = subscribe(filter);
    return (
      receipts: _validReceipts(
        subscription.events,
        filter: filter,
        pubkey: pubkey,
        nostrPubkey: nostrPubkey,
        recipientLnurl: recipientLnurl,
        eventId: eventId,
        addressableId: addressableId,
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
    required String pubkey,
    required String nostrPubkey,
    required String? recipientLnurl,
    required String? eventId,
    required String? addressableId,
  }) => events
      .where(filter.matches)
      .distinctUnique()
      .map(ZapReceipt.fromEvent)
      // a filter matches any p, e or a tag, and a receipt reads the first one
      .where(
        (receipt) =>
            receipt.recipient == pubkey &&
            (eventId == null || receipt.eventId == eventId) &&
            (addressableId == null || receipt.addressableId == addressableId),
      )
      .asyncExpand((receipt) async* {
        final verified = await receipt.verify(
          eventVerifier: _eventVerifier,
          nostrPubkey: nostrPubkey,
          recipientLnurl: recipientLnurl,
        );
        if (verified) yield receipt;
      })
      // after the checks, so that an invalid receipt does not hide a valid one
      .distinctUnique(
        equals: (a, b) => a.zapRequest?.id == b.zapRequest?.id,
        hashCode: (receipt) => receipt.zapRequest?.id.hashCode ?? 0,
      );
}
