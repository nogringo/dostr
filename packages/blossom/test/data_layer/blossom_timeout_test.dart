import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

final _blob = Uint8List.fromList(utf8.encode('a blob worth waiting for'));
final _hash = sha256.convert(_blob).toString();

const _timeout = Duration(milliseconds: 50);
const _slow = Duration(milliseconds: 200);

final _descriptor = jsonEncode({
  'url': 'https://b.example/$_hash',
  'sha256': _hash,
});

/// Servers of which `silent.example` never answers, `deaf.example` never
/// reads what it is sent either, `unsure.example` never answers an `OPTIONS`,
/// `slow.example` answers after [_slow], and any other at once. A `GET` is answered with [_blob] in two halves, [pieces] when
/// given, with [gap] before each one but the first, and a write with
/// [_descriptor].
///
/// `stalling.example` sends the first piece of its answer and nothing more,
/// to a `GET` as to a write, and `vague.example` refuses with a 404 whose
/// body does the same.
class _Servers {
  final int pieces;
  final Duration? gap;
  final requests = <String>[];

  _Servers({this.pieces = 2, this.gap});

  Stream<List<int>> _body(List<int> bytes, {required bool stalls}) async* {
    final size = (bytes.length / pieces).ceil();
    for (var start = 0; start < bytes.length; start += size) {
      if (start > 0) {
        if (stalls) await Completer<void>().future;
        if (gap case final gap?) await Future<void>.delayed(gap);
      }
      final end = start + size;
      yield bytes.sublist(start, end > bytes.length ? bytes.length : end);
    }
  }

  late final client = MockClient.streaming((request, body) async {
    final host = request.url.host;
    requests.add('${request.method} $host');
    if (host == 'deaf.example') {
      return Completer<http.StreamedResponse>().future;
    }
    await body.drain<void>();
    if (host == 'silent.example' ||
        (host == 'unsure.example' && request.method == 'OPTIONS')) {
      return Completer<http.StreamedResponse>().future;
    }
    if (host == 'slow.example') await Future<void>.delayed(_slow);

    if (request.method == 'OPTIONS') {
      return http.StreamedResponse(const Stream.empty(), 404);
    }
    final stalls = host == 'stalling.example' || host == 'vague.example';
    if (request.method != 'GET') {
      return http.StreamedResponse(
        _body(utf8.encode(_descriptor), stalls: stalls),
        201,
      );
    }
    return http.StreamedResponse(
      _body(_blob, stalls: stalls),
      host == 'vague.example' ? 404 : 200,
    );
  });

  Blossom blossom({Duration? responseTimeout = _timeout}) => Blossom(
    httpClient: client,
    signerFactory: const Bip340SignerFactory(),
    responseTimeout: responseTimeout,
  );
}

