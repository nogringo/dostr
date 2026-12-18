import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

final _large = Uint8List(1024 * 1024);
final _largeHash = sha256.convert(_large).toString();
final _small = Uint8List.fromList(utf8.encode('a small blob'));
const _server = 'https://checking.example';

/// A server that answers `HEAD /upload` and `HEAD /media` [BUD-06], and says
/// so to `OPTIONS` when it [advertises] it.
class _CheckingServer {
  final bool advertises;
  final bool answersChecks;
  final bool pathUploads;
  final bool wantsAuth;
  final bool wantsPaid;

  /// the largest blob it takes, in bytes, null for no limit
  final int? maxSize;

  final requests = <http.Request>[];
  final discoveries = <String>[];

  _CheckingServer({
    this.advertises = true,
    this.answersChecks = true,
    this.pathUploads = false,
    this.wantsAuth = false,
    this.wantsPaid = false,
    this.maxSize,
  });

  http.Response _options(String path) {
    discoveries.add(path);
    final checked = path == '/upload' || path == '/media';
    if (checked ? !advertises : !pathUploads) return http.Response('', 404);
    final methods = checked ? 'HEAD, PUT, OPTIONS' : 'GET, HEAD, PUT, OPTIONS';
    return http.Response(
      '',
      204,
      headers: {'allow': methods, 'access-control-allow-methods': methods},
    );
  }

  late final client = MockClient((request) async {
    final path = request.url.path;
    if (request.method == 'OPTIONS') return _options(path);
    requests.add(request);
    final check = request.method == 'HEAD';
    if (check && !answersChecks) return http.Response('', 404);

    if (wantsAuth && !request.headers.containsKey('authorization')) {
      return http.Response('', 401);
    }
    if (wantsPaid && request.headers['x-cashu'] != 'cashuB-token') {
      return http.Response('', 402, headers: {'x-cashu': 'creqA-request'});
    }
    final size = check
        ? int.parse(request.headers['x-content-length']!)
        : request.bodyBytes.length;
    if (maxSize != null && size > maxSize!) {
      return http.Response('', 413, headers: {'x-reason': 'Too large'});
    }
    if (check) return http.Response('', 200);

    final hash = sha256.convert(request.bodyBytes).toString();
    return http.Response(
      jsonEncode({'url': '$_server/$hash', 'sha256': hash}),
      200,
    );
  });

  Blossom blossom([BlossomPaymentHandler? paymentHandler]) => Blossom(
    httpClient: client,
    signerFactory: const Bip340SignerFactory(),
    paymentHandler: paymentHandler,
  );

  List<String> get sent => [
    for (final request in requests) '${request.method} ${request.url.path}',
  ];

  /// how many times the body of a blob went out
  int get bodies =>
      requests.where((request) => request.bodyBytes.isNotEmpty).length;
}

Future<BlossomPayment?> _pay(BlossomPaymentRequest _) async =>
    const BlossomPayment.cashu('cashuB-token');

