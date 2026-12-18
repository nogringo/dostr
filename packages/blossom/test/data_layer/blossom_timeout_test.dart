import 'dart:async';
import 'dart:convert';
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

/// Servers of which `silent.example` never answers, `unsure.example` never
/// answers an `OPTIONS`, `slow.example` answers after [_slow], and any other
/// at once. A `GET` is answered with [_blob],
/// its second half [tail] after the first, and a write with [_descriptor].
class _Servers {
  final Duration? tail;
  final requests = <String>[];

  _Servers({this.tail});

  late final client = MockClient.streaming((request, _) async {
    final host = request.url.host;
    requests.add('${request.method} $host');
    if (host == 'silent.example' ||
        (host == 'unsure.example' && request.method == 'OPTIONS')) {
      return Completer<http.StreamedResponse>().future;
    }
    if (host == 'slow.example') await Future<void>.delayed(_slow);

    if (request.method == 'OPTIONS') {
      return http.StreamedResponse(const Stream.empty(), 404);
    }
    if (request.method != 'GET') {
      return http.StreamedResponse(Stream.value(utf8.encode(_descriptor)), 201);
    }
    final half = _blob.length ~/ 2;
    return http.StreamedResponse(() async* {
      yield _blob.sublist(0, half);
      if (tail case final tail?) await Future<void>.delayed(tail);
      yield _blob.sublist(half);
    }(), 200);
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
      tail: _slow,
    ).blossom().getBlob(sha256: _hash, serverUrls: ['https://b.example']);

    expect(blob.data, _blob);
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
    final results = await _Servers().blossom().uploadBlob(
      data: _blob,
      serverUrls: ['https://slow.example'],
    );

    expect(results.single.success, isTrue);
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

    final results = await servers.blossom().uploadBlob(
      data: _blob,
      serverUrls: ['https://unsure.example'],
    );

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