void main() {
  test('a read moves on from a server that does not answer', () async {
    final servers = _Servers();

    final blob = await servers.blossom().getBlob(
      sha256: _hash,
      serverUrls: ['https://silent.example', 'https://b.example'],
    );

    expect(blob.data, _blob);
    expect(servers.requests, ['GET silent.example', 'GET b.example']);
  });

  test('a server that does not answer failed with a timeout', () async {
    await expectLater(
      _Servers().blossom().getBlob(
        sha256: _hash,
        serverUrls: ['https://silent.example'],
      ),
      throwsA(
        isA<BlossomRequestException>().having(
          (e) => e.errors.values.single,
          'error',
          isA<TimeoutException>().having((e) => e.duration, 'after', _timeout),
        ),
      ),
    );
  });

  test('a blob may take longer than the timeout to come whole', () async {
    final blob = await _Servers(
      pieces: 8,
      gap: const Duration(milliseconds: 10),
    ).blossom().getBlob(sha256: _hash, serverUrls: ['https://b.example']);

    expect(blob.data, _blob);
  });

  test('a read moves on from a server that stops answering', () async {
    final servers = _Servers();

    final blob = await servers.blossom().getBlob(
      sha256: _hash,
      serverUrls: ['https://stalling.example', 'https://b.example'],
    );

    expect(blob.data, _blob);
    expect(servers.requests, ['GET stalling.example', 'GET b.example']);
  });

  test('a server that stops answering failed with a timeout', () async {
    await expectLater(
      _Servers().blossom().getBlob(
        sha256: _hash,
        serverUrls: ['https://stalling.example'],
      ),
      throwsA(
        isA<BlossomRequestException>().having(
          (e) => e.errors.values.single,
          'error',
          isA<TimeoutException>().having((e) => e.duration, 'after', _timeout),
        ),
      ),
    );
  });

  test(
    'a stream ends with a timeout once its server stops answering',
    () async {
      final stream = await _Servers().blossom().getBlobStream(
        sha256: _hash,
        serverUrls: ['https://stalling.example'],
      );

      final chunks = <List<int>>[];
      await expectLater(
        stream.data.forEach(chunks.add),
        throwsA(isA<TimeoutException>()),
      );
      expect(chunks.single, _blob.sublist(0, _blob.length ~/ 2));
    },
  );

  test('a stream nobody reads for a while is not timed meanwhile', () async {
    final stream = await _Servers().blossom().getBlobStream(
      sha256: _hash,
      serverUrls: ['https://b.example'],
    );

    final chunks = <int>[];
    final done = Completer<void>();
    late final StreamSubscription<Uint8List> reading;
    reading = stream.data.listen(
      (chunk) {
        if (chunks.isEmpty) reading.pause(Future<void>.delayed(_slow));
        chunks.addAll(chunk);
      },
      onError: done.completeError,
      onDone: done.complete,
    );
    await done.future;

    expect(chunks, _blob);
  });

  test('a download to a file moves on from a server that stops answering, '
      'and saves nothing of it', () async {
    final directory = await Directory.systemTemp.createTemp('blossom_stall');
    addTearDown(() => directory.delete(recursive: true));
    final path = '${directory.path}/blob';

    await _Servers().blossom().downloadBlobToFile(
      sha256: _hash,
      outputPath: path,
      serverUrls: ['https://stalling.example', 'https://b.example'],
    );

    expect(await File(path).readAsBytes(), _blob);
    expect(await directory.list().length, 1);
  });

  test('a refusal whose body stops coming keeps its status', () async {
    await expectLater(
      _Servers().blossom().getBlob(
        sha256: _hash,
        serverUrls: ['https://vague.example'],
      ),
      throwsA(
        isA<BlossomRequestException>().having(
          (e) => e.notFound,
          'notFound',
          isTrue,
        ),
      ),
    );
  });

  test('an upload whose answer stops coming failed', () async {
    final results = await _Servers()
        .blossom()
        .uploadBlob(data: _blob, serverUrls: ['https://stalling.example'])
        .done;

    expect(results.single.success, isFalse);
    expect(results.single.error, contains('TimeoutException'));
  });

  test('a stream and a check move on from a silent server too', () async {
    final blossom = _Servers().blossom();
    const servers = ['https://silent.example', 'https://b.example'];

    final stream = await blossom.getBlobStream(
      sha256: _hash,
      serverUrls: servers,
    );
    expect(await stream.data.expand((chunk) => chunk).toList(), _blob);
    expect(
      await blossom.checkBlob(sha256: _hash, serverUrls: servers),
      'https://b.example/$_hash',
    );
  });

  test('a deletion reports the server that does not answer', () async {
    final results = await _Servers().blossom().deleteBlob(
      sha256: _hash,
      serverUrls: ['https://silent.example'],
      auth: const AuthPolicy.never(),
    );

    expect(results.single.success, isFalse);
    expect(results.single.statusCode, isNull);
    expect(results.single.error, contains('TimeoutException'));
  });

  test('an upload waits past the timeout for its answer', () async {
    final results = await _Servers()
        .blossom()
        .uploadBlob(data: _blob, serverUrls: ['https://slow.example'])
        .done;

    expect(results.single.success, isTrue);
  });

  test(
    'an upload moves on from a server that does not take the blob',
    () async {
      final results = await _Servers()
          .blossom()
          .uploadBlob(
            data: _blob,
            serverUrls: ['https://deaf.example', 'https://b.example'],
            strategy: UploadStrategy.firstSuccess,
          )
          .done;

      expect(results.map((result) => result.success), [false, true]);
      expect(results.first.statusCode, isNull);
      expect(results.first.error, contains('TimeoutException'));
    },
  );

  test('without a timeout, an upload waits on such a server', () async {
    final upload = _Servers()
        .blossom(responseTimeout: null)
        .uploadBlob(data: _blob, serverUrls: ['https://deaf.example']);

    var over = false;
    upload.done.whenComplete(() => over = true).ignore();
    await Future<void>.delayed(_slow);
    expect(over, isFalse);

    upload.abort();
    await expectLater(
      upload.done,
      throwsA(isA<http.RequestAbortedException>()),
    );
  });

  test('a mirror waits past the timeout for its answer', () async {
    final results = await _Servers().blossom().mirrorToServers(
      blossomUrl: Uri.parse('https://b.example/$_hash'),
      targetServerUrls: ['https://slow.example'],
    );

    expect(results.single.success, isTrue);
  });

  test('an upload goes to a server that never said what it takes', () async {
    final servers = _Servers();

    final results = await servers
        .blossom()
        .uploadBlob(data: _blob, serverUrls: ['https://unsure.example'])
        .done;

    expect(results.single.success, isTrue);
    expect(servers.requests, ['OPTIONS unsure.example', 'PUT unsure.example']);
  });

  test('a responseTimeout and a blossomRepository cannot go together', () {
    expect(
      () => Blossom(
        responseTimeout: _timeout,
        blossomRepository: _NoRepository(),
      ),
      throwsArgumentError,
    );
  });
}

class _NoRepository implements BlossomRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
