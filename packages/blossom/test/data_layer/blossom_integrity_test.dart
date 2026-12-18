import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:dostr_blossom/src/data_layer/io/file_io_platform.dart';
import 'package:dostr_blossom/src/data_layer/repositories/blossom/http_blossom_repository.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

final _blob = utf8.encode('the real blob');
final _hash = sha256.convert(_blob).toString();
final _forged = utf8.encode('something else');

/// Serves the body [bodies] gives each host, whatever blob is asked for. A
/// host in [cut] sends half of its body, then loses the connection.
HttpBlossomRepository _repo(
  Map<String, List<int>> bodies, {
  Set<String> cut = const {},
  List<String>? requests,
}) => HttpBlossomRepository(
  client: MockClient.streaming((request, _) async {
    final host = request.url.host;
    requests?.add('${request.method} $host');

    final body = bodies[host];
    if (body == null) return http.StreamedResponse(const Stream.empty(), 404);
    return http.StreamedResponse(
      cut.contains(host)
          ? () async* {
              yield body.sublist(0, body.length ~/ 2);
              throw http.ClientException('Connection closed', request.url);
            }()
          : Stream.value(body),
      200,
      contentLength: body.length,
    );
  }),
  fileIO: createFileIO(),
);

final _a = BlossomServerUrl.parse('https://a.example');
final _b = BlossomServerUrl.parse('https://b.example');

void main() {
  test('getBlob moves on from a server whose bytes are not the blob', () async {
    final blob = await _repo({
      'a.example': _forged,
      'b.example': _blob,
    }).getBlob(sha256: _hash, serverUrls: [_a, _b]);

    expect(blob.data, _blob);
  });

  test('getBlob fails when no server serves the blob', () async {
    await expectLater(
      _repo({'a.example': _forged}).getBlob(sha256: _hash, serverUrls: [_a]),
      throwsA(
        isA<BlossomRequestException>().having(
          (e) => e.errors[_a],
          'error',
          isA<BlossomHashMismatchException>()
              .having((e) => e.expected, 'expected', _hash)
              .having(
                (e) => e.actual,
                'actual',
                sha256.convert(_forged).toString(),
              ),
        ),
      ),
    );
  });

  test('getBlob takes a hash written in capitals', () async {
    final blob = await _repo({
      'a.example': _blob,
    }).getBlob(sha256: _hash.toUpperCase(), serverUrls: [_a]);

    expect(blob.data, _blob);
  });

  test('getBlob moves on from a server that fails midway', () async {
    final blob = await _repo(
      {'a.example': _blob, 'b.example': _blob},
      cut: {'a.example'},
    ).getBlob(sha256: _hash, serverUrls: [_a, _b]);

    expect(blob.data, _blob);
  });

  test('a stream of the blob ends cleanly', () async {
    final stream = await _repo({
      'a.example': _blob,
    }).getBlobStream(sha256: _hash, serverUrls: [_a]);

    final chunks = await stream.data.toList();
    expect(chunks.expand((chunk) => chunk), _blob);
  });

  test('a stream of other bytes ends with a mismatch', () async {
    final stream = await _repo({
      'a.example': _forged,
    }).getBlobStream(sha256: _hash, serverUrls: [_a]);

    await expectLater(
      stream.data.toList(),
      throwsA(isA<BlossomHashMismatchException>()),
    );
  });

  test('a stream asks the server once', () async {
    final requests = <String>[];
    final stream = await _repo({
      'a.example': _blob,
    }, requests: requests).getBlobStream(sha256: _hash, serverUrls: [_a]);

    await stream.data.drain<void>();
    expect(requests, ['GET a.example']);
  });

  test('downloadBlobToFile keeps what was there over other bytes', () async {
    final dir = await Directory.systemTemp.createTemp('blossom_integrity_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/blob')..writeAsStringSync('previous');

    await expectLater(
      _repo({'a.example': _forged}).downloadBlobToFile(
        sha256: _hash,
        outputPath: file.path,
        serverUrls: [_a],
      ),
      throwsA(
        isA<BlossomRequestException>().having(
          (e) => e.errors[_a],
          'the error of the server',
          isA<BlossomHashMismatchException>(),
        ),
      ),
    );

    expect(dir.listSync().map((entry) => entry.path), [file.path]);
    expect(file.readAsStringSync(), 'previous');
  });

  test('downloadBlobToFile moves on from a server whose bytes are not the '
      'blob', () async {
    final dir = await Directory.systemTemp.createTemp('blossom_integrity_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/blob');

    await _repo({'a.example': _forged, 'b.example': _blob}).downloadBlobToFile(
      sha256: _hash,
      outputPath: file.path,
      serverUrls: [_a, _b],
    );

    expect(dir.listSync().map((entry) => entry.path), [file.path]);
    expect(file.readAsBytesSync(), _blob);
  });

  test('downloadBlobToFile moves on from a server that fails midway', () async {
    final dir = await Directory.systemTemp.createTemp('blossom_integrity_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/blob');

    await _repo(
      {'a.example': _blob, 'b.example': _blob},
      cut: {'a.example'},
    ).downloadBlobToFile(
      sha256: _hash,
      outputPath: file.path,
      serverUrls: [_a, _b],
    );

    expect(dir.listSync().map((entry) => entry.path), [file.path]);
    expect(file.readAsBytesSync(), _blob);
  });

  test('downloadBlobToFile says how the server that failed midway '
      'failed', () async {
    final dir = await Directory.systemTemp.createTemp('blossom_integrity_');
    addTearDown(() => dir.delete(recursive: true));

    await expectLater(
      _repo({'a.example': _blob}, cut: {'a.example'}).downloadBlobToFile(
        sha256: _hash,
        outputPath: '${dir.path}/blob',
        serverUrls: [_a],
      ),
      throwsA(
        isA<BlossomRequestException>().having(
          (e) => e.errors[_a],
          'the error of the server',
          isA<http.ClientException>(),
        ),
      ),
    );

    expect(dir.listSync(), isEmpty);
  });

  test('downloadBlobToFile asks no other server once the file cannot be '
      'written', () async {
    final dir = await Directory.systemTemp.createTemp('blossom_integrity_');
    addTearDown(() => dir.delete(recursive: true));
    // a file where the folder of the download should be
    final notAFolder = File('${dir.path}/taken')..writeAsStringSync('');
    final requests = <String>[];

    await expectLater(
      _repo({
        'a.example': _blob,
        'b.example': _blob,
      }, requests: requests).downloadBlobToFile(
        sha256: _hash,
        outputPath: '${notAFolder.path}/blob',
        serverUrls: [_a, _b],
      ),
      throwsA(isA<FileSystemException>()),
    );

    expect(requests, ['GET a.example']);
  });

  test('downloadBlobToFile says why each server failed', () async {
    final dir = await Directory.systemTemp.createTemp('blossom_integrity_');
    addTearDown(() => dir.delete(recursive: true));

    await expectLater(
      _repo({'a.example': _forged}).downloadBlobToFile(
        sha256: _hash,
        outputPath: '${dir.path}/blob',
        serverUrls: [_a, _b],
      ),
      throwsA(
        isA<BlossomRequestException>()
            .having((e) => e.errors.keys, 'the servers', [_a, _b])
            .having(
              (e) => e.errors[_b],
              'the error of the server without it',
              isA<HttpRequestException>(),
            ),
      ),
    );

    expect(dir.listSync(), isEmpty);
  });
}