void main() {
  test('a large blob is described to the server before it is sent', () async {
    final server = _CheckingServer();

    final results = await server
        .blossom()
        .uploadBlob(
          data: _large,
          contentType: 'application/zip',
          serverUrls: [_server],
        )
        .done;

    expect(results.single.success, isTrue);
    expect(server.sent, ['HEAD /upload', 'PUT /upload']);
    final check = server.requests.first.headers;
    expect(check['x-sha-256'], _largeHash);
    expect(check['x-content-length'], '${_large.length}');
    expect(check['x-content-type'], 'application/zip');
    expect(check, contains('authorization'));
  });

  test('a small blob is sent at once', () async {
    final server = _CheckingServer();

    await server.blossom().uploadBlob(data: _small, serverUrls: [_server]).done;

    expect(server.sent, ['PUT /upload']);
    expect(server.discoveries, isNot(contains('/upload')));
  });

  test('a server is asked once what it answers', () async {
    final server = _CheckingServer();
    final blossom = server.blossom();

    await blossom.uploadBlob(data: _large, serverUrls: [_server]).done;
    await blossom.uploadBlob(data: _large, serverUrls: [_server]).done;

    expect(server.discoveries.where((path) => path == '/upload'), hasLength(1));
    expect(server.sent.where((sent) => sent == 'HEAD /upload'), hasLength(2));
  });

  test('a server that does not say it answers is not asked', () async {
    final server = _CheckingServer(advertises: false);

    final results = await server
        .blossom()
        .uploadBlob(data: _large, serverUrls: [_server])
        .done;

    expect(results.single.success, isTrue);
    expect(server.sent, ['PUT /upload']);
  });

  test('a server that says it answers and does not is sent the blob', () async {
    final server = _CheckingServer(answersChecks: false);

    final results = await server
        .blossom()
        .uploadBlob(data: _large, serverUrls: [_server])
        .done;

    expect(results.single.success, isTrue);
    expect(server.sent, ['HEAD /upload', 'PUT /upload']);
  });

  test('a blob the server would refuse is not sent', () async {
    final server = _CheckingServer(maxSize: 1024);

    final results = await server
        .blossom()
        .uploadBlob(data: _large, serverUrls: [_server])
        .done;

    expect(server.sent, ['HEAD /upload']);
    final result = results.single;
    expect(result.success, isFalse);
    expect(result.statusCode, 413);
    expect(result.reason, 'Too large');
  });

  test('a payment is made before the body goes out, which goes once', () async {
    final server = _CheckingServer(wantsPaid: true);
    final asked = <BlossomPaymentRequest>[];

    final results = await server
        .blossom((request) {
          asked.add(request);
          return _pay(request);
        })
        .uploadBlob(data: _large, serverUrls: [_server])
        .done;

    expect(results.single.success, isTrue);
    expect(server.sent, ['HEAD /upload', 'PUT /upload']);
    expect(server.bodies, 1);
    expect(server.requests.last.headers['x-cashu'], 'cashuB-token');
    expect(asked.single.method, 'PUT');
    expect(asked.single.url, Uri.parse('$_server/upload'));
    expect(asked.single.cashu, 'creqA-request');
  });

  test('a payment names the path a BUD-13 upload goes to', () async {
    final server = _CheckingServer(wantsPaid: true, pathUploads: true);
    final asked = <BlossomPaymentRequest>[];

    await server
        .blossom((request) {
          asked.add(request);
          return _pay(request);
        })
        .uploadBlob(data: _large, serverUrls: [_server])
        .done;

    expect(server.sent, ['HEAD /upload', 'PUT /$_largeHash']);
    expect(asked.single.url, Uri.parse('$_server/$_largeHash'));
  });

  test('without a payment handler, a paid upload sends no body', () async {
    final server = _CheckingServer(wantsPaid: true);

    final results = await server
        .blossom()
        .uploadBlob(data: _large, serverUrls: [_server])
        .done;

    expect(server.sent, ['HEAD /upload']);
    expect(results.single.success, isFalse);
    expect(results.single.statusCode, 402);
  });

  test('under allow(), the refusal costs no body', () async {
    final server = _CheckingServer(wantsAuth: true);
    final signer = const Bip340SignerFactory().createWithNewKeyPair();

    final results = await server
        .blossom()
        .uploadBlob(
          data: _large,
          serverUrls: [_server],
          auth: AuthPolicy.allow(signer),
        )
        .done;

    expect(results.single.success, isTrue);
    expect(server.sent, ['HEAD /upload', 'HEAD /upload', 'PUT /upload']);
    expect(server.bodies, 1);
    expect(server.requests.first.headers, isNot(contains('authorization')));
    expect(server.requests.last.headers, contains('authorization'));
  });

  test('an authorization then a payment still send one body', () async {
    final server = _CheckingServer(wantsAuth: true, wantsPaid: true);
    final signer = const Bip340SignerFactory().createWithNewKeyPair();

    final results = await server
        .blossom(_pay)
        .uploadBlob(
          data: _large,
          serverUrls: [_server],
          auth: AuthPolicy.allow(signer),
        )
        .done;

    expect(results.single.success, isTrue);
    expect(server.sent, ['HEAD /upload', 'HEAD /upload', 'PUT /upload']);
    expect(server.bodies, 1);
    expect(server.requests.last.headers, contains('authorization'));
    expect(server.requests.last.headers['x-cashu'], 'cashuB-token');
  });

  test('under never(), a server that wants an identity gets no body', () async {
    final server = _CheckingServer(wantsAuth: true);

    final results = await server
        .blossom()
        .uploadBlob(
          data: _large,
          serverUrls: [_server],
          auth: const AuthPolicy.never(),
        )
        .done;

    expect(server.sent, ['HEAD /upload']);
    expect(results.single.success, isFalse);
    expect(results.single.statusCode, 401);
  });

  test('a media upload asks /media', () async {
    final server = _CheckingServer();

    await server
        .blossom()
        .uploadBlob(
          data: _large,
          serverUrls: [_server],
          serverMediaOptimisation: true,
        )
        .done;

    expect(server.discoveries, ['/media']);
    expect(server.sent, ['HEAD /media', 'PUT /media']);
  });
}
