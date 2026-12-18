import 'dart:convert';
import 'dart:typed_data';

import 'package:dostr_accounts/dostr_accounts.dart';
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:test/test.dart';

import '../../mocks/blossom_for_accounts.dart';
import '../../mocks/mock_blossom_server.dart';

const int policyPort = 30040;

NostrSigner _signable(KeyPair keyPair) => Bip340Signer(keyPair.privateKey);

NostrSigner _watchOnly(KeyPair keyPair) =>
    Bip340Signer.readOnly(keyPair.publicKey);

void main() {
  late MockBlossomServer server;
  late Blossom client;
  late NostrSigner loggedIn;
  late NostrSigner other;
  late String serverUrl;

  setUp(() async {
    server = MockBlossomServer(port: policyPort, authRefusalStatus: 401);
    await server.start();
    serverUrl = 'http://localhost:$policyPort';

    final key = Bip340.generateKeyPair();
    loggedIn = _signable(key);
    other = _signable(Bip340.generateKeyPair());

    final accounts = Accounts(const Bip340SignerFactory());
    accounts.loginPrivateKey(privkey: key.privateKey);
    client = blossomFor(accounts);
  });

  tearDown(() async => server.stop());

  Future<String> seed(String content) async {
    final uploaded = await client
        .uploadBlob(
          data: Uint8List.fromList(utf8.encode(content)),
          serverUrls: [serverUrl],
        )
        .done;
    expect(uploaded.first.success, true);
    server.clearRequests();
    return uploaded.first.descriptor!.sha256;
  }

  group('on a server that demands an identity', () {
    late String sha256;

    setUp(() async {
      sha256 = await seed('private blob');
      server.requireAuthForReads = true;
    });

    test('never() stays anonymous and is simply not served', () async {
      await expectLater(
        client.getBlob(
          sha256: sha256,
          serverUrls: [serverUrl],
          auth: const AuthPolicy.never(),
        ),
        throwsA(isA<Exception>()),
      );

      expect(server.countRequests(hasAuth: true), 0);
    });

    test('allow() reveals the identity only once asked', () async {
      final blob = await client.getBlob(
        sha256: sha256,
        serverUrls: [serverUrl],
        auth: AuthPolicy.allow(other),
      );

      expect(utf8.decode(blob.data), 'private blob');

      final gets = server.requests.where((r) => r.method == 'GET').toList();
      expect(gets, hasLength(2));
      expect(gets.first.hasAuth, false);
      expect(gets.last.authPubkey, other.publicKey);
    });

    test('require() reveals it from the start', () async {
      await client.getBlob(
        sha256: sha256,
        serverUrls: [serverUrl],
        auth: AuthPolicy.require(other),
      );

      final gets = server.requests.where((r) => r.method == 'GET').toList();
      expect(gets, hasLength(1));
      expect(gets.single.authPubkey, other.publicKey);
    });

    test('the authorization it signs is short lived', () async {
      await client.getBlob(
        sha256: sha256,
        serverUrls: [serverUrl],
        auth: AuthPolicy.require(other),
      );

      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      expect(
        server.requests.single.authExpiration,
        inInclusiveRange(now, now + defaultBlossomAuthExpiration.inSeconds),
      );
    });

    test('the authorization lasts as long as the constructor says', () async {
      final accounts = Accounts(const Bip340SignerFactory());
      final shortLived = Blossom(
        accounts: accounts,
        signerFactory: const Bip340SignerFactory(),
        getUserServerList: (_) async => null,
        authExpiration: const Duration(seconds: 42),
      );

      await shortLived.getBlob(
        sha256: sha256,
        serverUrls: [serverUrl],
        auth: AuthPolicy.require(other),
      );

      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      expect(
        server.requests.single.authExpiration,
        inInclusiveRange(now + 40, now + 42),
      );
    });

    test('require() with an account that cannot sign sends nothing', () async {
      final watcher = _watchOnly(Bip340.generateKeyPair());

      await expectLater(
        client.getBlob(
          sha256: sha256,
          serverUrls: [serverUrl],
          auth: AuthPolicy.require(watcher),
        ),
        throwsA(isA<BlossomAuthUnavailableException>()),
      );

      expect(
        server.requests,
        isEmpty,
        reason: 'going out bare is what require() rules out',
      );
    });

    test(
      'allow() with an account that cannot sign behaves as never()',
      () async {
        final watcher = _watchOnly(Bip340.generateKeyPair());

        await expectLater(
          client.getBlob(
            sha256: sha256,
            serverUrls: [serverUrl],
            auth: AuthPolicy.allow(watcher),
          ),
          throwsA(isA<Exception>()),
        );

        expect(server.countRequests(hasAuth: true), 0);
      },
    );
  });

  group('on a server that never asks', () {
    test('allow() never reveals the identity', () async {
      final sha256 = await seed('public blob');

      await client.getBlob(
        sha256: sha256,
        serverUrls: [serverUrl],
        auth: AuthPolicy.allow(other),
      );

      expect(server.countRequests(hasAuth: true), 0);
      expect(server.countRequests(method: 'GET'), 1);
    });
  });

  group('an upload', () {
    test(
      'authorises as the account auth names, not the logged-in one',
      () async {
        final data = Uint8List.fromList(utf8.encode('mine to attribute'));

        await client
            .uploadBlob(
              data: data,
              serverUrls: [serverUrl],
              auth: AuthPolicy.require(other),
            )
            .done;

        final puts = server.requests.where((r) => r.method == 'PUT').toList();
        expect(puts.single.authPubkey, other.publicKey);
        expect(puts.single.authPubkey, isNot(loggedIn.publicKey));
      },
    );

    test('under never() sends no authorization at all', () async {
      final data = Uint8List.fromList(utf8.encode('anonymous upload'));

      await client
          .uploadBlob(
            data: data,
            serverUrls: [serverUrl],
            auth: const AuthPolicy.never(),
          )
          .done;

      expect(server.countRequests(method: 'PUT', hasAuth: true), 0);
    });
  });

  group('a streamed download', () {
    late MockBlossomServer refusing;
    late Blossom refusingClient;
    late NostrSigner refusingOther;

    setUp(() async {
      refusing = MockBlossomServer(
        port: policyPort + 1,
        authRefusalStatus: 401,
      );
      await refusing.start();

      final key = Bip340.generateKeyPair();
      refusingOther = _signable(Bip340.generateKeyPair());
      final accounts = Accounts(const Bip340SignerFactory());
      accounts.loginPrivateKey(privkey: key.privateKey);
      refusingClient = blossomFor(accounts);
    });

    tearDown(() async => refusing.stop());

    test('pays the refusal once for the whole stream', () async {
      final url = 'http://localhost:${refusing.port}';
      final data = Uint8List.fromList(utf8.encode('a' * 64));

      final uploaded = await refusingClient
          .uploadBlob(data: data, serverUrls: [url])
          .done;
      final sha256 = uploaded.first.descriptor!.sha256;
      refusing.clearRequests();
      refusing.requireAuthForReads = true;

      final stream = await refusingClient.getBlobStream(
        sha256: sha256,
        serverUrls: [url],
        auth: AuthPolicy.allow(refusingOther),
      );
      final chunks = await stream.data.toList();

      expect(chunks.map(utf8.decode).join(), utf8.decode(data));
      expect(
        refusing.countRequests(hasAuth: false),
        1,
        reason: 'only the very first request should go out bare',
      );
      expect(refusing.signedEventIds, hasLength(1));
    });
  });

  group('a report', () {
    late String sha256;

    setUp(() async => sha256 = await seed('reported blob'));

    Future<void> report({AuthPolicy? auth, String? to}) => client.report(
      sha256: sha256,
      eventId: 'e' * 64,
      reportType: 'malware',
      reportMsg: 'this blob is malware',
      serverUrl: to ?? serverUrl,
      auth: auth,
    );

    test('names the account auth points at', () async {
      await report(auth: AuthPolicy.require(other));

      expect(server.reports.single['pubkey'], other.publicKey);
    });

    test('under never() is signed by a throwaway key', () async {
      await report(auth: const AuthPolicy.never());

      expect(server.reports.single['pubkey'], isNot(loggedIn.publicKey));
      expect(server.reports.single['pubkey'], isNot(other.publicKey));
    });

    test(
      'under require() with an account that cannot sign sends nothing',
      () async {
        final watcher = _watchOnly(Bip340.generateKeyPair());

        await expectLater(
          report(auth: AuthPolicy.require(watcher)),
          throwsA(isA<BlossomAuthUnavailableException>()),
        );

        expect(server.reports, isEmpty);
      },
    );

    test(
      'under allow() with an account that cannot sign stays anonymous',
      () async {
        final watcher = _watchOnly(Bip340.generateKeyPair());

        await report(auth: AuthPolicy.allow(watcher));

        expect(server.reports.single['pubkey'], isNot(loggedIn.publicKey));
        expect(server.reports.single['pubkey'], isNot(watcher.publicKey));
      },
    );

    test('without auth or handler signs with a throwaway key', () async {
      await report();

      expect(server.reports.single['pubkey'], isNot(loggedIn.publicKey));
    });

    test('names the server normalized', () async {
      await report(to: 'HTTP://LocalHost:$policyPort/');

      expect(
        server.reports.single['tags'],
        contains(equals(['server', serverUrl])),
      );
    });

    test('to a url that is not a server url sends nothing', () async {
      await expectLater(
        report(to: 'http://user@localhost:$policyPort'),
        throwsFormatException,
      );

      expect(server.reports, isEmpty);
    });
  });
}
