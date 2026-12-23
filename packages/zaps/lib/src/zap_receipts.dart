import 'dart:async';

import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:rxdart/rxdart.dart';

import 'lnurl_response.dart';
import 'zap_receipt.dart';
import 'zap_recipient.dart';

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

/// Reads the NIP-57 zap receipts of a recipient, or of many events.
class ZapReceipts {
  final ZapReceiptEventsQuery? _query;
  final ZapReceiptEventsSubscribe? _subscribe;
  final EventVerifier _eventVerifier;

  /// [query] answers [fetchZappedReceipts] and [fetchZappedReceiptsOfEvents],
  /// and [subscribe] [subscribeToZapReceipts]. Leave out the one the app does
  /// not need: its methods throw an [UnsupportedError]. Both may give an event
  /// several times.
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
      pubkeys: [pubkey],
      nostrPubkeys: [nostrPubkey],
      eventIds: eventId != null ? [eventId] : null,
      addressableIds: addressableId != null ? [addressableId] : null,
      since: since,
      until: until,
      limit: limit,
    );
    return _validReceipts(
      query(filter, timeout: timeout),
      filter: filter,
      recipientOf: _onlyRecipient(
        ZapRecipient(
          pubkey: pubkey,
          nostrPubkey: nostrPubkey,
          lnurl: recipientLnurl,
        ),
        eventId: eventId,
        addressableId: addressableId,
      ),
    );
  }

  /// The valid receipts of the zaps on many events, asked for in one request,
  /// as they arrive, one per zap request. The stream ends once the relays are
  /// done or [timeout] runs out.
  ///
  /// [recipients] gives, by event id, who the event is to zap: its author, or
  /// each of its splits. Only the zaps to them come out, and only with a receipt
  /// that their own LNURL server signed: anyone could otherwise add zaps to the
  /// events of others by zapping themselves. An event without recipients is not
  /// asked for, and nothing is when none has any.
  ///
  /// [since], [until] and [limit] are the ones of [fetchZappedReceipts]: [limit]
  /// counts the receipts of all the events together.
  Stream<ZapReceipt> fetchZappedReceiptsOfEvents({
    required Map<String, List<ZapRecipient>> recipients,
    int? since,
    int? until,
    int? limit,
    Duration timeout = const Duration(seconds: 10),
  }) {
    final query =
        _query ??
        (throw UnsupportedError('fetchZappedReceiptsOfEvents needs a query'));
    final all = recipients.values.expand((recipients) => recipients);
    final filter = _receiptsFilter(
      pubkeys: {for (final recipient in all) recipient.pubkey}.toList(),
      nostrPubkeys: {
        for (final recipient in all) recipient.nostrPubkey,
      }.toList(),
      eventIds: [
        for (final MapEntry(key: eventId, value: recipients)
            in recipients.entries)
          if (recipients.isNotEmpty) eventId,
      ],
      since: since,
      until: until,
      limit: limit,
    );
    if (filter.matchesNothing) return const Stream.empty();
    return _validReceipts(
      query(filter, timeout: timeout),
      filter: filter,
      recipientOf: (receipt) => recipients[receipt.eventId]
          ?.where(
            (recipient) =>
                recipient.pubkey == receipt.recipient &&
                recipient.nostrPubkey == receipt.pubkey,
          )
          .firstOrNull,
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
      pubkeys: [pubkey],
      nostrPubkeys: [nostrPubkey],
      eventIds: eventId != null ? [eventId] : null,
      addressableIds: addressableId != null ? [addressableId] : null,
      since: since,
      limit: limit,
    );
    final subscription = subscribe(filter);
    return (
      receipts: _validReceipts(
        subscription.events,
        filter: filter,
        recipientOf: _onlyRecipient(
          ZapRecipient(
            pubkey: pubkey,
            nostrPubkey: nostrPubkey,
            lnurl: recipientLnurl,
          ),
          eventId: eventId,
          addressableId: addressableId,
        ),
      ),
      close: subscription.close,
    );
  }

  static Filter _receiptsFilter({
    required List<String> pubkeys,
    required List<String> nostrPubkeys,
    List<String>? eventIds,
    List<String>? addressableIds,
    int? since,
    int? until,
    int? limit,
  }) => Filter(
    kinds: [ZapReceipt.kKind],
    authors: nostrPubkeys,
    eTags: eventIds,
    aTags: addressableIds,
    pTags: pubkeys,
    since: since,
    until: until,
    limit: limit,
  );

  static ZapRecipient? Function(ZapReceipt) _onlyRecipient(
    ZapRecipient recipient, {
    required String? eventId,
    required String? addressableId,
  }) =>
      (receipt) =>
          receipt.recipient == recipient.pubkey &&
              (eventId == null || receipt.eventId == eventId) &&
              (addressableId == null || receipt.addressableId == addressableId)
          ? recipient
          : null;

  /// The valid receipts among [events], one per zap request. [recipientOf]
  /// gives who a receipt had to zap, or null for one that was not asked for: a
  /// [filter] matches any p, e or a tag, and a receipt reads the first one.
  Stream<ZapReceipt> _validReceipts(
    Stream<Nip01Event> events, {
    required Filter filter,
    required ZapRecipient? Function(ZapReceipt receipt) recipientOf,
  }) => events
      .where(filter.matches)
      .distinctUnique()
      .map(ZapReceipt.fromEvent)
      .asyncExpand((receipt) async* {
        final recipient = recipientOf(receipt);
        if (recipient == null) return;
        final verified = await receipt.verify(
          eventVerifier: _eventVerifier,
          nostrPubkey: recipient.nostrPubkey,
          recipientLnurl: recipient.lnurl,
        );
        if (verified) yield receipt;
      })
      // after the checks, so that an invalid receipt does not hide a valid one
      .distinctUnique(
        equals: (a, b) => a.zapRequest?.id == b.zapRequest?.id,
        hashCode: (receipt) => receipt.zapRequest?.id.hashCode ?? 0,
      );
}
