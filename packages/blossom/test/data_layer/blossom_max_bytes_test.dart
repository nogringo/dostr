import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:dostr_blossom/src/data_layer/io/file_io_platform.dart';
import 'package:dostr_blossom/src/data_layer/repositories/blossom/http_blossom_repository.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

final _blob = utf8.encode('a blob of a known size');
final _hash = sha256.convert(_blob).toString();
final _chunk = List.filled(1024, 0x61);

final _a = BlossomServerUrl.parse('https://a.example');
final _b = BlossomServerUrl.parse('https://b.example');

/// Serves [_blob] to every `GET`, but for the hosts of [bodies], which serve
/// theirs. A host in [silent] does not say how long its body is, and one in
/// [refusing] answers 404 with its body.
class _Servers {
  final Map<String, Stream<List<int>> Function()> bodies;
  final Map<String, int> lengths;
  final Set<String> refusing;

  /// how many chunks of a body of [bodies] were read
  var chunksRead = 0;

  _Servers({
    this.bodies = const {},
    this.lengths = const {},
    this.refusing = const {},
  });

  late final repository = HttpBlossomRepository(
    client: MockClient.streaming((request, _) async {
      final host = request.url.host;
      final body = bodies[host];
      return http.StreamedResponse(
        body == null
            ? Stream.value(_blob)
            : body().map((chunk) {
                chunksRead++;
                return chunk;
              }),
        refusing.contains(host) ? 404 : 200,
        contentLength: body == null ? _blob.length : lengths[host],
      );
    }),
    fileIO: createFileIO(),
  );
}

/// chunks of 1 KiB, without end
Stream<List<int>> _endless() async* {
  while (true) {
    yield _chunk;
  }
}

Matcher _tooLarge({required int maxBytes, int? contentLength}) =>
    isA<BlossomBlobTooLargeException>()
        .having((e) => e.maxBytes, 'maxBytes', maxBytes)
        .having((e) => e.contentLength, 'contentLength', contentLength);

void main() {
  test('getBlob reads a blob of maxBytes', () async {
    final blob = await _Servers().repository.getBlob(
      sha256: _hash,
      serverUrls: [_a],
      maxBytes: _blob.length,
    );

    expect(blob.data, _blob);
  });

  test(
    'getBlob moves on from a server that says its blob is too large',
    () async {
      final servers = _Servers(
        bodies: {'a.example': _endless},
        lengths: {'a.example': 5000},
      );

      final blob = await servers.repository.getBlob(
        sha256: _hash,
        serverUrls: [_a, _b],
        maxBytes: 4096,
      );

      expect(blob.data, _blob);
      expect(servers.chunksRead, 0);
    },
  );

  test('getBlob stops reading a body that grows past maxBytes', () async {
    final servers = _Servers(bodies: {'a.example': _endless});

    await expectLater(
      servers.repository.getBlob(
        sha256: _hash,
        serverUrls: [_a],
        maxBytes: 4096,
      ),
      throwsA(
        isA<BlossomRequestException>().having(
          (e) => e.errors[_a],
          'error',
          _tooLarge(maxBytes: 4096),
        ),
      ),
    );
    expect(servers.chunksRead, 5);
  });

  test('getBlobStream moves on from a server that says too much', () async {
    final stream =
        await _Servers(
          bodies: {'a.example': _endless},
          lengths: {'a.example': 5000},
        ).repository.getBlobStream(
          sha256: _hash,
          serverUrls: [_a, _b],
          maxBytes: 4096,
        );

    expect(await stream.data.expand((chunk) => chunk).toList(), _blob);
  });

  test('getBlobStream ends once the bytes are more than maxBytes', () async {
    final stream = await _Servers(
      bodies: {'a.example': _endless},
    ).repository.getBlobStream(sha256: _hash, serverUrls: [_a], maxBytes: 4096);

    await expectLater(
      stream.data,
      emitsInOrder([
        _chunk,
        _chunk,
        _chunk,
        _chunk,
        emitsError(_tooLarge(maxBytes: 4096)),
        emitsDone,
      ]),
    );
  });

  test('downloadBlobToFile saves nothing of a body past maxBytes', () async {
    final dir = await Directory.systemTemp.createTemp('max_bytes_');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}/blob.bin';

    await _Servers(
      bodies: {'a.example': _endless},
    ).repository.downloadBlobToFile(
      sha256: _hash,
      outputPath: path,
      serverUrls: [_a, _b],
      maxBytes: 4096,
    );

    expect(File(path).readAsBytesSync(), _blob);
    expect(dir.listSync(), hasLength(1));
  });

  test('directDownload takes maxBytes at most', () async {
    await expectLater(
      _Servers(bodies: {'a.example': _endless}).repository.directDownload(
        url: Uri.parse('https://a.example/file.bin'),
        maxBytes: 4096,
      ),
      throwsA(_tooLarge(maxBytes: 4096)),
    );
  });

  test('a read without maxBytes takes what the server sends', () async {
    final blob = await _Servers(
      bodies: {'a.example': () => Stream.fromIterable(List.filled(8, _chunk))},
    ).repository.directDownload(url: Uri.parse('https://a.example/file.bin'));

    expect(blob.data, hasLength(8 * 1024));
  });

  test('the body of a refusal is read up to 64 KiB', () async {
    final servers = _Servers(
      bodies: {'a.example': _endless},
      refusing: {'a.example'},
    );

    await expectLater(
      servers.repository.getBlob(sha256: _hash, serverUrls: [_a]),
      throwsA(
        isA<BlossomRequestException>().having(
          (e) => e.errors[_a],
          'error',
          isA<HttpRequestException>()
              .having((e) => e.statusCode, 'status', 404)
              .having((e) => e.body.length, 'body length', 64 * 1024),
        ),
      ),
    );
    expect(servers.chunksRead, 64);
  });
}
