import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:dostr_blossom/src/data_layer/io/file_io_platform.dart';
import 'package:dostr_blossom/src/data_layer/repositories/blossom/http_blossom_repository.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

final _blob = [1, 2, 3];
final _hash = sha256.convert(_blob).toString();
final _servers = [
  for (final host in ['a', 'b', 'c'])
    BlossomServerUrl.parse('https://$host.example'),
];

void main() {
  test('the mirrors after an upload run at once', () async {
    final mirrored = <String>[];
    final everyMirrorAsked = Completer<void>();
    final repo = HttpBlossomRepository(
      client: MockClient((request) async {
        if (request.url.path == '/mirror') {
          mirrored.add(request.url.host);
          if (mirrored.length == 2) everyMirrorAsked.complete();
          // one mirror after the other would wait here forever
          await everyMirrorAsked.future;
        }
        return http.Response(
          jsonEncode({'url': 'https://a.example/$_hash', 'sha256': _hash}),
          200,
        );
      }),
      fileIO: createFileIO(),
    );

    final done = await repo
        .uploadBlob(
          sha256: _hash,
          dataStreamFactory: () => Stream.value(_blob),
          contentLength: _blob.length,
          authorization: const BlossomAuthorization.none(),
          serverUrls: _servers,
        )
        .last
        .timeout(const Duration(seconds: 1));

    expect(mirrored, unorderedEquals(['b.example', 'c.example']));
    expect(
      done.completedUploads.map((result) => result.serverUrl),
      unorderedEquals(_servers),
    );
    expect(done.completedUploads.every((result) => result.success), isTrue);
  });

  /// Uploads [_blob] to `a.example`, whose mirrors answer [mirrorStatus] on
  /// `b.example` and 200 on `c.example`. [requests] records what was asked.
  Future<List<BlobUploadResult>> uploadWithMirrors(
    int mirrorStatus,
    List<String> requests, {
    bool media = false,
  }) async {
    final repo = HttpBlossomRepository(
      client: MockClient.streaming((request, body) async {
        final sent = await body.toBytes();
        final host = request.url.host;
        final path = request.url.path;
        requests.add(
          '${request.method} $host$path'
          '${path == '/upload' ? ' ${sent.length} bytes' : ''}',
        );
        final status = switch (request.method) {
          'OPTIONS' => 404,
          _ when path == '/mirror' && host == 'b.example' => mirrorStatus,
          _ => 200,
        };
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(
              jsonEncode({'url': 'https://$host/$_hash', 'sha256': _hash}),
            ),
          ),
          status,
        );
      }),
      fileIO: createFileIO(),
    );

    final done = await repo
        .uploadBlob(
          sha256: _hash,
          dataStreamFactory: () => Stream.value(_blob),
          contentLength: _blob.length,
          authorization: const BlossomAuthorization.none(),
          serverUrls: _servers,
          serverMediaOptimisation: media,
        )
        .last;
    return done.completedUploads;
  }

  for (final status in [404, 405, 500, 502]) {
    test(
      'a server that answers $status to a mirror is sent the blob',
      () async {
        final requests = <String>[];
        final results = await uploadWithMirrors(status, requests);

        expect(results.every((result) => result.success), isTrue);
        expect(
          results.map((result) => result.serverUrl),
          unorderedEquals(_servers),
        );
        expect(
          requests.where((request) => request.contains('b.example')),
          containsAllInOrder([
            'PUT b.example/mirror',
            'PUT b.example/upload ${_blob.length} bytes',
          ]),
        );
        expect(requests, isNot(contains(startsWith('PUT c.example/upload'))));
      },
    );
  }

  for (final status in [401, 402, 403, 413, 415, 429]) {
    test(
      'a server that answers $status to a mirror is not sent the blob',
      () async {
        final requests = <String>[];
        final results = await uploadWithMirrors(status, requests);

        final failed = results.singleWhere((result) => !result.success);
        expect(failed.serverUrl, _servers[1]);
        expect(failed.statusCode, status);
        expect(requests, isNot(contains(startsWith('PUT b.example/upload'))));
      },
    );
  }

  test(
    'a server that cannot mirror an optimised blob is sent nothing',
    () async {
      final requests = <String>[];
      final results = await uploadWithMirrors(404, requests, media: true);

      final failed = results.singleWhere((result) => !result.success);
      expect(failed.serverUrl, _servers[1]);
      expect(requests.where((request) => request.startsWith('PUT b.example')), [
        'PUT b.example/mirror',
      ]);
    },
  );

  test('a server that cannot be reached to mirror is sent nothing', () async {
    final requests = <String>[];
    final repo = HttpBlossomRepository(
      client: MockClient((request) async {
        final host = request.url.host;
        requests.add('${request.method} $host${request.url.path}');
        if (host == 'b.example') throw http.ClientException('no route');
        return http.Response(
          jsonEncode({'url': 'https://$host/$_hash', 'sha256': _hash}),
          request.method == 'OPTIONS' ? 404 : 200,
        );
      }),
      fileIO: createFileIO(),
    );

    final done = await repo
        .uploadBlob(
          sha256: _hash,
          dataStreamFactory: () => Stream.value(_blob),
          contentLength: _blob.length,
          authorization: const BlossomAuthorization.none(),
          serverUrls: _servers,
        )
        .last;

    final failed = done.completedUploads.singleWhere(
      (result) => !result.success,
    );
    expect(failed.serverUrl, _servers[1]);
    expect(failed.statusCode, isNull);
    expect(requests, isNot(contains('PUT b.example/upload')));
  });

  group('while a server that could not mirror is sent the blob', () {
    /// `a.example` takes the blob, the mirror of `b.example` answers 404, and
    /// its upload answers nothing until it is aborted.
    http.Client stalledUpload(Completer<void> started, List<String> aborted) =>
        MockClient.streaming((request, _) async {
          final host = request.url.host;
          final path = request.url.path;
          if (host == 'b.example' && path == '/upload') {
            started.complete();
            await (request as http.Abortable).abortTrigger!;
            aborted.add('${request.method} $host$path');
            throw http.RequestAbortedException(request.url);
          }
          return http.StreamedResponse(
            Stream.value(
              utf8.encode(
                jsonEncode({'url': 'https://$host/$_hash', 'sha256': _hash}),
              ),
            ),
            request.method == 'OPTIONS' || path == '/mirror' ? 404 : 200,
          );
        });

    Stream<BlobUploadProgress> upload(
      http.Client client, {
      Future<void>? abortTrigger,
    }) => HttpBlossomRepository(client: client, fileIO: createFileIO())
        .uploadBlob(
          sha256: _hash,
          dataStreamFactory: () => Stream.value(_blob),
          contentLength: _blob.length,
          authorization: const BlossomAuthorization.none(),
          serverUrls: _servers.sublist(0, 2),
          abortTrigger: abortTrigger,
        );

    test('cancelling the upload aborts that request', () async {
      final started = Completer<void>();
      final aborted = <String>[];

      final subscription = upload(stalledUpload(started, aborted)).listen(null);
      await started.future;
      await subscription.cancel();
      await Future<void>.delayed(Duration.zero);

      expect(aborted, ['PUT b.example/upload']);
    });

    test('an abortTrigger ends the upload', () async {
      final started = Completer<void>();
      final abort = Completer<void>();
      final aborted = <String>[];

      final done = upload(
        stalledUpload(started, aborted),
        abortTrigger: abort.future,
      ).last;
      await started.future;
      abort.complete();

      await expectLater(done, throwsA(isA<http.RequestAbortedException>()));
      expect(aborted, ['PUT b.example/upload']);
    });
  });
}
