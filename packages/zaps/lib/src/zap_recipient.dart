import 'lnurl.dart';
import 'lnurl_response.dart';
import 'zap_receipt.dart';

/// Who an event is to zap, and the LNURL server that signs the receipts of
/// these zaps.
final class ZapRecipient {
  /// the author of the event, or one of its splits
  final String pubkey;

  /// the [LnurlResponse.nostrPubkey] of the LNURL server of [pubkey]
  final String nostrPubkey;

  /// The link of [pubkey] in bech32, as [Lnurl.encodeLink] gives it, or its
  /// lightning address. When given, [ZapReceipt.isValid] compares it to the
  /// `lnurl` of the zap request.
  final String? lnurl;

  const ZapRecipient({
    required this.pubkey,
    required this.nostrPubkey,
    this.lnurl,
  });

  @override
  String toString() =>
      'ZapRecipient(pubkey: $pubkey, nostrPubkey: $nostrPubkey, lnurl: $lnurl)';
}
