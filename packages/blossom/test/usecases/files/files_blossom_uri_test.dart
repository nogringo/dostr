import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

final _blob = utf8.encode('a blob behind a uri');
final _hash = sha256.convert(_blob).toString();
final _other = utf8.encode('what the url serves, which is not that blob');
final _alice = 'aa' * 32;
final _bob = 'bb' * 32;

/// Servers of which the hosts in [having] have [_blob] at `/<sha256>`, and
/// the urls in [serving] answer [_other].
class _Servers {
  final Set<String> having;
  final Set<String> serving;
  final requests = <String>[];

  _Servers({this.having = const {}, this.serving = const {}});

  late final client = MockClient((request) async {
    final url = request.url;
    requests.add('${request.method} ${url.scheme}://${url.host}${url.path}');
    if (having.contains(url.host) && url.path == '/$_hash') {
      return http.Response.bytes(request.method == 'HEAD' ? [] : _blob, 200);
    }
    if (serving.contains('$url')) return http.Response.bytes(_other, 200);
    return http.Response('', 404);
  });

  Files files({
    Map<String, List<String>> lists = const {},
    List<String>? asked,
  }) => Files(
    Blossom(
      httpClient: client,
      getUserServerList: (pubkey) async {
        asked?.add(pubkey);
        return lists[pubkey];
      },
    ),
  );
}

