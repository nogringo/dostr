import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart';
import 'package:shelf_router/shelf_router.dart';

/// One request the server received, so a test can assert on what was sent
/// rather than only on what came back.
class MockBlossomRequest {
  final String method;
  final String path;
  final bool hasAuth;

  /// id of the decoded kind 24242 event, null when no readable one was sent
  final String? authEventId;

  /// value of the auth event's `t` tag
  final String? authType;
  final String? authPubkey;

  /// value of the auth event's `expiration` tag, as a unix timestamp
  final int? authExpiration;

  /// value of the auth event's first `x` tag
  final String? authX;

  /// values of the auth event's `server` tags
  final List<String> authServers;

  MockBlossomRequest({
    required this.method,
    required this.path,
    required this.hasAuth,
    this.authEventId,
    this.authType,
    this.authPubkey,
    this.authExpiration,
    this.authX,
    this.authServers = const [],
  });

  @override
  String toString() =>
      'MockBlossomRequest($method $path, auth: $hasAuth, type: $authType)';
}

class MockBlossomServer {
  // In-memory storage for blobs
  final Map<String, _BlobEntry> _blobs = {};
  final int port;
  final int uploadStatusCode;
  final int mirrorStatusCode;
  final int deleteStatusCode;

  /// demand an authorization on GET and HEAD too, which a public blossom
  /// server does not. Mutable so a test can seed a blob and only then start
  /// refusing.
  bool requireAuthForReads;

  /// status a refusal answers with. BUD-11 says 401, some servers say 403
  final int authRefusalStatus;

  /// advertise `accept-ranges` so [getBlobStream] takes its chunked path
  /// instead of falling back to a whole-blob download
  final bool supportRangeRequests;

  /// how long each response is held back, to make concurrent requests really
  /// overlap
  final Duration? responseDelay;

  /// when set, a whole-blob GET sends the first half of the blob and the rest
  /// only once this completes, so a test can tell a streamed body from a
  /// buffered one whatever the socket coalesces
  Future<void>? blobTailRelease;

  /// largest blob `/upload` takes, in bytes, null for no limit
  final int? maxUploadSize;

  /// take uploads on `PUT /<sha256>` and say so to `OPTIONS /<sha256>`
  /// [BUD-13]. Without it the server is one from before BUD-13, which knows
  /// `/upload` and `/mirror` alone.
  final bool pathUploads;

  /// with [pathUploads], take mirrors on `POST /<sha256>` too
  final bool pathMirrors;

  /// every request the server received, oldest first, less the OPTIONS a
  /// client asks what the server supports with, which [discoveries] counts
  final List<MockBlossomRequest> requests = [];

  /// how many OPTIONS requests the server received
  int discoveries = 0;

  /// every kind 1984 event `/report` received, oldest first
  final List<Map<String, dynamic>> reports = [];

  HttpServer? _server;

  /// report kind
  static const int kReport = 1984;

  /// what `/media` appends to a blob, standing for an optimisation
  static const mediaSuffix = ' (optimised)';

  MockBlossomServer({
    this.port = 3000,
    this.uploadStatusCode = 200,
    this.mirrorStatusCode = 200,
    this.deleteStatusCode = 200,
    this.requireAuthForReads = false,
    this.authRefusalStatus = 403,
    this.supportRangeRequests = false,
    this.responseDelay,
    this.maxUploadSize,
    this.pathUploads = false,
    this.pathMirrors = true,
  });

  /// forget every recorded request
  void clearRequests() => requests.clear();

  /// how many recorded requests match, any null narrowing being ignored
  int countRequests({String? method, String? path, bool? hasAuth}) => requests
      .where((r) => method == null || r.method == method)
      .where((r) => path == null || r.path == path)
      .where((r) => hasAuth == null || r.hasAuth == hasAuth)
      .length;

  /// distinct auth events the client signed, which tells a test whether one
  /// operation signed once or once per server
  Set<String> get signedEventIds =>
      requests.map((r) => r.authEventId).nonNulls.toSet();

  /// the event of an `Authorization` header, null unless it is base64url
  /// without padding [BUD-11]
  Map<String, dynamic>? _decodeAuthEvent(String? header) {
    if (header == null) return null;
    try {
      final token = header.split(' ')[1];
      if (token.contains(RegExp('[+/=]'))) return null;
      return json.decode(
        utf8.decode(base64Url.decode(base64Url.normalize(token))),
      );
    } catch (_) {
      return null;
    }
  }

