import 'dart:async';
import 'dart:convert';

import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

final _first = 'ab' * 32;
final _second = 'cd' * 32;
final _owner = 'ef' * 32;

Map<String, dynamic> _token(http.Request request) => jsonDecode(
  utf8.decode(
    base64Url.decode(
      base64Url.normalize(
        request.headers['authorization']!.substring('Nostr '.length),
      ),
    ),
  ),
);

List<String> _tags(Map<String, dynamic> event, String name) => [
  for (final tag in event['tags'] as List)
    if (tag[0] == name) tag[1] as String,
];

/// Servers that have every blob, and serve it only to who authorises.
class _PrivateServers {
  final requests = <http.Request>[];

  late final client = MockClient((request) async {
    requests.add(request);
    return http.Response(
      '',
      request.headers.containsKey('authorization') ? 200 : 401,
    );
  });

  Blossom blossom({
    Duration authExpiration = defaultBlossomAuthExpiration,
    Map<String, List<String>> lists = const {},
  }) => Blossom(
    httpClient: client,
    authExpiration: authExpiration,
    getUserServerList: (pubkey) async => lists[pubkey],
  );

  /// the tokens the servers were sent, oldest first
  List<Map<String, dynamic>> get tokens => [
    for (final request in requests)
      if (request.headers.containsKey('authorization')) _token(request),
  ];

  Set<String> get signatures => {for (final token in tokens) token['id']};
}

/// Signs as a new key, and counts how often it was asked to.
class _CountingSigner implements NostrSigner {
  final _signer = const Bip340SignerFactory().createWithNewKeyPair();
  var asked = 0;

  @override
  String get publicKey => _signer.publicKey;

  @override
  bool get canSign => true;