void main() {
  group('a blossom: uri', () {
    test('is read from the servers it names, in order', () async {
      final servers = _Servers(having: {'b.example'});

      final blob = await servers.files().download(
        url: 'blossom:$_hash.pdf?xs=a.example&xs=https://b.example',
      );

      expect(blob.data, _blob);
      expect(blob.verified, isTrue);
      expect(servers.requests, [
        'GET https://a.example/$_hash',
        'GET https://b.example/$_hash',
      ]);
    });

    test('falls back to http for a server named without a scheme', () async {
      final servers = _Servers();

      await expectLater(
        servers.files().download(url: 'blossom:$_hash.pdf?xs=a.example'),
        throwsA(isA<BlossomRequestException>()),
      );

      expect(servers.requests, [
        'GET https://a.example/$_hash',
        'GET http://a.example/$_hash',
      ]);
    });

    test('reads the list of each author once the others failed', () async {
      final servers = _Servers(having: {'c.example'});
      final asked = <String>[];

      final blob = await servers
          .files(
            lists: {
              _alice: ['https://b.example'],
              _bob: ['https://c.example'],
            },
            asked: asked,
          )
          .download(url: 'blossom:$_hash.bin?xs=a.example&as=$_alice&as=$_bob');

      expect(blob.data, _blob);
      expect(asked, [_alice, _bob]);
      expect(servers.requests.last, 'GET https://c.example/$_hash');
    });

    test('reads no list when a server it names has the blob', () async {
      final asked = <String>[];

      await _Servers(having: {'a.example'})
          .files(asked: asked)
          .download(url: 'blossom:$_hash.bin?xs=a.example&as=$_alice');

      expect(asked, isEmpty);
    });

    test(
      'takes the servers and the pubkey of the call after its own',
      () async {
        final servers = _Servers(having: {'d.example'});
        final asked = <String>[];

        await servers
            .files(
              lists: {
                _bob: ['https://d.example'],
              },
              asked: asked,
            )
            .download(
              url: 'blossom:$_hash.bin?as=$_alice',
              serverUrls: ['https://b.example'],
              pubkeyToFetchUserServerList: _bob,
            );

        expect(asked, [_alice, _bob]);
        expect(servers.requests, [
          'GET https://b.example/$_hash',
          'GET https://d.example/$_hash',
        ]);
      },
    );

    test('nobody has fails with every server that was tried', () async {
      await expectLater(
        _Servers()
            .files(
              lists: {
                _alice: ['https://b.example'],
                _bob: ['https://c.example'],
              },
            )
            .download(
              url:
                  'blossom:$_hash.bin?xs=https://a.example&as=$_alice&as=$_bob',
            ),
        throwsA(
          isA<BlossomRequestException>()
              .having((e) => e.errors.keys, 'servers', [
                'https://a.example',
                'https://b.example',
                'https://c.example',
              ])
              .having((e) => e.notFound, 'notFound', true),
        ),
      );
    });

    test('without a hint has no server to read from', () async {
      await expectLater(
        _Servers().files().download(url: 'blossom:$_hash.bin'),
        throwsA(isA<BlossomNoServerListException>()),
      );
    });

    test('that cannot be read is refused', () async {
      await expectLater(
        _Servers().files().download(url: 'blossom:not-a-hash.pdf'),
        throwsFormatException,
      );
    });

    test('checks to a url ending with its extension', () async {
      final alive = await _Servers(
        having: {'a.example'},
      ).files().checkUrl(url: 'blossom:$_hash.mp4?xs=a.example');

      expect(alive, 'https://a.example/$_hash.mp4');
    });

    test('that says the size of its blob takes no more bytes', () async {
      final servers = _Servers(having: {'a.example'});

      await expectLater(
        servers.files().download(
          url: 'blossom:$_hash.pdf?xs=a.example&sz=${_blob.length - 1}',
        ),
        throwsA(
          isA<BlossomRequestException>().having(
            (e) => e.errors.values.first,
            'error',
            isA<BlossomBlobTooLargeException>(),
          ),
        ),
      );
    });

    test('is read whole when its blob has the size it says', () async {
      final blob = await _Servers(having: {'a.example'}).files().download(
        url: 'blossom:$_hash.pdf?xs=a.example&sz=${_blob.length}',
        maxBytes: _blob.length * 2,
      );

      expect(blob.data, _blob);
    });

    test('takes maxBytes at most when it says a larger size', () async {
      await expectLater(
        _Servers(having: {'a.example'}).files().download(
          url: 'blossom:$_hash.pdf?xs=a.example&sz=${_blob.length}',
          maxBytes: _blob.length - 1,
        ),
        throwsA(isA<BlossomRequestException>()),
      );
    });

    test('is downloaded to a file', () async {
      final dir = await Directory.systemTemp.createTemp('files_uri_');
      addTearDown(() => dir.delete(recursive: true));
      final path = '${dir.path}/blob.pdf';

      await _Servers(having: {'a.example'}).files().downloadToFile(
        url: 'blossom:$_hash.pdf?xs=a.example',
        outputPath: path,
      );

      expect(File(path).readAsBytesSync(), _blob);
    });
  });

  test('a url that names no blob is not verified', () async {
    const plain = 'https://example.com/.well-known/nostr.json';

    final response = await _Servers(
      serving: {plain},
    ).files().download(url: plain);

    expect(response.data, _other);
    expect(response.verified, isFalse);
  });

  group('an http url that looks like a blob url', () {
    final url = 'https://media.example/i/$_hash.jpg';

    test('is fetched as it is once no server served that blob', () async {
      final servers = _Servers(serving: {url});

      final response = await servers.files().download(url: url);

      expect(response.data, _other);
      expect(response.verified, isFalse);
      expect(servers.requests, [
        'GET https://media.example/i/$_hash',
        'GET https://media.example/i/$_hash.jpg',
      ]);
    });

    test('is fetched as it is when its server serves other bytes', () async {
      final bare = 'https://media.example/$_hash';
      final servers = _Servers(serving: {bare});

      final response = await servers.files().download(url: bare);

      expect(response.data, _other);
    });

    test('is read as a blob from another server that has it', () async {
      final servers = _Servers(having: {'b.example'}, serving: {url});

      final response = await servers.files().download(
        url: url,
        serverUrls: ['https://b.example'],
      );

      expect(response.data, _blob);
      expect(response.verified, isTrue);
    });

    test('fails as a blob when fetching it as it is fails too', () async {
      await expectLater(
        _Servers().files().download(url: url),
        throwsA(
          isA<BlossomRequestException>().having(
            (e) => e.notFound,
            'notFound',
            true,
          ),
        ),
      );
    });

    test('is saved as it is once no server served that blob', () async {
      final dir = await Directory.systemTemp.createTemp('files_plain_');
      addTearDown(() => dir.delete(recursive: true));
      final path = '${dir.path}/image.jpg';

      final verified = await _Servers(
        serving: {url},
      ).files().downloadToFile(url: url, outputPath: path);

      expect(File(path).readAsBytesSync(), _other);
      expect(verified, isFalse);
    });

    test('is saved as it is when its server serves other bytes', () async {
      final bare = 'https://media.example/$_hash';
      final dir = await Directory.systemTemp.createTemp('files_plain_');
      addTearDown(() => dir.delete(recursive: true));
      final path = '${dir.path}/image.jpg';

      await _Servers(
        serving: {bare},
      ).files().downloadToFile(url: bare, outputPath: path);

      expect(File(path).readAsBytesSync(), _other);
    });

    test('is never fetched as it is when strict', () async {
      final servers = _Servers(serving: {url});

      await expectLater(
        servers.files().download(url: url, strict: true),
        throwsA(isA<BlossomRequestException>()),
      );

      expect(servers.requests, ['GET https://media.example/i/$_hash']);
    });

    test('gives the blob another server has when strict', () async {
      final servers = _Servers(having: {'b.example'}, serving: {url});

      final response = await servers.files().download(
        url: url,
        serverUrls: ['https://b.example'],
        strict: true,
      );

      expect(response.data, _blob);
    });

    test('is the url to read once no server has that blob', () async {
      final servers = _Servers(serving: {url});

      expect(await servers.files().checkUrl(url: url), url);
      expect(servers.requests, [
        'HEAD https://media.example/i/$_hash',
        'HEAD $url',
      ]);
    });

    test('checks to nothing when it cannot be read either', () async {
      await expectLater(
        _Servers().files().checkUrl(url: url),
        throwsA(
          isA<BlossomRequestException>().having(
            (e) => e.notFound,
            'notFound',
            true,
          ),
        ),
      );
    });

    test('is never asked as it is when strict', () async {
      final servers = _Servers(serving: {url});

      await expectLater(
        servers.files().checkUrl(url: url, strict: true),
        throwsA(isA<BlossomRequestException>()),
      );
      expect(servers.requests, ['HEAD https://media.example/i/$_hash']);
    });

    test('takes maxBytes at most when fetched as it is', () async {
      final servers = _Servers(serving: {url});

      await expectLater(
        servers.files().download(url: url, maxBytes: _other.length - 1),
        throwsA(isA<BlossomRequestException>()),
      );
      expect(
        (await servers.files().download(
          url: url,
          maxBytes: _other.length,
        )).data,
        _other,
      );
    });

    test('is never saved as it is when strict', () async {
      final bare = 'https://media.example/$_hash';
      final dir = await Directory.systemTemp.createTemp('files_plain_');
      addTearDown(() => dir.delete(recursive: true));
      final path = '${dir.path}/image.jpg';

      await expectLater(
        _Servers(
          serving: {bare},
        ).files().downloadToFile(url: bare, outputPath: path, strict: true),
        throwsA(isA<BlossomRequestException>()),
      );

      expect(dir.listSync(), isEmpty);
    });
  });
}
