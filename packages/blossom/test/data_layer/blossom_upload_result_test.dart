import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:dostr_blossom/src/data_layer/io/file_io_platform.dart';
import 'package:dostr_blossom/src/data_layer/repositories/blossom/http_blossom_repository.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

final _blob = utf8.encode('the blob that was sent');
final _hash = sha256.convert(_blob).toString();
final _otherHash = sha256.convert(utf8.encode('another blob')).toString();
final _a = BlossomServerUrl.parse('https://a.example');
final _b = BlossomServerUrl.parse('https://b.example');

String _descriptor(String host, String hash) =>
    jsonEncode({'url': 'https://$host/$hash', 'sha256': hash});

/// Uploads [_blob] to [_a] then [_b], each host answering 200 with the body
/// [answers] gives it, and a descriptor of the blob otherwise.
Future<List<BlobUploadResult>> _upload(
  Map<String, String> answers, {
  UploadStrategy strategy = UploadStrategy.firstSuccess,
  bool media = false,
  List<String>? requests,
}) async {
  final repo = HttpBlossomRepository(
    client: MockClient((request) async {
      final host = request.url.host;
      requests?.add('${request.method} $host${request.url.path}');
      if (request.method == 'OPTIONS') return http.Response('', 404);
      return http.Response(answers[host] ?? _descriptor(host, _hash), 200);
    }),
    fileIO: createFileIO(),
  );
  final done = await repo
      .uploadBlob(
        sha256: _hash,
        dataStreamFactory: () => Stream.value(_blob),
        contentLength: _blob.length,
        authorization: const BlossomAuthorization.none(),
        serverUrls: [_a, _b],
        strategy: strategy,
        serverMediaOptimisation: media,
      )
      .last;
  return done.completedUploads;
}

void main() {
  for (final body in ['', 'ok', '[]', '{}', '{"sha256": "$_hash"}']) {
    test('an upload answered 200 with "$body" failed', () async {
      final results = await _upload({'a.example': body});

      expect(results.map((result) => result.serverUrl), [_a, _b]);
      expect(results.first.success, isFalse);
      expect(results.first.statusCode, 200);
      expect(results.first.descriptor, isNull);
      expect(results.first.error, contains('without describing the blob'));
      expect(results.last.success, isTrue);
    });
  }

  test('an upload answered with another blob failed', () async {
    final results = await _upload({
      'a.example': _descriptor('a.example', _otherHash),
    });

    expect(results.first.success, isFalse);
    expect(results.first.error, contains(_otherHash));
    expect(results.last.success, isTrue);
  });

  test('a hash answered in capitals is the same blob', () async {
    final results = await _upload({
      'a.example': _descriptor('a.example', _hash.toUpperCase()),
    });

    expect(results.single.success, isTrue);
  });

  test('a media upload is answered with another blob', () async {
    final results = await _upload({
      'a.example': _descriptor('a.example', _otherHash),
    }, media: true);

    expect(results.single.success, isTrue);
    expect(results.single.descriptor!.sha256, _otherHash);
  });

  test('a media upload answered without a blob failed', () async {
    final results = await _upload({'a.example': '{}'}, media: true);

    expect(results.first.success, isFalse);
    expect(results.last.success, isTrue);
  });

  test('every server at once checks its own answer', () async {
    final results = await _upload({
      'b.example': _descriptor('b.example', _otherHash),
    }, strategy: UploadStrategy.allSimultaneous);

    expect(
      {for (final result in results) result.serverUrl: result.success},
      {_a: true, _b: false},
    );
  });

  test('a server whose answer names no blob is not mirrored from', () async {
    final requests = <String>[];
    final results = await _upload(
      {'a.example': '{}'},
      strategy: UploadStrategy.mirrorAfterSuccess,
      requests: requests,
    );

    expect(results.map((result) => result.success), [false, true]);
    expect(requests.where((request) => request.endsWith('/mirror')), isEmpty);
  });
}
