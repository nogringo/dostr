import 'package:dostr_upload_queue/src/blossom_http.dart';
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
