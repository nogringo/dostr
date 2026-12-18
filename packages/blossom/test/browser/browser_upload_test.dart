@TestOn('browser')
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

const _wait = Duration(seconds: 10);
const _chunk = 64 * 1024;

/// [chunks] chunks of [_chunk] bytes, each filled with its own index
Stream<List<int>> _read(int chunks) => Stream.fromIterable([
  for (var i = 0; i < chunks; i++) Uint8List(_chunk)..fillRange(0, _chunk, i),
]);

Future<String> _hashOf(int chunks) async =>
    (await sha256.bind(_read(chunks)).first).toString();

void main() {
  /// Starts browser_server.dart in [mode], and returns its url and what it
  /// says after that.
  Future<(String, StreamIterator<dynamic>)> server([String? mode]) async {
    final events = StreamIterator(
      spawnHybridUri('browser_server.dart', message: mode).stream,
    );
    await events.moveNext();
    return (events.current as String, events);
  }

  Blossom blossom({http.Client? httpClient}) {
    final blossom = Blossom(httpClient: httpClient);
    addTearDown(blossom.close);
    return blossom;
  }

  test(
    'a stream is uploaded, and its progress follows what went out',
    () async {
      final (url, events) = await server();
      const chunks = 5;
      final hash = await _hashOf(chunks);

      final progress = await blossom()
          .uploadBlobFromStream(
            openRead: () => _read(chunks),
            contentLength: chunks * _chunk,
            contentType: 'application/x-test',
            serverUrls: [url],
            auth: const AuthPolicy.never(),
          )
          .toList()
          .timeout(_wait);

      final result = progress.last.completedUploads.single;
      expect(result.error, isNull);
      expect(result.descriptor!.sha256, hash);

      expect(await events.moveNext().timeout(_wait), isTrue);
      expect(events.current, {
        'size': chunks * _chunk,
        'sha256': hash,
        'contentType': 'application/x-test',
        'named': hash,
      });

      final sent = [
        for (final step in progress)
          if (step.phase == UploadPhase.uploading) step.sentBytes,
      ];
      expect(sent, orderedEquals([...sent]..sort()));
      expect(sent.last, chunks * _chunk);
    },
  );

  test('the progress stays behind a server that reads nothing', () async {
    final (url, _) = await server('stalled');
    const chunks = 1024;
    final cancel = Completer<void>();
    final progress = <BlobUploadProgress>[];
    final ended = Completer<Object?>();
    void end([Object? error]) {
      if (!ended.isCompleted) ended.complete(error);
    }

    blossom()
        .uploadBlobFromStream(
          openRead: () => _read(chunks),
          contentLength: chunks * _chunk,
          precomputedSha256: 'a' * 64,
          serverUrls: [url],
          strategy: UploadStrategy.firstSuccess,
          auth: const AuthPolicy.never(),
          abortTrigger: cancel.future,
        )
        .listen(progress.add, onError: end, onDone: end);

    await Future<void>.delayed(const Duration(seconds: 2));
    expect(progress, isNotEmpty);
    expect(progress.last.sentBytes, lessThan(chunks * _chunk));
    expect(ended.isCompleted, isFalse);

    cancel.complete();
    expect(
      await ended.future.timeout(_wait),
      isA<http.RequestAbortedException>(),
    );
  });

  test('a refusal gives its status and its reason', () async {
    final (url, _) = await server('full');

    final results = await blossom()
        .uploadBlob(
          data: Uint8List(_chunk),
          serverUrls: [url],
          auth: const AuthPolicy.never(),
        )
        .timeout(_wait);

    expect(results.single.success, isFalse);
    expect(results.single.statusCode, 413);
    expect(results.single.reason, 'The server is full');
  });

  test('a blob is hashed, uploaded and read back', () async {
    final (url, _) = await server();
    final data = Uint8List(3 * _chunk)..fillRange(0, 3 * _chunk, 7);
    final hash = sha256.convert(data).toString();
    final client = blossom();

    final results = await client
        .uploadBlob(
          data: data,
          serverUrls: [url],
          auth: const AuthPolicy.never(),
        )
        .timeout(_wait);
    expect(results.single.descriptor?.sha256, hash);

    final blob = await client
        .getBlob(sha256: hash, serverUrls: [url])
        .timeout(_wait);
    expect(blob.data, data);
    expect(blob.verified, isTrue);
  });

  test('a client the caller gave sends the uploads too', () async {
    final (url, events) = await server();
    final given = http.Client();
    addTearDown(given.close);

    final results = await blossom(httpClient: given)
        .uploadBlob(
          data: Uint8List(_chunk),
          serverUrls: [url],
          auth: const AuthPolicy.never(),
        )
        .timeout(_wait);

    expect(results.single.success, isTrue);
    expect(await events.moveNext().timeout(_wait), isTrue);
    expect((events.current as Map)['size'], _chunk);
  });
}