  /// the values of every [name] tag of [event]
  List<String> _tagValues(Map<String, dynamic>? event, String name) => [
    if (event != null)
      for (final tag in List<List<dynamic>>.from(event['tags']))
        if (tag.length >= 2 && tag[0] == name) tag[1] as String,
  ];

  /// null when the request carries a valid [type] authorization, which names
  /// [sha256] when one is given, a refusal otherwise
  Response? _refuseWrite(Request request, String type, {String? sha256}) {
    final authHeader = request.headers['authorization'];
    if (authHeader == null) return Response.forbidden('Missing authorization');
    final event = _decodeAuthEvent(authHeader);
    if (event == null) {
      return Response.forbidden('Invalid authorization format');
    }
    if (!_verifyAuthEvent(event, type)) {
      return Response.forbidden('Invalid authorization event');
    }
    if (sha256 != null && !_tagValues(event, 'x').contains(sha256)) {
      return Response.forbidden('The authorization does not name the blob');
    }
    return null;
  }

  Response _descriptor(String sha256, {int status = 200}) {
    final entry = _blobs[sha256]!;
    return Response(
      status,
      body: json.encode({
        'url': 'http://localhost:$port/$sha256',
        'sha256': sha256,
        'size': entry.data.length,
        'type': entry.contentType,
        'uploaded': entry.uploadedAt.millisecondsSinceEpoch ~/ 1000,
      }),
      headers: {'Content-Type': 'application/json'},
    );
  }

  String? _tagValue(Map<String, dynamic>? event, String name) {
    if (event == null) return null;
    final tags = List<List<dynamic>>.from(event['tags']);
    for (final tag in tags) {
      if (tag.length >= 2 && tag[0] == name) return tag[1] as String;
    }
    return null;
  }

  Middleware _recordRequests() =>
      (innerHandler) => (request) async {
        if (request.method == 'OPTIONS') {
          discoveries++;
          return innerHandler(request);
        }
        final header = request.headers['authorization'];
        final event = _decodeAuthEvent(header);
        requests.add(
          MockBlossomRequest(
            method: request.method,
            path: '/${request.url.path}',
            hasAuth: header != null,
            authEventId: event?['id'] as String?,
            authType: _tagValue(event, 't'),
            authPubkey: event?['pubkey'] as String?,
            authExpiration: int.tryParse(_tagValue(event, 'expiration') ?? ''),
            authX: _tagValue(event, 'x'),
            authServers: _tagValues(event, 'server'),
          ),
        );
        if (responseDelay != null) {
          await Future.delayed(responseDelay!);
        }
        return innerHandler(request);
      };

  /// null when the read may proceed, a refusal otherwise
  Response? _refuseRead(Request request) {
    if (!requireAuthForReads) return null;
    final authHeader = request.headers['authorization'];
    if (authHeader == null) {
      return Response(authRefusalStatus, body: 'Missing authorization');
    }
    final event = _decodeAuthEvent(authHeader);
    if (event == null || !_verifyAuthEvent(event, 'get')) {
      return Response(authRefusalStatus, body: 'Invalid authorization event');
    }
    return null;
  }

  /// null when [size] fits [maxUploadSize], a 413 saying why otherwise
  Response? _refuseSize(int size) {
    final max = maxUploadSize;
    if (max == null || size <= max) return null;
    return Response(
      413,
      headers: {'X-Reason': 'File too large. Max allowed size is $max bytes.'},
    );
  }

  /// HEAD /upload and HEAD /media, BUD-06
  Response _checkUpload(Request request) {
    final size = int.tryParse(request.headers['x-content-length'] ?? '');
    if (size == null) return Response(411);
    return _refuseSize(size) ?? Response.ok(null);
  }

