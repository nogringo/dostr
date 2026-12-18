import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

final _blob = Uint8List.fromList(utf8.encode('a blob on its way'));
final _hash = sha256.convert(_blob).toString();

const _server = 'https://a.example';

/// A server that takes [_blob], once [answer] completes when it is given,
/// and says nothing of what it takes.
class _Server {
  final Future<void>? answer;
  final requests = <String>[];
  final aborted = <String>[];

  _Server({this.answer});

  late final client = MockClient.streaming((request, body) async {
    if (request.method == 'OPTIONS') {
      return http.StreamedResponse(const Stream.empty(), 404);
    }
    final name = '${request.method} ${request.url.path}';
    requests.add(name);
    await body.drain<void>();
    if (answer case final answer?) {
      final abort = (request as http.Abortable).abortTrigger!;
      if (await Future.any([
        answer.then((_) => false),
        abort.then((_) => true),
      ])) {
        aborted.add(name);
        throw http.RequestAbortedException(request.url);
      }
    }
    return http.StreamedResponse(
      Stream.value(
        utf8.encode(jsonEncode({'url': '$_server/$_hash', 'sha256': _hash})),
      ),
      200,
    );
  });

  late final blossom = Blossom(
    httpClient: client,
    signerFactory: const Bip340SignerFactory(),
  );

  BlobUpload upload({List<String> serverUrls = const [_server]}) =>
      blossom.uploadBlob(data: _blob, serverUrls: serverUrls);
}

