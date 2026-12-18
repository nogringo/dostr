import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

final _blob = Uint8List.fromList(utf8.encode('a blob worth paying for'));
final _hash = sha256.convert(_blob).toString();
const _server = 'https://paid.example';
const _cashuRequest = 'creqA-request';
const _invoice = 'lnbc-invoice';

/// A server that wants every request paid: a 402 naming how [BUD-07], until
/// the request carries the `X-Cashu` token or the `X-Lightning` preimage.
/// With [authRefusal], it first wants an authorization.
class _PaidServer {
  final bool authRefusal;
  final requests = <http.Request>[];

  _PaidServer({this.authRefusal = false});

  late final client = MockClient((request) async {
    if (request.method == 'OPTIONS') return http.Response('', 404);
    requests.add(request);
    if (authRefusal && !request.headers.containsKey('authorization')) {
      return http.Response('', 401);
    }
    if (request.headers['x-cashu'] != 'cashuB-token' &&
        request.headers['x-lightning'] != 'preimage') {
      return http.Response(
        '',
        402,
        headers: {
          'x-cashu': _cashuRequest,
          'x-lightning': _invoice,
          'x-reason': 'Storage is paid',
        },
      );
    }
    if (request.method == 'GET') return http.Response.bytes(_blob, 200);
    return http.Response(
      jsonEncode({'url': '$_server/$_hash', 'sha256': _hash}),
      200,
    );
  });

  Blossom blossom(BlossomPaymentHandler? paymentHandler) => Blossom(
    httpClient: client,
    signerFactory: const Bip340SignerFactory(),
    paymentHandler: paymentHandler,
  );

  List<String> get sent => [
    for (final request in requests) '${request.method} ${request.url.path}',
  ];
}

void main() {
  test('a download a server wants paid is sent again with the proof', () async {
    final server = _PaidServer();
    final asked = <BlossomPaymentRequest>[];

    final blob = await server
        .blossom((request) async {
          asked.add(request);
          return const BlossomPayment.cashu('cashuB-token');
        })
        .getBlob(sha256: _hash, serverUrls: [_server]);

    expect(blob.data, _blob);
    expect(server.sent, ['GET /$_hash', 'GET /$_hash']);
    expect(server.requests.last.headers['x-cashu'], 'cashuB-token');

    final request = asked.single;
    expect(request.serverUrl, _server);
    expect(request.method, 'GET');
    expect(request.url, Uri.parse('$_server/$_hash'));
    expect(request.cashu, _cashuRequest);
    expect(request.lightning, _invoice);
    expect(request.reason, 'Storage is paid');
  });

  test(
    'an upload paid with Lightning replays its body with the preimage',
    () async {
      final server = _PaidServer();

      final results = await server
          .blossom((_) async => const BlossomPayment.lightning('preimage'))
          .uploadBlob(data: _blob, serverUrls: [_server])
          .done;

      expect(results.single.success, isTrue);
      expect(server.sent, ['PUT /upload', 'PUT /upload']);
      expect(server.requests.last.headers['x-lightning'], 'preimage');
      expect(server.requests.last.bodyBytes, _blob);
    },
  );

  test('a paid request keeps the authorization the server asked for', () async {
    final server = _PaidServer(authRefusal: true);
    final signer = const Bip340SignerFactory().createWithNewKeyPair();

    final blob = await server
        .blossom((_) async => const BlossomPayment.cashu('cashuB-token'))
        .getBlob(
          sha256: _hash,
          serverUrls: [_server],
          auth: AuthPolicy.allow(signer),
        );

    expect(blob.data, _blob);
    expect(server.requests, hasLength(3));
    expect(server.requests.last.headers, contains('authorization'));
    expect(server.requests.last.headers['x-cashu'], 'cashuB-token');
  });

  test(
    'without a payment handler, a server that wants paying refused',
    () async {
      final server = _PaidServer();

      await expectLater(
        server.blossom(null).getBlob(sha256: _hash, serverUrls: [_server]),
        throwsA(
          isA<BlossomRequestException>().having(
            (e) => e.errors.values.single,
            'error',
            isA<HttpRequestException>().having(
              (e) => e.statusCode,
              'statusCode',
              402,
            ),
          ),
        ),
      );
      expect(server.sent, ['GET /$_hash']);
    },
  );

  test('a payment handler that gives up leaves the refusal', () async {
    final server = _PaidServer();

    final results = await server
        .blossom((_) async => null)
        .uploadBlob(data: _blob, serverUrls: [_server])
        .done;

    expect(results.single.success, isFalse);
    expect(results.single.statusCode, 402);
    expect(results.single.reason, 'Storage is paid');
    expect(server.sent, ['PUT /upload']);
  });

  test('a proof the server refuses is not paid for twice', () async {
    final server = _PaidServer();
    var asked = 0;

    await expectLater(
      server
          .blossom((_) async {
            asked++;
            return const BlossomPayment.cashu('a spent token');
          })
          .getBlob(sha256: _hash, serverUrls: [_server]),
      throwsA(isA<BlossomRequestException>()),
    );

    expect(asked, 1);
    expect(server.sent, ['GET /$_hash', 'GET /$_hash']);
  });

  test('a check that says payment is required pays nothing', () async {
    final server = _PaidServer();
    var asked = 0;
    final blossom = server.blossom((_) async {
      asked++;
      return const BlossomPayment.cashu('cashuB-token');
    });

    final checks = await blossom.checkUpload(
      sha256: _hash,
      contentLength: _blob.length,
      serverUrls: [_server],
    );
    await expectLater(
      blossom.checkBlob(sha256: _hash, serverUrls: [_server]),
      throwsA(isA<BlossomRequestException>()),
    );

    expect(checks.single.statusCode, 402);
    expect(asked, 0);
  });

  test('a payment handler and a blossomRepository cannot go together', () {
    expect(
      () => Blossom(
        paymentHandler: (_) async => null,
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
