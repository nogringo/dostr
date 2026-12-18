import 'dart:convert';

import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:dostr_blossom/src/data_layer/io/file_io_platform.dart';
import 'package:dostr_blossom/src/data_layer/repositories/blossom/http_blossom_repository.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

final _blob = utf8.encode('a blob with a short answer');
final _hash = '0' * 64;
final _chunk = List.filled(1024, 0x61);

final _a = BlossomServerUrl.parse('https://a.example');
final _b = BlossomServerUrl.parse('https://b.example');

/// chunks of 1 KiB, without end
Stream<List<int>> _endless() async* {
  while (true) {
    yield _chunk;
  }
}

/// Servers that say nothing of what they take. `a.example` answers every
/// other request with [status] and a body without end, and `b.example` with
/// 200 and what the request asks for: a descriptor of [_hash], or an empty
/// list.
class _Servers {
  final int status;

  /// how many chunks of a body without end were read
  var chunksRead = 0;

  _Servers({this.status = 200});

  late final repository = HttpBlossomRepository(
    client: MockClient.streaming((request, _) async {
      if (request.method == 'OPTIONS') {
        return http.StreamedResponse(const Stream.empty(), 404);
      }
      if (request.url.host == 'a.example') {
        return http.StreamedResponse(
          _endless().map((chunk) {
            chunksRead++;
            return chunk;
          }),
          status,
        );
      }
      final answer = request.url.path.startsWith('/list/')
          ? '[]'
          : jsonEncode({'url': 'https://b.example/$_hash', 'sha256': _hash});
      return http.StreamedResponse(Stream.value(utf8.encode(answer)), 200);
    }),
    fileIO: createFileIO(),
  );

  Future<List<BlobUploadResult>> upload(List<BlossomServerUrl> servers) async {
    final progress = await repository
        .uploadBlob(
          sha256: _hash,
          dataStreamFactory: () => Stream.value(_blob),
          contentLength: _blob.length,
          authorization: const BlossomAuthorization.none(),
          serverUrls: servers,
          strategy: UploadStrategy.firstSuccess,
        )
        .last;
    return progress.completedUploads;
  }
}

void main() {
  test('the body of a refused upload is read up to 64 KiB', () async {
    final servers = _Servers(status: 413);

    final results = await servers.upload([_a]);

    expect(results.single.success, isFalse);
    expect(results.single.statusCode, 413);
    expect(servers.chunksRead, 64);
  });

  test('an upload answered with more than 64 KiB failed', () async {
    final servers = _Servers();

    final results = await servers.upload([_a, _b]);

    expect(results.map((result) => result.success), [false, true]);
    expect(results.first.error, contains('holds more than 65536 bytes'));
    expect(servers.chunksRead, 65);
  });

  test('a mirror answered with more than 64 KiB failed', () async {
    final servers = _Servers();

    final result = await servers.repository.mirrorToServer(
      fileUrl: 'https://b.example/$_hash',
      serverUrl: _a,
      sha256: _hash,
      authorization: const BlossomAuthorization.none(),
    );

    expect(result.success, isFalse);
    expect(result.error, contains('holds more than 65536 bytes'));
    expect(servers.chunksRead, 65);
  });

  test('a list moves on from a server that sends more than 16 MiB', () async {
    final servers = _Servers();

    final page = await servers.repository.listBlobs(
      pubkey: 'f' * 64,
      serverUrls: [_a, _b],
    );

    expect(page.serverUrl, _b);
    expect(servers.chunksRead, 16 * 1024 + 1);
  });
}
