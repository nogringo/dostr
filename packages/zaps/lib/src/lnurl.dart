import 'dart:convert';

import 'bech32.dart';
import 'bolt11.dart';
import 'invoice_response.dart';
import 'lnurl_exception.dart';
import 'lnurl_response.dart';
import 'lnurl_transport.dart';
import 'logger.dart';
import 'zap_request.dart';

/// Talks to LNURL-pay servers (LUD-06) through [LnurlTransport].
class Lnurl {
  final LnurlTransport _transport;

  Lnurl({required LnurlTransport transport}) : _transport = transport;

  /// The LNURL-pay link of the lightning address [lud16] (LUD-16):
  /// `name@domain.com` is `https://domain.com/.well-known/lnurlp/name`.
  /// Null when [lud16] has no `@`.
  static String? getLud16LinkFromLud16(String lud16) {
    final parts = lud16.split('@');
    if (parts.length < 2) {
      return null;
    }
    return 'https://${parts[1]}/.well-known/lnurlp/${parts[0]}';
  }

  /// [link] as NIP-57 wants it in the `lnurl` tag of a zap request: in bech32
  /// with the prefix `lnurl` (LUD-01).
  static String encodeLink(String link) =>
      encodeBech32('lnurl', utf8.encode(link));

  /// What the LNURL-pay server at [link] answers.
  ///
  /// Throws a [LnurlRefusedException] when it answers with an error, and a
  /// [LnurlRequestException] when it cannot be reached or does not answer as a
  /// LNURL-pay server.
  Future<LnurlResponse> getLnurlResponse(String link) =>
      _transport.requestLnurlResponse(link);

  /// The invoice of [amountSats] that the callback of [lnurlResponse] issues.
  ///
  /// It carries [zapRequest] when the server supports zaps, see
  /// [InvoiceResponse.isZap], and [comment], cut to the length the server
  /// takes, when the server takes comments.
  ///
  /// Throws an [ArgumentError] when [zapRequest] is not signed, and a
  /// [LnurlException] when there is no invoice to pay:
  /// - [LnurlAmountOutOfRangeException] when the server does not take
  ///   [amountSats].
  /// - [LnurlRefusedException] when it answers with an error.
  /// - [LnurlInvoiceAmountException] when its invoice has another amount.
  /// - [LnurlRequestException] when it cannot be reached or gives no invoice.
  Future<InvoiceResponse> fetchInvoice({
    required LnurlResponse lnurlResponse,
    required int amountSats,
    ZapRequest? zapRequest,
    String? comment,
  }) async {
    if (zapRequest != null && (zapRequest.sig ?? '').isEmpty) {
      throw ArgumentError.value(zapRequest, 'zapRequest', 'must be signed');
    }
    final amountMsats = amountSats * 1000;
    final LnurlResponse(:minSendable, :maxSendable) = lnurlResponse;
    if ((minSendable != null && amountMsats < minSendable) ||
        (maxSendable != null && amountMsats > maxSendable)) {
      throw LnurlAmountOutOfRangeException(
        amountMsats,
        minSendable: minSendable,
        maxSendable: maxSendable,
      );
    }

    var callback = lnurlResponse.callback;
    callback += callback.contains('?') ? '&' : '?';
    callback += 'amount=$amountMsats';

    final commentAllowed = lnurlResponse.commentAllowed;
    if (comment != null &&
        comment.trim().isNotEmpty &&
        commentAllowed != null &&
        commentAllowed > 0) {
      callback +=
          '&comment=${Uri.encodeQueryComponent(_cut(comment, commentAllowed))}';
    }

    final nostrPubkey = lnurlResponse.allowsNostr && zapRequest != null
        ? lnurlResponse.nostrPubkey
        : null;
    if (nostrPubkey != null) {
      callback +=
          '&nostr=${Uri.encodeQueryComponent(zapRequest!.toJsonString())}';
      if (zapRequest.getFirstTag('lnurl') case final lnurl?) {
        callback += '&lnurl=${Uri.encodeQueryComponent(lnurl)}';
      }
    }

    logger.fine(() => 'getInvoice callback $callback');

    final response = await _transport.fetchInvoice(callback);
    final invoice = response['pr'];
    if (invoice is! String) {
      throw LnurlRequestException(
        Uri.tryParse(callback)?.host ?? '',
        const FormatException('no invoice in the answer'),
      );
    }
    final actualMsats = bolt11AmountMsats(invoice);
    if (actualMsats != amountMsats) {
      throw LnurlInvoiceAmountException(
        expectedMsats: amountMsats,
        actualMsats: actualMsats,
      );
    }
    return InvoiceResponse(
      invoice: invoice,
      amountSats: amountSats,
      nostrPubkey: nostrPubkey,
    );
  }

  /// The first [length] UTF-16 units of [text], one less rather than half a
  /// surrogate pair.
  static String _cut(String text, int length) {
    if (text.length <= length) return text;
    final splitsPair = text.codeUnitAt(length - 1) & 0xfc00 == 0xd800;
    return text.substring(0, splitsPair ? length - 1 : length);
  }
}