  Router _createRouter() {
    final router = Router();

    // before GET /<sha256>, whose implicit HEAD route would match /upload
    router.head('/upload', _checkUpload);
    router.head('/media', _checkUpload);

    // GET /<sha256> - Get Blob
    router.get('/<name>', (Request request, String name) {
      final sha256 = _hashOf(name);
      final refusal = _refuseRead(request);
      if (refusal != null) return refusal;

      if (!_blobs.containsKey(sha256)) {
        return Response.notFound('Blob not found');
      }

      final entry = _blobs[sha256]!;
      final range = supportRangeRequests ? request.headers['range'] : null;
      if (range != null) {
        final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
        if (match != null) {
          final start = int.parse(match.group(1)!);
          final end = match.group(2)!.isEmpty
              ? entry.data.length - 1
              : int.parse(match.group(2)!);
          final slice = entry.data.sublist(start, end + 1);
          return Response(
            206,
            body: slice,
            headers: {
              'Content-Type': entry.contentType,
              'Content-Length': slice.length.toString(),
              'Content-Range': 'bytes $start-$end/${entry.data.length}',
              'Accept-Ranges': 'bytes',
            },
          );
        }
      }

      final tailRelease = blobTailRelease;
      if (tailRelease != null && request.method == 'GET') {
        return Response.ok(
          _withHeldTail(entry.data, tailRelease),
          headers: {
            'Content-Type': entry.contentType,
            'Content-Length': entry.data.length.toString(),
          },
        );
      }

      // shelf_router answers HEAD with the GET handler, so this is also what a
      // range probe reads
      return Response.ok(
        entry.data,
        headers: {
          'Content-Type': entry.contentType,
          if (supportRangeRequests) 'Accept-Ranges': 'bytes',
        },
      );
    });

    // GET /static/test.txt - Static test file endpoint
    router.get('/static/test.txt', (Request request) {
      return Response.ok(
        'Static file content for testing',
        headers: {'Content-Type': 'text/plain'},
      );
    });

    // HEAD /<sha256> - Has Blob
    router.head('/<name>', (Request request, String name) {
      final sha256 = _hashOf(name);
      final refusal = _refuseRead(request);
      if (refusal != null) return refusal;

      if (!_blobs.containsKey(sha256)) {
        return Response.notFound('Blob not found');
      }
      return Response(
        200,
        headers: {
          'Content-Length': _blobs[sha256]!.data.length.toString(),
          'Content-Type': _blobs[sha256]!.contentType,
          if (supportRangeRequests) 'Accept-Ranges': 'bytes',
        },
      );
    });

    // PUT /upload - Upload Blob
    router.put('/upload', (Request request) async {
      final refusal = _refuseWrite(request, 'upload');
      if (refusal != null) return refusal;

      // Read the request body
      final bytes = await request.read().expand((chunk) => chunk).toList();
      final data = Uint8List.fromList(bytes);

      final tooLarge = _refuseSize(data.length);
      if (tooLarge != null) return tooLarge;

      final sha256 = _computeSha256(data);
      final contentType =
          request.headers['content-type'] ?? 'application/octet-stream';

      _blobs[sha256] = _BlobEntry(
        data: data,
        contentType: contentType,
        uploader: 'test_pubkey',
        uploadedAt: DateTime.now(),
      );

      return Response(
        uploadStatusCode,
        body: json.encode({
          'url': 'http://localhost:$port/$sha256',
          'sha256': sha256,
          'size': data.length,
          'type': contentType,
          'uploaded': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        }),
        headers: {'Content-Type': 'application/json'},
      );
    });

    // PUT /media - Upload Media Blob
    router.put('/media', (Request request) async {
      final refusal = _refuseWrite(request, 'media');
      if (refusal != null) return refusal;

      // optimising changes the blob, and so its hash, as a real server does
      final bytes = await request.read().expand((chunk) => chunk).toList();
      final data = Uint8List.fromList([...bytes, ...utf8.encode(mediaSuffix)]);

      final sha256 = _computeSha256(data);
      final contentType =
          request.headers['content-type'] ?? 'application/octet-stream';

      _blobs[sha256] = _BlobEntry(
        data: data,
        contentType: contentType,
        uploader: 'test_pubkey',
        uploadedAt: DateTime.now(),
      );

      return Response.ok(
        json.encode({
          'url': 'http://localhost:$port/$sha256',
          'sha256': sha256,
          'size': data.length,
          'type': contentType,
          'uploaded': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        }),
        headers: {'Content-Type': 'application/json'},
      );
    });

    // GET /list/<pubkey> - List Blobs
    router.get('/list/<pubkey>', (Request request, String pubkey) {
      final refusal = _refuseWrite(request, 'list');
      if (refusal != null) return refusal;

      final since = int.tryParse(request.url.queryParameters['since'] ?? '');
      final until = int.tryParse(request.url.queryParameters['until'] ?? '');

      final blobs = _blobs.entries
          .where((entry) => entry.value.uploader == pubkey)
          .where((entry) {
            final timestamp =
                entry.value.uploadedAt.millisecondsSinceEpoch ~/ 1000;
            if (since != null && timestamp < since) return false;
            if (until != null && timestamp > until) return false;
            return true;
          })
          .map(
            (entry) => {
              'url': 'http://localhost:$port/${entry.key}',
              'sha256': entry.key,
              'size': entry.value.data.length,
              'type': entry.value.contentType,
              'uploaded': entry.value.uploadedAt.millisecondsSinceEpoch ~/ 1000,
            },
          )
          .toList();

      return Response.ok(
        json.encode(blobs),
        headers: {'Content-Type': 'application/json'},
      );
    });

    // DELETE /<sha256> - Delete Blob
    router.delete('/<sha256>', (Request request, String sha256) {
      final refusal = _refuseWrite(request, 'delete');
      if (refusal != null) return refusal;

      if (!_blobs.containsKey(sha256)) {
        return Response.notFound('Blob not found');
      }

      _blobs.remove(sha256);
      return Response(deleteStatusCode);
    });

    router.put('/mirror', (Request request) async {
      final refusal = _refuseWrite(request, 'upload');
      if (refusal != null) return refusal;
      final authorizedHashes = _tagValues(
        _decodeAuthEvent(request.headers['authorization']),
        'x',
      );

      // Parse the request body to get the URL
      final String body = await request.readAsString();
      Map<String, dynamic> requestData;
      try {
        requestData = json.decode(body);
        if (!requestData.containsKey('url')) {
          return Response.badRequest(
            body: 'Request body must contain a "url" field',
          );
        }
      } catch (e) {
        return Response.badRequest(body: 'Invalid JSON body');
      }

      // Download the blob from the provided URL
      try {
        final sourceUrl = requestData['url'];
        final httpClient = HttpClient();
        final request = await httpClient.getUrl(Uri.parse(sourceUrl));
        final response = await request.close();

        if (response.statusCode != 200) {
          await response.drain();
          httpClient.close();
          return Response.internalServerError(
            body: 'Failed to download from source URL: ${response.statusCode}',
          );
        }

        // Read the response data

        final bytes = await response.expand((chunk) => chunk).toList();
        final data = Uint8List.fromList(bytes);

        // compute sha256
        final computedSha256 = _computeSha256(data);
        // BUD-04
        if (authorizedHashes.isNotEmpty &&
            !authorizedHashes.contains(computedSha256)) {
          httpClient.close();
          return Response(409, body: 'Mirrored blob does not match x tag');
        }

        // Store the blob
        _blobs[computedSha256] = _BlobEntry(
          data: data,
          contentType:
              response.headers.contentType?.toString() ??
              'application/octet-stream',
          uploader: 'test_pubkey',
          uploadedAt: DateTime.now(),
        );

        httpClient.close();
        // Return the same descriptor format as upload
        return Response(
          mirrorStatusCode,
          body: json.encode({
            'url': 'http://localhost:$port/$computedSha256',
            'sha256': computedSha256,
            'size': data.length,
            'type': _blobs[computedSha256]!.contentType,
            'uploaded': DateTime.now().millisecondsSinceEpoch ~/ 1000,
          }),
          headers: {'Content-Type': 'application/json'},
        );
      } catch (e) {
        return Response.internalServerError(
          body: 'Failed to mirror blob: ${e.toString()}',
        );
      }
    });

    router.put('/report', (Request request) async {
      final String body = await request.readAsString();
      Map<String, dynamic> requestData;
      try {
        requestData = json.decode(body);
      } catch (e) {
        return Response.badRequest(body: 'Invalid JSON body');
      }
      if (requestData['kind'] != kReport) {
        return Response.badRequest(body: 'Invalid kind');
      }
      reports.add(requestData);
      return Response.ok(
        '{"status": "ok"}',
        headers: {'Content-Type': 'application/json'},
      );
    });

    if (pathUploads) {
      final methods = [
        'GET',
        'HEAD',
        'PUT',
        if (pathMirrors) 'POST',
        'DELETE',
        'OPTIONS',
      ].join(', ');

      // OPTIONS /<sha256> - feature discovery [BUD-01]
      router.add('OPTIONS', '/<name>', (Request request, String name) {
        return Response(
          204,
          headers: {
            'Allow': methods,
            'Access-Control-Allow-Methods': methods,
            'Access-Control-Expose-Headers': 'Allow',
          },
        );
      });

      // PUT /<sha256> - Upload Blob [BUD-13]
      router.put('/<sha256>', (Request request, String sha256) async {
        final refusal = _refuseWrite(request, 'upload', sha256: sha256);
        if (refusal != null) return refusal;

        final bytes = await request.read().expand((chunk) => chunk).toList();
        final data = Uint8List.fromList(bytes);
        final tooLarge = _refuseSize(data.length);
        if (tooLarge != null) return tooLarge;
        if (_computeSha256(data) != sha256) {
          return Response(409, body: 'The body is not the blob of the path');
        }

        final known = _blobs.containsKey(sha256);
        _blobs[sha256] ??= _BlobEntry(
          data: data,
          contentType:
              request.headers['content-type'] ?? 'application/octet-stream',
          uploader: 'test_pubkey',
          uploadedAt: DateTime.now(),
        );
        return _descriptor(sha256, status: known ? 200 : 201);
      });
    }

    if (pathUploads && pathMirrors) {
      // POST /<sha256> - Mirror Blob [BUD-13]
      router.post('/<sha256>', (Request request, String sha256) async {
        final refusal = _refuseWrite(request, 'upload', sha256: sha256);
        if (refusal != null) return refusal;

        final sources = [
          for (final line in (await request.readAsString()).split('\n'))
            if (line.trim().isNotEmpty) line.trim(),
        ];
        if (sources.isEmpty) return Response.badRequest(body: 'No source');

        final httpClient = HttpClient();
        try {
          for (final source in sources) {
            final response = await (await httpClient.getUrl(
              Uri.parse(source),
            )).close();
            final data = Uint8List.fromList(
              await response.expand((chunk) => chunk).toList(),
            );
            if (response.statusCode != 200) continue;
            if (_computeSha256(data) != sha256) {
              return Response(409, body: 'The source is not that blob');
            }
            final known = _blobs.containsKey(sha256);
            _blobs[sha256] ??= _BlobEntry(
              data: data,
              contentType:
                  response.headers.contentType?.toString() ??
                  'application/octet-stream',
              uploader: 'test_pubkey',
              uploadedAt: DateTime.now(),
            );
            return _descriptor(sha256, status: known ? 200 : 201);
          }
          return Response(502, body: 'No source served the blob');
        } finally {
          httpClient.close();
        }
      });
    }

    return router;
  }

