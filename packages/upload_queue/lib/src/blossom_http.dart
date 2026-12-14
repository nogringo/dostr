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

  /// The sha256 of the blob descriptor of a 2xx, when it names another blob
  /// than the one sent: the server altered the blob before storing it.
  final String? storedAs;

  const BlossomAnswer({
    this.statusCode,
    this.reason,
    this.error,
    this.storedAs,
  });

  /// A 2xx that stored the blob sent.
  bool get isSuccess => _is2xx(statusCode) && storedAs == null;

  /// Too large (413), of a type the server does not take (415), or stored
  /// under another sha256: the same blob gets the same answer on every
  /// attempt.
  bool get isRefusal =>
      statusCode == 413 || statusCode == 415 || storedAs != null;

  /// Unauthorized (401), payment required (402) or forbidden (403): an upload
  /// would get the same answer while the account or the server's terms stay
  /// the same.
  bool get isDenial =>
      statusCode == 401 || statusCode == 402 || statusCode == 403;

  /// No answer, or one saying the server cannot be reached for now (502, 503
  /// or 504).
  bool get isUnreachable =>
      statusCode == null ||
      statusCode == 502 ||
      statusCode == 503 ||
      statusCode == 504;

  @override
  String toString() => switch (statusCode) {
    null => error ?? 'no answer',
    final code when storedAs != null => 'HTTP $code: stored as $storedAs',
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

/// Sends the [size] bytes of [body] to [server] (BUD-02), calling
/// [onProgress] with the bytes the client took so far each time it takes a
/// chunk. Completing [abort] aborts the request.
Future<BlossomAnswer> upload(
  http.Client client,
  BlossomServerUrl server, {
  required Stream<List<int>> body,
  required int size,
  required String sha256,
  required String authorization,
  String? contentType,
  Future<void>? abort,
  void Function(int sent)? onProgress,
}) => _answer(
  client,
  _StreamedPut(
      _uploadEndpoint(server),
      onProgress == null ? body : _counted(body, onProgress),
      abortTrigger: abort,
    )
    ..contentLength = size
    ..headers.addAll({
      'Authorization': authorization,
      'X-SHA-256': sha256,
      'Content-Type': ?contentType,
    }),
  sent: sha256,
);

Uri _uploadEndpoint(BlossomServerUrl server) => Uri.parse('$server/upload');

Stream<List<int>> _counted(
  Stream<List<int>> body,
  void Function(int sent) onProgress,
) {
  var sent = 0;
  return body.map((chunk) {
    onProgress(sent += chunk.length);
    return chunk;
  });
}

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

/// The answer to [request], which uploads the blob [sent] if given: its
/// blob descriptor must then name that blob, or none.
Future<BlossomAnswer> _answer(
  http.Client client,
  http.BaseRequest request, {
  String? sent,
}) async {
  try {
    final response = await http.Response.fromStream(await client.send(request));
    final code = response.statusCode;
    return BlossomAnswer(
      statusCode: code,
      reason: response.headers['x-reason'],
      storedAs: sent != null && _is2xx(code)
          ? _otherSha256(response.body, sent)
          : null,
    );
  } catch (e) {
    return BlossomAnswer(error: e.toString());
  }
}

bool _is2xx(int? code) => code != null && code >= 200 && code < 300;

/// The sha256 the blob descriptor in [body] names, when it is not [sent].
String? _otherSha256(String body, String sent) {
  try {
    if (jsonDecode(body) case {
      'sha256': final String stored,
    } when stored.toLowerCase() != sent) {
      return stored;
    }
  } on FormatException {
    // Not a descriptor: BUD-02 asks for one, but the 2xx is what counts.
  }
  return null;
}
