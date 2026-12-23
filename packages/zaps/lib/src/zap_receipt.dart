import 'dart:convert';

import 'package:dostr_nip01/dostr_nip01.dart';

import 'bolt11.dart';
import 'same_lnurl.dart';
import 'zap_request.dart';

/// A NIP-57 zap receipt: the event of kind [kKind] that the recipient's LNURL
/// server publishes once the invoice of a zap request is paid.
///
/// Anyone can publish one, see [isValid].
final class ZapReceipt {
  static const kKind = 9735;

  /// the id of the receipt event
  final String id;

  /// the LNURL server that signed the receipt
  final String pubkey;

  /// when the invoice was paid, in seconds since the epoch
  final int paidAt;

  /// the paid invoice, from the `bolt11` tag
  final String? bolt11;

  /// The amount of [bolt11], in millisats. Without an `amount` tag in
  /// [zapRequest], only the server vouches for it.
  final int? amountMsats;

  /// the preimage of [bolt11], which proves nothing (NIP-57)
  final String? preimage;

  /// the pubkey of the recipient, from the `p` tag
  final String? recipient;

  /// the zapped event, from the `e` tag
  final String? eventId;

  /// the `kind:pubkey:d` coordinate of the zapped event, from the `a` tag
  final String? addressableId;

  /// the zap request the invoice was for, from the `description` tag
  final ZapRequest? zapRequest;

  const ZapReceipt._({
    required this.id,
    required this.pubkey,
    required this.paidAt,
    required this.bolt11,
    required this.amountMsats,
    required this.preimage,
    required this.recipient,
    required this.eventId,
    required this.addressableId,
    required this.zapRequest,
  });

  /// The receipt [event] holds, whatever its tags.
  ///
  /// Throws an [ArgumentError] when [event] is not of kind [kKind].
  factory ZapReceipt.fromEvent(Nip01Event event) {
    if (event.kind != kKind) {
      throw ArgumentError.value(
        event.kind,
        'event.kind',
        'is not a zap receipt ($kKind)',
      );
    }
    final bolt11 = event.getFirstTag('bolt11');
    return ZapReceipt._(
      id: event.id,
      pubkey: event.pubkey,
      paidAt: event.createdAt,
      bolt11: bolt11,
      amountMsats: bolt11 == null ? null : bolt11AmountMsats(bolt11),
      preimage: event.getFirstTag('preimage'),
      recipient: event.getFirstTag('p'),
      eventId: event.getFirstTag('e'),
      addressableId: event.getFirstTag('a'),
      zapRequest: _zapRequestOf(event.getFirstTag('description')),
    );
  }

  /// [amountMsats] in sats, rounded
  int? get amountSats => switch (amountMsats) {
    final int msats => (msats / 1000).round(),
    null => null,
  };

  /// The pubkey of the sender, from [zapRequest]. Only the signature of
  /// [zapRequest] proves it, which [verify] checks and [isValid] does not.
  String? get sender => zapRequest?.pubkey;

  /// the sender's message, the content of [zapRequest]
  String? get comment => zapRequest?.content;

  /// the `lnurl` tag of [zapRequest]
  String? get lnurl => zapRequest?.getFirstTag('lnurl');

  /// The value of the `anon` tag that some clients add to the [zapRequest] of
  /// an anonymous zap, empty when the tag has none. Null without this tag,
  /// which NIP-57 does not define.
  String? get anon => zapRequest?.tags
      .where((tag) => tag.isNotEmpty && tag[0] == 'anon')
      .map((tag) => tag.length > 1 ? tag[1] : '')
      .firstOrNull;

  /// Whether the receipt passes the checks of NIP-57 (appendix F) for a
  /// recipient whose LNURL server signs with [nostrPubkey]:
  /// - [nostrPubkey] signed it, and it names the recipient of [zapRequest].
  /// - Its [eventId] and [addressableId], when it has them, are the ones of
  ///   [zapRequest].
  /// - [bolt11] has an amount, the `amount` of [zapRequest] when it has one.
  /// - The `lnurl` of [zapRequest] holds the link of [recipientLnurl], when
  ///   both are there. Either may be a lightning address, which some clients
  ///   write instead of the bech32 of NIP-57.
  ///
  /// It checks no signature: [verify] checks the one of [zapRequest], and the
  /// one of the receipt is left to the caller. A valid receipt proves that the
  /// server says the invoice was paid, not that it was.
  bool isValid({required String nostrPubkey, String? recipientLnurl}) {
    final zapRequest = this.zapRequest;
    if (pubkey != nostrPubkey || zapRequest == null || amountMsats == null) {
      return false;
    }
    if (recipient == null || zapRequest.getFirstTag('p') != recipient) {
      return false;
    }
    if (eventId != null && zapRequest.getFirstTag('e') != eventId) return false;
    if (addressableId != null && zapRequest.getFirstTag('a') != addressableId) {
      return false;
    }
    if (zapRequest.getFirstTag('amount') case final String amount
        when int.tryParse(amount) != amountMsats) {
      return false;
    }
    if ((lnurl, recipientLnurl) case (
      final String requested,
      final String expected,
    ) when !isSameLnurl(requested, expected)) {
      return false;
    }
    return true;
  }

  /// Whether the receipt passes [isValid] and [sender] signed [zapRequest],
  /// which [eventVerifier] checks. The signature of the receipt itself is left
  /// to the caller.
  Future<bool> verify({
    required EventVerifier eventVerifier,
    required String nostrPubkey,
    String? recipientLnurl,
  }) async =>
      isValid(nostrPubkey: nostrPubkey, recipientLnurl: recipientLnurl) &&
      await eventVerifier.verify(zapRequest!);

  static ZapRequest? _zapRequestOf(String? description) {
    if (description == null) return null;
    try {
      return switch (Nip01Event.tryFromJson(jsonDecode(description))) {
        final Nip01Event event when event.kind == ZapRequest.kZapRequestKind =>
          ZapRequest.nip01Event(event: event),
        _ => null,
      };
    } on FormatException {
      return null;
    }
  }

  @override
  String toString() =>
      'ZapReceipt(id: $id, pubkey: $pubkey, paidAt: $paidAt, amountMsats: $amountMsats, recipient: $recipient, eventId: $eventId, addressableId: $addressableId, sender: $sender, comment: $comment)';
}
