import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'lnurl_exception.dart';
import 'lnurl_response.dart';
import 'lnurl_transport.dart';

/// A [LnurlTransport] that sends its requests over HTTPS with [client].
class HttpLnurlTransport implements LnurlTransport {
  final http.Client client;

  /// how long to wait for an answer, even from a [client] that cannot abort a
  /// request. Past it, the [LnurlRequestException] has a [TimeoutException] as
  /// its cause
  final Duration timeout;

  /// the largest answer read, in bytes
  final int maxBytes;

  HttpLnurlTransport(
    this.client, {
    this.timeout = const Duration(seconds: 10),
    this.maxBytes = 1024 * 1024,
  });

  @override
  Future<LnurlResponse> requestLnurlResponse(String lnurl) =>
      _get(lnurl, LnurlResponse.fromJson);

  @override
  Future<Map<String, dynamic>> fetchInvoice(String callbacklink) =>
      _get(callbacklink, (json) => json);

  Future<T> _get<T>(String url, T Function(Map<String, dynamic>) read) async {
    try {
      final response = await _send(_httpsUrl(url));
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

  static Uri _httpsUrl(String link) {
    final url = Uri.parse(link).replace(scheme: 'https');
    // http clients throw an ArgumentError for these
    if (url.host.isEmpty || url.port > 65535) {
      throw FormatException('no valid host and port in the link', link);
    }
    return url;
  }

  Future<http.Response> _send(Uri url) async {
    final abort = Completer<void>();
    final timer = Timer(timeout, abort.complete);
    final request = http.AbortableRequest(
      'GET',
      url,
      abortTrigger: abort.future,
    )..headers['Accept'] = 'application/json';
    try {
      // some clients ignore the abortTrigger, and the timeout holds with them
      return await Future.any([
        client.send(request).then(_read),
        abort.future.then((_) => throw http.RequestAbortedException(url)),
      ]);
    } on http.RequestAbortedException {
      throw TimeoutException(null, timeout);
    } finally {
      timer.cancel();
    }
  }

  Future<http.Response> _read(http.StreamedResponse response) async {
    var length = 0;
    final body = response.stream.map((chunk) {
      length += chunk.length;
      if (length > maxBytes) {
        throw FormatException('larger than $maxBytes bytes');
      }
      return chunk;
    });
    return http.Response.bytes(
      await http.ByteStream(body).toBytes(),
      response.statusCode,
    );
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
