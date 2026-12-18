import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

const _refusing = 'https://refusing.example';
const _unreachable = 'https://unreachable.example';
final _hash = 'ab' * 32;

/// One server refuses every request with a 403 and a reason, the other gives
/// no answer.
Blossom _blossom() => Blossom(
  signerFactory: const Bip340SignerFactory(),
  httpClient: MockClient((request) async {
    if (request.url.host == 'unreachable.example') {
      throw http.ClientException('No route to host', request.url);
    }
    return http.Response('', 403, headers: {'x-reason': 'Not your blob'});
  }),
);

void main() {
  test('a refused deletion gives its status and its reason', () async {
    final uploader = const Bip340SignerFactory().createWithNewKeyPair();

    final results = await _blossom().deleteBlob(
      sha256: _hash,
      serverUrls: [_refusing, _unreachable],
      auth: AuthPolicy.require(uploader),
    );

    final refused = results.first;
    expect(refused.success, isFalse);
    expect(refused.statusCode, 403);
    expect(refused.reason, 'Not your blob');

    final unanswered = results.last;
    expect(unanswered.success, isFalse);
    expect(unanswered.statusCode, isNull);
    expect(unanswered.reason, isNull);
    expect(unanswered.error, contains('No route to host'));
  });

  test('a refused report throws the answer of the server', () async {
    await expectLater(
      _blossom().report(
        sha256: _hash,
        eventId: 'cd' * 32,
        reportType: 'malware',
        reportMsg: 'this blob is malware',
        serverUrl: _refusing,
      ),
      throwsA(
        isA<HttpRequestException>()
            .having((e) => e.statusCode, 'statusCode', 403)
            .having((e) => e.headers['x-reason'], 'reason', 'Not your blob'),
      ),
    );
  });
}
