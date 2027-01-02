import 'dart:async';
import 'dart:convert';

import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// The requests of one attempt, as the servers saw them: those carrying the
/// same authorization, until a server gets it again, since later attempts
/// may reuse it.
typedef FakeAttempt = ({
  List<String> servers,
  String? sha256,
  String? contentType,
  int? contentLength,
  String pubkey,
  String header,
  Map<String, dynamic> authorization,
});

/// A fake Blossom network behind [client].
class FakeBlossom {
  /// `PUT /upload` and `PUT /<sha256>` answers per server. A server without
  /// one is unreachable.
  final Map<String, http.Response Function()> responders = {};

  /// `OPTIONS /<sha256>` answers per server, 404 when absent.
  final Map<String, http.Response Function()> optionsResponders = {};

  /// The servers that answer `PUT /<sha256>` with 405, as a server without
  /// BUD-13 would.
  final Set<String> withoutPathUpload = {};

  /// The servers that read only the first `x` tag of an authorization, and
  /// answer 401 to the other blobs it covers.
  final Set<String> readingOneTag = {};

  /// The clock the servers check the `expiration` of an authorization with,
  /// answering 401 once it passed. They check none without it.
  int Function()? now;

  /// `OPTIONS` requests, in order.
  final List<http.Request> options = [];

  /// `HEAD /upload` answers per server, 200 when absent.
  final Map<String, http.Response Function()> checkResponders = {};

  /// BUD-13 `POST /<sha256>` answers per server, 404 when absent.
  final Map<String, http.Response Function()> mirrorResponders = {};

  /// BUD-04 `PUT /mirror` answers per server, 404 when absent.
  final Map<String, http.Response Function()> legacyMirrorResponders = {};

  /// Mirror requests, both kinds, in order.
  final List<http.Request> mirrors = [];

  /// Thrown by every `HEAD /upload` until cleared.
  Object? checkError;

  /// Awaited before a `PUT /upload` to that server is answered.
  Future<void> Function(String server)? beforeUpload;

  /// Awaited before an `OPTIONS /<sha256>` to that server is answered.
  Future<void> Function(String server)? beforeOptions;

  /// Awaited before a `HEAD /upload` to that server is answered.
  Future<void> Function(String server)? beforeCheck;

  /// Requests aborted before they were answered, in order.
  final List<http.Request> aborted = [];

  final List<http.Request> _uploads = [];
  final List<http.Request> _checks = [];

  /// Honors `abortTrigger` the way `IOClient` and `BrowserClient` do.
  late final http.Client client = MockClient.streaming((base, body) async {
    final request = http.Request(base.method, base.url)
      ..headers.addAll(base.headers)
      ..bodyBytes = await body.toBytes();
    final answer = Completer<http.Response>();
    if (base case http.Abortable(:final abortTrigger?)) {
      unawaited(
        abortTrigger.whenComplete(() {
          if (answer.isCompleted) return;
          aborted.add(request);
          answer.completeError(http.RequestAbortedException(base.url));
        }),
      );
    }
    _answer(request).then(
      (response) {
        if (!answer.isCompleted) answer.complete(response);
      },
      onError: (Object error, StackTrace stack) {
        if (!answer.isCompleted) answer.completeError(error, stack);
      },
    );
    final response = await answer.future;
    return http.StreamedResponse(
      http.ByteStream.fromBytes(response.bodyBytes),
      response.statusCode,
      headers: response.headers,
    );
  });

  Future<http.Response> _answer(http.Request request) async {
    final server = request.url.origin;
    if (request.method == 'OPTIONS') {
      options.add(request);
      await beforeOptions?.call(server);
      return optionsResponders[server]?.call() ?? http.Response('', 404);
    }
    if (request.method == 'POST' || request.url.path == '/mirror') {
      mirrors.add(request);
      if (_isExpired(request)) return http.Response('', 401);
      final responders = request.method == 'POST'
          ? mirrorResponders
          : legacyMirrorResponders;
      return responders[server]?.call() ?? http.Response('', 404);
    }
    if (request.method == 'HEAD') {
      _checks.add(request);
      await beforeCheck?.call(server);
      if (_isExpired(request) || _readsAnotherTag(server, request)) {
        return http.Response('', 401);
      }
      if (checkError != null) throw checkError!;
      return checkResponders[server]?.call() ?? http.Response('', 200);
    }
    _uploads.add(request);
    if (request.url.path != '/upload' && withoutPathUpload.contains(server)) {
      return http.Response('', 405);
    }
    if (_isExpired(request)) return http.Response('', 401);
    await beforeUpload?.call(server);
    if (_readsAnotherTag(server, request)) return http.Response('', 401);
    final responder = responders[server];
    if (responder == null) throw http.ClientException('unreachable');
    return responder();
  }

