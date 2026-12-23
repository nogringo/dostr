import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'lnurl_transport.dart';

/// A [LnurlTransport] that sends its requests with [client].
class HttpLnurlTransport implements LnurlTransport {
  final http.Client client;

  /// how long to wait for an answer, even from a [client] that cannot abort a
  /// request. Past it, [get] throws a [TimeoutException]
  final Duration timeout;

  /// the largest answer read, in bytes
  final int maxBytes;

  HttpLnurlTransport(
    this.client, {
    this.timeout = const Duration(seconds: 10),
    this.maxBytes = 1024 * 1024,
  });

  @override
  Future<({int statusCode, String body})> get(Uri url) async {
    final response = await _send(url);
    return (
      statusCode: response.statusCode,
      body: utf8.decode(response.bodyBytes, allowMalformed: true),
    );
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
}
