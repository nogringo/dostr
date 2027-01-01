import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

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

  /// The http or https url the blob descriptor of a 2xx gives the blob.
  final String? url;

  /// A 409 to `PUT /<sha256>`: the bytes sent do not hash to the sha256 in
  /// the path (BUD-13).
  final bool hashMismatch;

  /// The server's `Retry-After` header, as it gave it.
  final String? retryAfter;

  /// The methods a 2xx to `OPTIONS` lists in both its `Allow` and
  /// `Access-Control-Allow-Methods` headers (BUD-01), or null when it lacks
  /// either.
  final Set<String>? methods;

  const BlossomAnswer({
    this.statusCode,
    this.reason,
    this.error,
    this.storedAs,
    this.url,
    this.hashMismatch = false,
    this.retryAfter,
    this.methods,
  });

  /// A 2xx that stored the blob sent.
  bool get isSuccess => _is2xx(statusCode) && storedAs == null;

  /// Too large (413), of a type the server does not take (415), stored
  /// under another sha256, or not matching its sha256: the same blob gets
  /// the same answer on every attempt.
  bool get isRefusal =>
      statusCode == 413 ||
      statusCode == 415 ||
      storedAs != null ||
      hashMismatch;

  /// Unauthorized (401), payment required (402) or forbidden (403): an upload
  /// would get the same answer while the account or the server's terms stay
  /// the same.
  bool get isDenial =>
      statusCode == 401 || statusCode == 402 || statusCode == 403;

  /// No answer, or one saying the server takes no request for now: too many
  /// requests (429), or unreachable (502, 503 or 504).
  bool get isUnavailable =>
      statusCode == null ||
      statusCode == 429 ||
      statusCode == 502 ||
      statusCode == 503 ||
      statusCode == 504;

  /// No answer, or one saying the server is busy (429) or broken (5xx but
  /// 501): it tells nothing of the endpoints the server takes.
  bool get isPassing => switch (statusCode) {
    null || 429 => true,
    501 => false,
    final code => code >= 500,
  };

  /// To an upload, an answer that the server did not keep the blob, though it
  /// took it whole and may keep it later: a denial, or any other error but
  /// those of [isUnavailable].
  bool get isUploadDenial => !isSuccess && !isRefusal && !isUnavailable;

  /// Not found (404), method not allowed (405) or not implemented (501): to a
  /// mirror request, the server lacks that endpoint.
  bool get isUnsupported =>
      statusCode == 404 || statusCode == 405 || statusCode == 501;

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