void main() {
  test('an upload goes out with nobody listening to it', () async {
    final server = _Server();

    final upload = server.upload();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(server.requests, ['PUT /upload']);
    expect((await upload.done).single.success, isTrue);
  });

  test('an upload of bytes reports its hashing, then what it sent', () async {
    final upload = _Server().upload();

    final progress = await upload.progress.toList();

    expect(progress.first.phase, UploadPhase.hashing);
    expect(progress.first.phases, [UploadPhase.hashing, UploadPhase.uploading]);
    expect(progress.first.progress, 0);
    expect(progress.last.isComplete, isTrue);
    expect(progress.last.progress, 1);
    expect(progress.last.completedUploads.single.success, isTrue);
    expect((await upload.done).single.descriptor!.sha256, _hash);
  });

  test('a listener that comes late gets the latest progress first', () async {
    final answer = Completer<void>();
    final upload = _Server(answer: answer.future).upload();
    final early = <BlobUploadProgress>[];
    upload.progress.listen(early.add);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final late = <BlobUploadProgress>[];
    upload.progress.listen(late.add);
    answer.complete();
    await upload.done;
    await Future<void>.delayed(Duration.zero);

    expect(late.first, same(early[early.length - late.length]));
    expect(late.last, same(early.last));
    expect(late.length, lessThan(early.length));
  });

  test('a listener that comes once the upload is over gets how it ended, '
      'and nothing more', () async {
    final upload = _Server().upload();
    await upload.done;

    final progress = await upload.progress.toList();

    expect(progress.single.isComplete, isTrue);
  });

  test('an upload that cannot go on fails its done, and only closes its '
      'progress', () async {
    final upload = _Server().upload(serverUrls: const []);

    expect(
      (await upload.progress.toList()).map((progress) => progress.phase),
      everyElement(UploadPhase.hashing),
    );
    await expectLater(
      upload.done,
      throwsA(isA<BlossomNoServerListException>()),
    );
  });

  test('an upload nobody waits on fails without an uncaught error', () async {
    final errors = <Object>[];

    await runZonedGuarded(() async {
      _Server().upload(serverUrls: const []);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }, (error, _) => errors.add(error));

    expect(errors, isEmpty);
  });

  test('abort ends the upload and the request it waits on', () async {
    final server = _Server(answer: Completer<void>().future);
    final upload = server.upload();
    final progress = upload.progress.toList();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    upload.abort();

    await expectLater(
      upload.done,
      throwsA(isA<http.RequestAbortedException>()),
    );
    expect((await progress).last.isComplete, isFalse);
    await Future<void>.delayed(Duration.zero);
    expect(server.aborted, ['PUT /upload']);
  });

  test('abort ends a mirror the upload waits on, as an abortTrigger does, '
      'without an uncaught error', () async {
    final errors = <Object>[];
    final aborted = <String>[];
    final mirroring = Completer<void>();
    final client = MockClient.streaming((request, body) async {
      if (request.method == 'OPTIONS') {
        return http.StreamedResponse(const Stream.empty(), 404);
      }
      await body.drain<void>();
      if (request.url.path == '/mirror') {
        mirroring.complete();
        await (request as http.Abortable).abortTrigger!;
        aborted.add('${request.method} ${request.url.host}');
        throw http.RequestAbortedException(request.url);
      }
      return http.StreamedResponse(
        Stream.value(
          utf8.encode(jsonEncode({'url': '$_server/$_hash', 'sha256': _hash})),
        ),
        200,
      );
    });

    await runZonedGuarded(() async {
      final upload = Blossom(
        httpClient: client,
        signerFactory: const Bip340SignerFactory(),
      ).uploadBlob(data: _blob, serverUrls: [_server, 'https://b.example']);
      await mirroring.future;

      upload.abort();

      await expectLater(
        upload.done,
        throwsA(isA<http.RequestAbortedException>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }, (error, _) => errors.add(error));

    expect(aborted, ['PUT b.example']);
    expect(errors, isEmpty);
  });

  test('an upload to every server at once says how far they went together, '
      'and never goes back', () async {
    final client = MockClient.streaming((request, body) async {
      if (request.method == 'OPTIONS') {
        return http.StreamedResponse(const Stream.empty(), 404);
      }
      final pace = request.url.host == 'a.example' ? 2 : 5;
      await for (final _ in body) {
        await Future<void>.delayed(Duration(milliseconds: pace));
      }
      return http.StreamedResponse(
        Stream.value(
          utf8.encode(jsonEncode({'url': '$_server/$_hash', 'sha256': _hash})),
        ),
        200,
      );
    });

    final upload =
        Blossom(
          httpClient: client,
          signerFactory: const Bip340SignerFactory(),
        ).uploadBlobFromStream(
          openRead: () => Stream.fromIterable([
            for (final byte in _blob) [byte],
          ]),
          contentLength: _blob.length,
          precomputedSha256: _hash,
          serverUrls: [_server, 'https://b.example'],
          strategy: UploadStrategy.allSimultaneous,
        );
    final progress = await upload.progress
        .map((progress) => progress.progress)
        .toList();

    expect(progress.first, 0);
    expect(progress.last, 1);
    expect(progress.toSet().length, greaterThan(_blob.length));
    for (var i = 1; i < progress.length; i++) {
      expect(progress[i], greaterThanOrEqualTo(progress[i - 1]));
    }
  });

  test('a large blob held in memory goes out in pieces', () async {
    final blob = Uint8List(40 * 1024);
    final hash = sha256.convert(blob).toString();
    final client = MockClient.streaming((request, body) async {
      if (request.method == 'OPTIONS') {
        return http.StreamedResponse(const Stream.empty(), 404);
      }
      expect(await body.expand((piece) => piece).length, blob.length);
      return http.StreamedResponse(
        Stream.value(
          utf8.encode(jsonEncode({'url': '$_server/$hash', 'sha256': hash})),
        ),
        200,
      );
    });

    final upload = Blossom(
      httpClient: client,
      signerFactory: const Bip340SignerFactory(),
    ).uploadBlob(data: blob, serverUrls: [_server], precomputedSha256: hash);
    final sent = await upload.progress
        .map((progress) => progress.sentBytes)
        .toList();

    expect(sent.toSet(), {0, 16 * 1024, 32 * 1024, 40 * 1024});
    expect((await upload.done).single.success, isTrue);
  });

  test('abort does nothing once the upload is over', () async {
    final upload = _Server().upload();
    final results = await upload.done;

    upload.abort();

    expect(await upload.done, same(results));
  });
}
