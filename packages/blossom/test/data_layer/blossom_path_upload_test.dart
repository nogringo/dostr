import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import '../mocks/mock_blossom_server.dart';

const int _firstPort = 30060;
const int _secondPort = 30061;

final _blob = Uint8List.fromList(utf8.encode('a blob named by its path'));
final _hash = sha256.convert(_blob).toString();

const _everyMethod = 'GET, HEAD, PUT, POST, DELETE, OPTIONS';

/// Servers that answer `OPTIONS /<sha256>` with [allow] and [cors], or with a
/// 404 when [allow] is null, as a server from before BUD-13 does.
class _Servers {
  final String? allow;
  final String? cors;
  final requests = <http.Request>[];

  _Servers({this.allow, String? cors}) : cors = cors ?? allow;

  late final client = MockClient((request) async {
    requests.add(request);
    if (request.method == 'OPTIONS') {
      return allow == null
          ? http.Response('', 404)
          : http.Response(
              '',
              204,
              headers: {'allow': allow!, 'access-control-allow-methods': ?cors},
            );
    }
    return http.Response(
      jsonEncode({
        'url': 'https://${request.url.host}/$_hash',
        'sha256': _hash,
        'size': _blob.length,
      }),
      201,
    );
  });

  late final blossom = Blossom(
    httpClient: client,
    signerFactory: const Bip340SignerFactory(),
  );

  List<String> get sent => [
    for (final request in requests)
      '${request.method} ${request.url.host}${request.url.path}',
  ];
}

