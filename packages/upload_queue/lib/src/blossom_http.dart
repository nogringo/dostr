import 'dart:convert';

import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:http/http.dart' as http;

/// Kind of the event a Blossom request authorizes itself with (BUD-11).
const blossomAuthorizationKind = 24242;

/// A server's answer to one Blossom request, or why none came back.
class BlossomAnswer {
  /// HTTP status, or null when no answer came back: see [error].
  final int? statusCode;

  /// The server's `X-Reason` header, to show but never to branch on.
  final String? reason;

  /// Why no answer came back.
  final String? error;

  const BlossomAnswer({this.statusCode, this.reason, this.error});

  bool get isSuccess {
    final code = statusCode;
    return code != null && code >= 200 && code < 300;
  }

  /// Too large (413), or of a type the server does not take (415): the same
  /// blob gets the same answer on every attempt.
  bool get isRefusal => statusCode == 413 || statusCode == 415;

  @override
  String toString() => switch (statusCode) {
    null => error ?? 'no answer',
    final code when reason == null => 'HTTP $code',
    final code => 'HTTP $code: $reason',
  };
}

/// The domains of [servers], which an authorization is scoped to.
Set<String> serverDomains(Iterable<BlossomServerUrl> servers) => {
  for (final s in servers) Uri.parse(s).host,
};

/// The unsigned kind 24242 event authorizing an upload of [sha256] to the
/// servers of [domains] (BUD-11).
Nip01Event uploadAuthorization({
  required String pubkey,
  required String sha256,
  required Set<String> domains,
  required int createdAt,
  required Duration validity,
}) => Nip01Event(
  pubkey: pubkey,
  kind: blossomAuthorizationKind,
  createdAt: createdAt,
  content: 'Upload blob',
  tags: [
    ['t', 'upload'],
    ['x', sha256],
    ['expiration', '${createdAt + validity.inSeconds}'],
    for (final domain in domains) ['server', domain],
  ],
);

/// The `Authorization` header carrying [event], in base64url without padding
/// (BUD-11).
String authorizationHeader(Nip01Event event) {
  final token = base64Url.encode(utf8.encode(event.toJsonString()));
  return 'Nostr ${token.replaceAll('=', '')}';
}

/// Asks [server] whether it would accept the blob, before sending it
/// (BUD-06). Completing [abort] aborts the request.
Future<BlossomAnswer> checkUpload(
  http.Client client,
  BlossomServerUrl server, {
  required String sha256,
  required int size,
  required String authorization,
  String? contentType,
  Future<void>? abort,
}) => _answer(
  client,
  http.AbortableRequest('HEAD', _uploadEndpoint(server), abortTrigger: abort)
    ..headers.addAll({
      'Authorization': authorization,
      'X-SHA-256': sha256,
      'X-Content-Length': '$size',
      'X-Content-Type': ?contentType,
    }),
);

/// Sends the [size] bytes of [body] to [server] (BUD-02). Completing [abort]
/// aborts the request.
Future<BlossomAnswer> upload(
  http.Client client,
  BlossomServerUrl server, {
  required Stream<List<int>> body,
  required int size,
  required String sha256,
  required String authorization,
  String? contentType,
  Future<void>? abort,
}) => _answer(
  client,
  _StreamedPut(_uploadEndpoint(server), body, abortTrigger: abort)
    ..contentLength = size
    ..headers.addAll({
      'Authorization': authorization,
      'X-SHA-256': sha256,
      'Content-Type': ?contentType,
    }),
);

Uri _uploadEndpoint(BlossomServerUrl server) => Uri.parse('$server/upload');

/// A PUT that listens to its body only once the client sends it, unlike
/// `http.StreamedRequest`, whose sink must be fed beforehand.
class _StreamedPut extends http.BaseRequest with http.Abortable {
  _StreamedPut(Uri url, this._body, {this.abortTrigger}) : super('PUT', url);

  final Stream<List<int>> _body;

  @override
  final Future<void>? abortTrigger;

  @override
  http.ByteStream finalize() {
    super.finalize();
    return http.ByteStream(_body);
  }
}

Future<BlossomAnswer> _answer(
  http.Client client,
  http.BaseRequest request,
) async {
  try {
    final response = await http.Response.fromStream(await client.send(request));
    return BlossomAnswer(
      statusCode: response.statusCode,
      reason: response.headers['x-reason'],
    );
  } catch (e) {
    return BlossomAnswer(error: e.toString());
  }
}