  @override
  Future<Nip01Event> sign(Nip01Event event) {
    asked++;
    return _signer.sign(event);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Declines every signature once [answer] completes, as a user closing the
/// prompt of a remote signer.
class _DecliningSigner implements NostrSigner {
  final answer = Completer<void>();
  var asked = 0;

  @override
  String get publicKey => _owner;

  @override
  bool get canSign => true;

  @override
  Future<Nip01Event> sign(Nip01Event event) async {
    asked++;
    await answer.future;
    throw SignerRequestCancelledException('request-$asked');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _PrivateServers servers;
  late _CountingSigner signer;

  setUp(() {
    servers = _PrivateServers();
    signer = _CountingSigner();
  });

  test('an authorization for any blob names its servers and no blob', () async {
    await servers.blossom().checkBlob(
      sha256: _first,
      serverUrls: ['https://a.example'],
      auth: AuthPolicy.require(signer),
      authForAnyBlob: true,
    );

    final token = servers.tokens.single;
    expect(_tags(token, 't'), ['get']);
    expect(_tags(token, 'x'), isEmpty);
    expect(_tags(token, 'server'), ['a.example']);
  });

  test('the reads that follow send it again', () async {
    final blossom = servers.blossom();

    for (final hash in [_first, _second, _first]) {
      await blossom.checkBlob(
        sha256: hash,
        serverUrls: ['https://a.example'],
        auth: AuthPolicy.require(signer),
        authForAnyBlob: true,
      );
    }

    expect(signer.asked, 1);
    expect(servers.tokens, hasLength(3));
    expect(servers.signatures, hasLength(1));
  });

  test('reads asked for at once wait on one signature', () async {
    final blossom = servers.blossom();

    await Future.wait([
      for (final hash in [_first, _second])
        blossom.getBlobStream(
          sha256: hash,
          serverUrls: ['https://a.example'],
          auth: AuthPolicy.require(signer),
          authForAnyBlob: true,
        ),
    ]);

    expect(signer.asked, 1);
  });

  test('without it, each read signs for its blob', () async {
    final blossom = servers.blossom();

    for (final hash in [_first, _second]) {
      await blossom.checkBlob(
        sha256: hash,
        serverUrls: ['https://a.example'],
        auth: AuthPolicy.require(signer),
      );
    }

    expect(signer.asked, 2);
    expect(
      [for (final token in servers.tokens) _tags(token, 'x').single],
      [_first, _second],
    );
  });

  test('other servers are never sent it', () async {
    final blossom = servers.blossom();
    Future<void> read(List<String> serverUrls) => blossom.checkBlob(
      sha256: _first,
      serverUrls: serverUrls,
      auth: AuthPolicy.require(signer),
      authForAnyBlob: true,
    );

    await read(['https://a.example']);
    await read(['https://b.example']);
    await read(['https://b.example', 'https://a.example']);
    await read(['https://A.example/']);

    expect(signer.asked, 3);
    expect(
      [for (final token in servers.tokens) _tags(token, 'server')],
      [
        ['a.example'],
        ['b.example'],
        ['b.example', 'a.example'],
        ['a.example'],
      ],
    );
    expect(servers.tokens.first['id'], servers.tokens.last['id']);
  });

  test('another identity signs its own', () async {
    final blossom = servers.blossom();
    final other = _CountingSigner();

    for (final account in [signer, other, signer]) {
      await blossom.checkBlob(
        sha256: _first,
        serverUrls: ['https://a.example'],
        auth: AuthPolicy.require(account),
        authForAnyBlob: true,
      );
    }

    expect(signer.asked, 1);
    expect(other.asked, 1);
    expect(
      [for (final token in servers.tokens) token['pubkey']],
      [signer.publicKey, other.publicKey, signer.publicKey],
    );
  });

  test('one that expired is signed again', () async {
    // shorter than the leeway left to a server whose clock runs ahead
    final blossom = servers.blossom(
      authExpiration: const Duration(seconds: 10),
    );

    for (final hash in [_first, _second]) {
      await blossom.checkBlob(
        sha256: hash,
        serverUrls: ['https://a.example'],
        auth: AuthPolicy.require(signer),
        authForAnyBlob: true,
      );
    }

    expect(signer.asked, 2);
  });

  test(
    'under allow(), each read still asks bare first, and signs once',
    () async {
      final blossom = servers.blossom();

      for (final hash in [_first, _second]) {
        await blossom.checkBlob(
          sha256: hash,
          serverUrls: ['https://a.example'],
          auth: AuthPolicy.allow(signer),
          authForAnyBlob: true,
        );
      }

      expect(signer.asked, 1);
      expect(
        [
          for (final request in servers.requests)
            request.headers.containsKey('authorization'),
        ],
        [false, true, false, true],
      );
    },
  );

  test('a read that moves on to a server list keeps one for those servers '
      'too', () async {
    final client = MockClient(
      (request) async => http.Response(
        '',
        request.url.host == 'b.example' &&
                request.headers.containsKey('authorization')
            ? 200
            : 404,
      ),
    );
    final blossom = Blossom(
      httpClient: client,
      getUserServerList: (_) async => ['https://b.example'],
    );

    for (final hash in [_first, _second]) {
      await blossom.checkBlob(
        sha256: hash,
        serverUrls: ['https://a.example'],
        pubkeyToFetchUserServerList: _owner,
        auth: AuthPolicy.require(signer),
        authForAnyBlob: true,
      );
    }

    expect(signer.asked, 2, reason: 'one for a.example, one for b.example');
  });

  test('a signature the user declined fails the reads that waited on it, '
      'and the next read asks again', () async {
    final blossom = servers.blossom();
    final declining = _DecliningSigner();
    Future<String> read(String hash) => blossom.checkBlob(
      sha256: hash,
      serverUrls: ['https://a.example'],
      auth: AuthPolicy.require(declining),
      authForAnyBlob: true,
    );

    final waiting = [
      for (final hash in [_first, _second])
        expectLater(
          read(hash),
          throwsA(isA<SignerRequestCancelledException>()),
        ),
    ];
    await pumpEventQueue();
    declining.answer.complete();
    await Future.wait(waiting);
    expect(declining.asked, 1);

    await expectLater(
      read(_first),
      throwsA(isA<SignerRequestCancelledException>()),
    );
    expect(declining.asked, 2);
    expect(servers.requests, isEmpty);
  });

  test('Files hands it down', () async {
    final files = Files(servers.blossom());

    await files.checkUrl(
      url: 'https://a.example/$_first.pdf',
      auth: AuthPolicy.require(signer),
      authForAnyBlob: true,
    );
    await files.checkUrl(
      url: 'https://a.example/$_second.pdf',
      auth: AuthPolicy.require(signer),
      authForAnyBlob: true,
    );

    expect(signer.asked, 1);
    expect(_tags(servers.tokens.last, 'x'), isEmpty);
  });
}