void main() {
  test('an upload goes to PUT /<sha256> on a server that takes it', () async {
    final servers = _Servers(allow: _everyMethod);

    final results = await servers.blossom
        .uploadBlob(data: _blob, serverUrls: ['https://a.example'])
        .done;

    expect(results.single.success, isTrue);
    expect(servers.sent, ['OPTIONS a.example/$_hash', 'PUT a.example/$_hash']);
    expect(servers.requests.last.bodyBytes, _blob);
    expect(servers.requests.last.headers, isNot(contains('x-sha-256')));
  });

  test('a server that does not say what it takes is sent PUT /upload, '
      'which names the blob in X-SHA-256', () async {
    final servers = _Servers();

    await servers.blossom
        .uploadBlob(data: _blob, serverUrls: ['https://a.example'])
        .done;

    expect(servers.sent, ['OPTIONS a.example/$_hash', 'PUT a.example/upload']);
    expect(servers.requests.last.headers['x-sha-256'], _hash);
  });

  test('a method one of the two lists leaves out is not supported', () async {
    final servers = _Servers(allow: _everyMethod, cors: 'GET, HEAD, OPTIONS');

    await servers.blossom
        .uploadBlob(data: _blob, serverUrls: ['https://a.example'])
        .done;

    expect(servers.sent.last, 'PUT a.example/upload');
  });

  test('a server is asked what it takes once', () async {
    final servers = _Servers(allow: _everyMethod);

    for (var i = 0; i < 2; i++) {
      await servers.blossom
          .uploadBlob(data: _blob, serverUrls: ['https://a.example'])
          .done;
    }

    expect(servers.sent.where((request) => request.startsWith('OPTIONS')), [
      'OPTIONS a.example/$_hash',
    ]);
  });

  test('a server too busy to say what it takes is asked again', () async {
    final sent = <String>[];
    var busy = true;
    final blossom = Blossom(
      httpClient: MockClient((request) async {
        sent.add('${request.method} ${request.url.path}');
        if (request.method == 'OPTIONS') {
          if (busy) return http.Response('', 503);
          return http.Response(
            '',
            204,
            headers: {
              'allow': _everyMethod,
              'access-control-allow-methods': _everyMethod,
            },
          );
        }
        return http.Response(
          jsonEncode({'url': 'https://a.example/$_hash', 'sha256': _hash}),
          201,
        );
      }),
      signerFactory: const Bip340SignerFactory(),
    );

    await blossom
        .uploadBlob(data: _blob, serverUrls: ['https://a.example'])
        .done;
    busy = false;
    await blossom
        .uploadBlob(data: _blob, serverUrls: ['https://a.example'])
        .done;

    expect(sent, [
      'OPTIONS /$_hash',
      'PUT /upload',
      'OPTIONS /$_hash',
      'PUT /$_hash',
    ]);
  });

  test('a mirror goes to POST /<sha256>, its source a line of text', () async {
    final servers = _Servers(allow: _everyMethod);
    final source = 'https://cdn.example/$_hash.pdf';

    final results = await servers.blossom.mirrorToServers(
      blossomUrl: Uri.parse(source),
      targetServerUrls: ['https://a.example'],
    );

    expect(results.single.success, isTrue);
    expect(servers.sent.last, 'POST a.example/$_hash');
    expect(servers.requests.last.body, source);
    expect(
      servers.requests.last.headers['content-type'],
      'text/plain; charset=utf-8',
    );
  });

  test('a server that takes no POST is mirrored to on PUT /mirror', () async {
    final servers = _Servers(allow: 'GET, HEAD, PUT, DELETE, OPTIONS');
    final source = 'https://cdn.example/$_hash.pdf';

    await servers.blossom.mirrorToServers(
      blossomUrl: Uri.parse(source),
      targetServerUrls: ['https://a.example'],
    );

    expect(servers.sent.last, 'PUT a.example/mirror');
    expect(jsonDecode(servers.requests.last.body), {'url': source});
  });

  test(
    'an upload and its mirrors each go where the server takes them',
    () async {
      final servers = _Servers(allow: _everyMethod);

      await servers.blossom
          .uploadBlob(
            data: _blob,
            serverUrls: ['https://a.example', 'https://b.example'],
          )
          .done;

      expect(servers.sent.where((request) => !request.startsWith('OPTIONS')), [
        'PUT a.example/$_hash',
        'POST b.example/$_hash',
      ]);
    },
  );

  test(
    'a media upload goes to /media, which names the blob in X-SHA-256',
    () async {
      final servers = _Servers(allow: _everyMethod);

      await servers.blossom
          .uploadBlob(
            data: _blob,
            serverUrls: ['https://a.example'],
            serverMediaOptimisation: true,
          )
          .done;

      expect(servers.sent, ['PUT a.example/media']);
      expect(servers.requests.single.headers['x-sha-256'], _hash);
    },
  );

  group('against servers that take blobs by path', () {
    late MockBlossomServer first;
    late MockBlossomServer second;
    late Blossom blossom;

    setUp(() async {
      first = MockBlossomServer(port: _firstPort, pathUploads: true);
      second = MockBlossomServer(port: _secondPort, pathUploads: true);
      await first.start();
      await second.start();
      blossom = Blossom(signerFactory: const Bip340SignerFactory());
    });

    tearDown(() async {
      blossom.close();
      await first.stop();
      await second.stop();
    });

    test(
      'an upload is stored by the first and mirrored by the second',
      () async {
        final results = await blossom
            .uploadBlob(
              data: _blob,
              serverUrls: [
                'http://localhost:$_firstPort',
                'http://localhost:$_secondPort',
              ],
            )
            .done;

        expect(results.map((result) => result.success), [true, true]);
        expect(results.map((result) => result.statusCode), [201, 201]);
        // the second server then fetches the blob from the first
        final put = first.requests.singleWhere((r) => r.method == 'PUT');
        expect('${put.method} ${put.path}', 'PUT /$_hash');
        expect(put.authX, _hash);
        final post = second.requests.single;
        expect('${post.method} ${post.path}', 'POST /$_hash');
        expect(post.authEventId, put.authEventId);

        final mirrored = await blossom.getBlob(
          sha256: _hash,
          serverUrls: ['http://localhost:$_secondPort'],
        );
        expect(mirrored.data, _blob);
      },
    );

    test('a hash that is not that of the body is refused', () async {
      final results = await blossom
          .uploadBlob(
            data: _blob,
            serverUrls: ['http://localhost:$_firstPort'],
            precomputedSha256: 'ab' * 32,
          )
          .done;

      expect(results.single.success, isFalse);
      expect(results.single.statusCode, 409);
    });
  });
}