  bool _isExpired(http.Request request) {
    final now = this.now;
    if (now == null) return false;
    final expiration = (decodeAuthorization(request)['tags'] as List)
        .firstWhere((tag) => (tag as List).first == 'expiration')[1];
    return int.parse(expiration as String) * 1000 <= now();
  }

  bool _readsAnotherTag(String server, http.Request request) =>
      readingOneTag.contains(server) &&
      (decodeAuthorization(request)['tags'] as List).firstWhere(
            (tag) => (tag as List).first == 'x',
          )[1] !=
          request.headers['x-sha-256'];

  /// `PUT /upload` and `PUT /<sha256>` requests, in order.
  List<http.Request> get uploads => List.unmodifiable(_uploads);

  /// Upload attempts, in order.
  List<FakeAttempt> get calls => _attempts(_uploads);

  /// BUD-06 check attempts, in order.
  List<FakeAttempt> get checkCalls => _attempts(_checks);

  void ackAll(List<String> servers) {
    for (final s in servers) {
      responders[s] = () => http.Response('{}', 201);
    }
  }

  /// Has [servers] advertise [methods] at `OPTIONS /<sha256>`, in both the
  /// headers BUD-01 asks for.
  void advertise(List<String> servers, String methods) {
    for (final s in servers) {
      optionsResponders[s] = () => http.Response(
        '',
        204,
        headers: {'allow': methods, 'access-control-allow-methods': methods},
      );
    }
  }

  /// Has [servers] take every BUD-13 mirror request.
  void mirrorAll(List<String> servers) {
    for (final s in servers) {
      mirrorResponders[s] = () => http.Response('{}', 201);
    }
  }

  void fail(String server, {String error = 'connection refused'}) {
    responders[server] = () => throw http.ClientException(error);
  }

  void answer(
    String server,
    int statusCode, {
    String? reason,
    Map<String, String> headers = const {},
  }) => responders[server] = () =>
      http.Response('', statusCode, headers: {'x-reason': ?reason, ...headers});

  void answerCheck(String server, int statusCode, {String? reason}) =>
      checkResponders[server] = () => _status(statusCode, reason);

  static http.Response _status(int statusCode, String? reason) =>
      http.Response('', statusCode, headers: {'x-reason': ?reason});

  /// Groups [requests] by authorization and blob, since an authorization
  /// may cover the blobs of several records.
  List<FakeAttempt> _attempts(List<http.Request> requests) {
    final groups = <List<http.Request>>[];
    final latest = <String, List<http.Request>>{};
    for (final request in requests) {
      final id =
          '${decodeAuthorization(request)['id']}|${request.headers['x-sha-256']}';
      final group = latest[id];
      if (group == null || group.any((r) => r.url == request.url)) {
        groups.add(latest[id] = [request]);
      } else {
        group.add(request);
      }
    }
    return [
      for (final group in groups)
        _attempt(group, decodeAuthorization(group.first)),
    ];
  }

  FakeAttempt _attempt(
    List<http.Request> group,
    Map<String, dynamic> authorization,
  ) {
    final first = group.first;
    final isCheck = first.method == 'HEAD';
    return (
      servers: [
        for (final r in group)
          r.url.toString().replaceFirst(RegExp(r'/(upload|[0-9a-f]{64})$'), ''),
      ],
      sha256: first.headers['x-sha-256'],
      contentType: isCheck
          ? first.headers['x-content-type']
          : first.headers['content-type'],
      contentLength: isCheck
          ? int.tryParse(first.headers['x-content-length'] ?? '')
          : first.bodyBytes.length,
      pubkey: authorization['pubkey'] as String,
      header: first.headers['authorization']!,
      authorization: authorization,
    );
  }
}

/// The kind 24242 event in [request]'s `Authorization: Nostr` header.
Map<String, dynamic> decodeAuthorization(http.BaseRequest request) {
  final token = request.headers['authorization']!.substring('Nostr '.length);
  return jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(token))))
      as Map<String, dynamic>;
}

/// Answers server list lookups from a table, `unavailable` when absent.
class FakeServerLists {
  final Map<String, UrlListLookup> answers = {};
  final List<String> calls = [];
  Completer<void>? gate;

  void set(String pubkey, UrlListKind kind, UrlListLookup answer) =>
      answers['${kind.name}|$pubkey'] = answer;

  void servers(String pubkey, List<String> urls) =>
      set(pubkey, UrlListKind.blossom, UrlListLookup.found(urls));

  UrlListFn get fn => (pubkey, kind) async {
    final id = '${kind.name}|$pubkey';
    calls.add(id);
    await gate?.future;
    return answers[id] ?? const UrlListLookup.unavailable('offline');
  };
}
