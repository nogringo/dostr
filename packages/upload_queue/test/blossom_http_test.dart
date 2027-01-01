import 'dart:typed_data';

import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_upload_queue/src/blossom_http.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  test('isUploadDenial leaves out acks, refusals and unavailable servers', () {
    bool denial(int? status) =>
        BlossomAnswer(statusCode: status).isUploadDenial;

    for (final status in [302, 400, 401, 402, 403, 404, 405, 409, 500, 507]) {
      expect(denial(status), isTrue, reason: '$status');
    }
    for (final status in [null, 200, 413, 415, 429, 502, 503, 504]) {
      expect(denial(status), isFalse, reason: '$status');
    }
    expect(
      const BlossomAnswer(statusCode: 409, hashMismatch: true).isUploadDenial,
      isFalse,
    );
  });

  test(
    'upload cuts the large chunks of a body, and counts each piece',
    () async {
      const max = 64 * 1024;
      final blob = Uint8List.fromList([
        for (var i = 0; i < 3 * max + 7; i++) i % 251,
      ]);
      final bodies = {'bytes': blob, 'a plain list': List<int>.of(blob)};
      for (final MapEntry(key: name, value: chunk) in bodies.entries) {
        final taken = <List<int>>[];
        final progress = <int>[];
        final answer = await upload(
          MockClient.streaming((request, body) async {
            await body.forEach(taken.add);
            return http.StreamedResponse(const Stream.empty(), 200);
          }),
          BlossomServerUrl.tryParse('https://a')!,
          body: Stream.fromIterable([
            [1, 2, 3],
            chunk,
          ]),
          size: 3 + chunk.length,
          sha256: 'f' * 64,
          authorization: 'Nostr x',
          path: false,
          onProgress: progress.add,
        );

        expect(answer.isSuccess, isTrue, reason: name);
        expect([for (final t in taken) t.length], [3, max, max, max, 7]);
        expect(taken.skip(1).expand((t) => t), blob, reason: name);
        expect(progress, [
          3,
          3 + max,
          3 + 2 * max,
          3 + 3 * max,
          3 + 3 * max + 7,
        ]);
      }
    },
  );

  group('retryDelay', () {
    final now = DateTime.utc(2015, 10, 21, 7, 27).millisecondsSinceEpoch;

    test('reads seconds', () {
      expect(retryDelay('120', now), const Duration(seconds: 120));
      expect(retryDelay(' 0 ', now), Duration.zero);
    });

    test('reads an HTTP date, from now', () {
      expect(
        retryDelay('Wed, 21 Oct 2015 07:28:00 GMT', now),
        const Duration(minutes: 1),
      );
      expect(retryDelay('Wed, 21 Oct 2015 07:00:00 GMT', now), Duration.zero);
    });

    test('gives null for what it cannot read', () {
      for (final value in [null, '', 'soon', '-5', '+5', '0x10', '1.5']) {
        expect(retryDelay(value, now), isNull, reason: '$value');
      }
      expect(retryDelay('Wed, 21 Foo 2015 07:28:00 GMT', now), isNull);
    });

    test('caps a huge number of seconds', () {
      expect(retryDelay('9' * 30, now), const Duration(seconds: 0x100000000));
    });
  });
}