/// The unsigned kind 24242 event authorizing the upload of each blob of
/// [sha256s] to the servers of [domains] (BUD-11).
Nip01Event uploadAuthorization({
  required String pubkey,
  required List<String> sha256s,
  required Set<String> domains,
  required int createdAt,
  required Duration validity,
}) => Nip01Event(
  pubkey: pubkey,
  kind: blossomAuthorizationKind,
  createdAt: createdAt,
  content: sha256s.length == 1
      ? 'Upload blob'
      : 'Upload ${sha256s.length} blobs',
  tags: [
    ['t', 'upload'],
    for (final sha256 in sha256s) ['x', sha256],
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

/// Asks [server] which methods it takes at `/<sha256>` (BUD-01), so that
/// [BlossomAnswer.methods] tells whether it takes `PUT /<sha256>` uploads
/// and `POST /<sha256>` mirrors (BUD-13). Completing [abort] aborts the
/// request.
Future<BlossomAnswer> discover(
  http.Client client,
  BlossomServerUrl server, {
  required String sha256,
  Future<void>? abort,
}) => _answer(
  client,
  http.AbortableRequest(
    'OPTIONS',
    Uri.parse(blobUrl(server, sha256)),
    abortTrigger: abort,
  ),
);

/// Sends the [size] bytes of [body] to [server], at `PUT /<sha256>` when
/// [path] (BUD-13), at `PUT /upload` otherwise (BUD-02), calling
/// [onProgress] with the bytes the client took so far each time it takes a
/// chunk, of [_maxChunk] bytes at most. Completing [abort] aborts the request.
Future<BlossomAnswer> upload(
  http.Client client,
  BlossomServerUrl server, {
  required Stream<List<int>> body,
  required int size,
  required String sha256,
  required String authorization,
  required bool path,
  String? contentType,
  Future<void>? abort,
  void Function(int sent)? onProgress,
}) => _answer(
  client,
  _StreamedPut(
      path ? Uri.parse(blobUrl(server, sha256)) : _uploadEndpoint(server),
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
  checksPath: path,
);

/// Asks [server] to fetch the blob [sha256] from [sources] itself (BUD-13
/// `POST /<sha256>`). Completing [abort] aborts the request.
Future<BlossomAnswer> mirror(
  http.Client client,
  BlossomServerUrl server, {
  required String sha256,
  required List<String> sources,
  required String authorization,
  Future<void>? abort,
}) => _answer(
  client,
  http.AbortableRequest(
      'POST',
      Uri.parse(blobUrl(server, sha256)),
      abortTrigger: abort,
    )
    ..headers.addAll({
      'Authorization': authorization,
      'Content-Type': 'text/plain; charset=utf-8',
    })
    ..body = sources.join('\n'),
  sent: sha256,
);

/// Asks [server] to fetch the blob [sha256] from [source] itself, the way of
/// the servers without BUD-13 (BUD-04 `PUT /mirror`). Completing [abort]
/// aborts the request.
Future<BlossomAnswer> legacyMirror(
  http.Client client,
  BlossomServerUrl server, {
  required String sha256,
  required String source,
  required String authorization,
  Future<void>? abort,
}) => _answer(
  client,
  http.AbortableRequest('PUT', Uri.parse('$server/mirror'), abortTrigger: abort)
    ..headers.addAll({
      'Authorization': authorization,
      'Content-Type': 'application/json',
    })
    ..body = jsonEncode({'url': source}),
  sent: sha256,
);

/// Where [server] serves the blob [sha256] (BUD-01).
String blobUrl(BlossomServerUrl server, String sha256) => '$server/$sha256';

Uri _uploadEndpoint(BlossomServerUrl server) => Uri.parse('$server/upload');

/// The size of the chunks a `File` is read in.
const _maxChunk = 64 * 1024;

Stream<List<int>> _counted(
  Stream<List<int>> body,
  void Function(int sent) onProgress,
) {
  var sent = 0;
  return body.expand(_cut).map((chunk) {
    onProgress(sent += chunk.length);
    return chunk;
  });
}

/// [chunk] in views of [_maxChunk] bytes at most.
Iterable<List<int>> _cut(List<int> chunk) sync* {
  if (chunk.length <= _maxChunk) {
    yield chunk;
    return;
  }
  final bytes = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
  for (var start = 0; start < bytes.length; start += _maxChunk) {
    final end = min(start + _maxChunk, bytes.length);
    yield Uint8List.sublistView(bytes, start, end);
  }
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

/// The answer to [request], which stores the blob [sent] if given: its blob
/// descriptor must then name that blob, or none. With [checksPath], the
/// server checks the bytes against the sha256 in the path (BUD-13).
Future<BlossomAnswer> _answer(
  http.Client client,
  http.BaseRequest request, {
  String? sent,
  bool checksPath = false,
}) async {
  try {
    final response = await http.Response.fromStream(await client.send(request));
    final code = response.statusCode;
    final descriptor = sent != null && _is2xx(code)
        ? _descriptor(response.body)
        : null;
    final stored = descriptor?.sha256;
    return BlossomAnswer(
      statusCode: code,
      reason: response.headers['x-reason'],
      storedAs: stored != null && stored.toLowerCase() != sent ? stored : null,
      url: descriptor?.url,
      hashMismatch: checksPath && code == 409,
      retryAfter: response.headers['retry-after'],
      methods: request.method == 'OPTIONS' ? _methods(response) : null,
    );
  } catch (e) {
    return BlossomAnswer(error: e.toString());
  }
}

/// The wait the `Retry-After` header [retryAfter] asks for at [now], in
/// seconds or as an HTTP date. Null when it is missing or unreadable.
Duration? retryDelay(String? retryAfter, int now) {
  if (retryAfter == null) return null;
  final value = retryAfter.trim();
  if (_digits.hasMatch(value)) {
    return Duration(
      seconds: min(int.tryParse(value) ?? _maxSeconds, _maxSeconds),
    );
  }
  final date = _httpDate.firstMatch(value);
  final month = _months.indexOf(date?[2] ?? '') + 1;
  if (date == null || month == 0) return null;
  final [day, year, hour, minute, second] = [
    for (final group in [1, 3, 4, 5, 6]) int.parse(date[group]!),
  ];
  final at = DateTime.utc(year, month, day, hour, minute, second);
  return Duration(milliseconds: max(0, at.millisecondsSinceEpoch - now));
}

final _digits = RegExp(r'^\d+$');

/// Far beyond any wait the queue keeps, and far from overflowing a Duration.
const _maxSeconds = 0x100000000;

/// The IMF-fixdate form of an HTTP date (RFC 9110), the one senders use.
final _httpDate = RegExp(
  r'^[A-Za-z]{3}, (\d{2}) ([A-Za-z]{3}) (\d{4}) (\d{2}):(\d{2}):(\d{2}) GMT$',
);

final _months = 'Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec'.split(' ');

Set<String>? _methods(http.Response response) {
  final allow = response.headers['allow'];
  final cors = response.headers['access-control-allow-methods'];
  if (!_is2xx(response.statusCode) || allow == null || cors == null) {
    return null;
  }
  Set<String> parse(String list) => {
    for (final method in list.split(','))
      if (method.trim() case final name when name.isNotEmpty)
        name.toUpperCase(),
  };
  return parse(allow).intersection(parse(cors));
}

bool _is2xx(int? code) => code != null && code >= 200 && code < 300;

/// The sha256 and the http or https url the blob descriptor in [body] gives,
/// those it has.
({String? sha256, String? url})? _descriptor(String body) {
  try {
    if (jsonDecode(body) case final Map<String, Object?> descriptor) {
      final (sha256, url) = (descriptor['sha256'], descriptor['url']);
      return (
        sha256: sha256 is String ? sha256 : null,
        url: url is String && _isHttp(Uri.tryParse(url)) ? url : null,
      );
    }
  } on FormatException {
    // Not a descriptor: BUD-02 asks for one, but the 2xx is what counts.
  }
  return null;
}

bool _isHttp(Uri? uri) =>
    uri != null &&
    uri.hasAuthority &&
    (uri.scheme == 'https' || uri.scheme == 'http');
