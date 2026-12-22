import 'dart:convert';

import 'package:http/http.dart' as http;

import 'lnurl_exception.dart';
import 'lnurl_response.dart';
import 'lnurl_transport.dart';

/// A [LnurlTransport] that sends its requests over HTTPS with [client].
class HttpLnurlTransport implements LnurlTransport {
  final http.Client client;

  HttpLnurlTransport(this.client);

  @override
  Future<LnurlResponse> requestLnurlResponse(String lnurl) =>
      _get(lnurl, LnurlResponse.fromJson);

  @override
  Future<Map<String, dynamic>> fetchInvoice(String callbacklink) =>
      _get(callbacklink, (json) => json);

  Future<T> _get<T>(String url, T Function(Map<String, dynamic>) read) async {
    try {
      final response = await client.get(
        Uri.parse(url).replace(scheme: 'https'),
        headers: const {'Accept': 'application/json'},
      );
      final json = _jsonOf(response);
      // servers send this with a 200 as well as with an error status
      if (json case {'status': 'ERROR'}) {
        throw LnurlRefusedException(switch (json['reason']) {
          final String reason => reason,
          _ => '',
        });
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw http.ClientException('status ${response.statusCode}');
      }
      if (json == null) throw const FormatException('not a JSON object');
      return read(json);
    } on LnurlException {
      rethrow;
    } on Exception catch (e) {
      throw LnurlRequestException(Uri.tryParse(url)?.host ?? '', e);
    }
  }

  static Map<String, dynamic>? _jsonOf(http.Response response) {
    try {
      return switch (jsonDecode(utf8.decode(response.bodyBytes))) {
        final Map<String, dynamic> json => json,
        _ => null,
      };
    } on FormatException {
      return null;
    }
  }
}
