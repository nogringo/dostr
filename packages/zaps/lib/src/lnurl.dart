import 'dart:convert';

import 'bech32.dart';
import 'bolt11.dart';
import 'invoice_response.dart';
import 'lnurl_exception.dart';
import 'lnurl_response.dart';
import 'lnurl_transport.dart';
import 'logger.dart';
import 'sendable_amount.dart';
import 'zap_request.dart';

/// Talks to LNURL-pay servers (LUD-06) through a [LnurlTransport].
///
/// A link is the url of such a server, and a lnurl its bech32 form (LUD-01),
/// which [encodeLink] gives. Links and callbacks are asked over https, whatever
/// their scheme, except an onion service, which is asked over http unless its
/// link says https.
class Lnurl {
  final LnurlTransport _transport;

  Lnurl({required LnurlTransport transport}) : _transport = transport;

  /// The LNURL-pay link of the lightning address [lud16] (LUD-16):
  /// `name@domain.com` is `https://domain.com/.well-known/lnurlp/name`, with
  /// `http` for an onion domain.
  ///
  /// Case and surrounding spaces do not count. Null when [lud16] is not a
  /// lightning address: the name holds only `a-z0-9-_.+`, as LUD-16 allows, and
  /// the domain is a host name with at least one dot.
  static String? linkFromLud16(String lud16) {
    final match = _lightningAddress.firstMatch(lud16.trim().toLowerCase());
    if (match == null) return null;
    final domain = match[2]!;
    final scheme = _isOnion(domain) ? 'http' : 'https';
    return '$scheme://$domain/.well-known/lnurlp/${match[1]}';
  }

  static final _lightningAddress = RegExp(
    r'^([a-z0-9._+-]+)@'
    r'([a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+)$',
  );

  static bool _isOnion(String host) => host.endsWith('.onion');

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
      _ask(link, LnurlResponse.fromJson);

  /// The invoice of [amountSats] that the callback of [lnurlResponse] issues.
  ///
  /// It carries [zapRequest] when the server supports zaps, see
  /// [InvoiceResponse.isZap], and [comment], cut to the length the server
  /// takes, when the server takes comments.
  ///
  /// Throws an [ArgumentError] when [zapRequest] is not signed or asks for
  /// another amount, and a [LnurlException] when there is no invoice to pay:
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
    if (zapRequest?.getFirstTag('amount') case final requested?
        when int.tryParse(requested) != amountMsats) {
      throw ArgumentError.value(
        zapRequest,
        'zapRequest',
        'must be for $amountMsats msats',
      );
    }
    requireSendable(amountMsats, lnurlResponse);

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

    final nostrPubkey = lnurlResponse.supportsZaps && zapRequest != null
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

    final invoice = await _ask(
      callback,
      (json) => switch (json['pr']) {
        final String pr => pr,
        _ => throw const FormatException('no invoice in the answer'),
      },
    );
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

  /// What [read] makes of the answer of the server at [link].
  Future<T> _ask<T>(String link, T Function(Map<String, dynamic>) read) async {
    try {
      final (:statusCode, :body) = await _transport.get(_urlOf(link));
      final json = _jsonOf(body);
      if (json case {'status': 'ERROR'}) {
        throw LnurlRefusedException(switch (json['reason']) {
          final String reason => reason,
          _ => '',
        });
      }
      try {
        return read(json ?? (throw const FormatException('not a JSON object')));
      } on FormatException catch (e) {
        // LUD-01 gives the status no meaning, so it only explains a failure
        if (statusCode >= 200 && statusCode < 300) rethrow;
        throw FormatException('status $statusCode, ${e.message}');
      }
    } on LnurlException {
      rethrow;
    } on Exception catch (e) {
      throw LnurlRequestException(Uri.tryParse(link)?.host ?? '', e);
    }
  }

  static Map<String, dynamic>? _jsonOf(String body) {
    try {
      return switch (jsonDecode(body)) {
        final Map<String, dynamic> json => json,
        _ => null,
      };
    } on FormatException {
      return null;
    }
  }

  static Uri _urlOf(String link) {
    final given = Uri.parse(link);
    final url = given.replace(
      scheme: _isOnion(given.host) && !given.isScheme('https')
          ? 'http'
          : 'https',
    );
    // http clients throw an ArgumentError for these
    if (url.host.isEmpty || url.port > 65535) {
      throw FormatException('no valid host and port in the link', link);
    }
    return url;
  }

  /// The first [length] UTF-16 units of [text], one less rather than half a
  /// surrogate pair.
  static String _cut(String text, int length) {
    if (text.length <= length) return text;
    final splitsPair = text.codeUnitAt(length - 1) & 0xfc00 == 0xd800;
    return text.substring(0, splitsPair ? length - 1 : length);
  }
}