  Future<void> start() async {
    final handler = Pipeline()
        .addMiddleware(logRequests())
        .addMiddleware(_recordRequests())
        .addHandler(_createRouter().call);

    _server = await serve(handler, 'localhost', port);
  }

  Future<void> stop() async {
    await _server?.close();
    _server = null;
  }

  // Helper methods

  /// the hash a `/<sha256>` path names, less its optional extension [BUD-01]
  String _hashOf(String name) => name.split('.').first;

  Stream<List<int>> _withHeldTail(Uint8List data, Future<void> release) async* {
    final half = data.length ~/ 2;
    yield data.sublist(0, half);
    await release;
    yield data.sublist(half);
  }

  String _computeSha256(List<int> data) {
    return sha256.convert(data).toString();
  }

  bool _verifyAuthEvent(Map<String, dynamic> event, String type) {
    // Simple verification for testing purposes
    if (event['kind'] != 24242) return false;

    final expiration = int.tryParse(_tagValue(event, 'expiration') ?? '');
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (expiration != null && expiration <= now) return false;

    // a token scoped to other servers is not for this one [BUD-11]
    final servers = _tagValues(event, 'server');
    if (servers.isNotEmpty && !servers.contains('localhost')) return false;

    return _tagValues(event, 't').contains(type);
  }
}

class _BlobEntry {
  final Uint8List data;
  final String contentType;
  final String uploader;
  final DateTime uploadedAt;

  _BlobEntry({
    required this.data,
    required this.contentType,
    required this.uploader,
    required this.uploadedAt,
  });
}

// Example usage in tests
void main() async {
  final server = MockBlossomServer(port: 3000);
  await server.start();

  // Run your tests here

  await server.stop();
}
