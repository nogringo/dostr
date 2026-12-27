import 'dart:async';
import 'dart:convert';

import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_mock_relay/dostr_mock_relay.dart';
import 'package:dostr_nip46/dostr_nip46.dart';
import 'package:test/test.dart';

import 'serve_requests_late.dart';

void main() {
  group('bunker connect', () {
    late MockRelay relay;
    late MockRemoteSigner remoteSigner;
    late RelayManager relayManager;
    late Bunkers bunkers;

    String bunkerUrl({String? secret = 's3cret'}) =>
        'bunker://${MockRemoteSigner.signerPublicKey}'
        '?relay=${relay.url}${secret == null ? '' : '&secret=$secret'}';

    bool hasSubscription(MockRelay relay) =>
        relay.openClients.any((c) => c.subscriptions.isNotEmpty);

    Future<void> subscribed(MockRelay relay) async {
      while (!hasSubscription(relay)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    Future<void> unsubscribed(MockRelay relay) async {
      while (hasSubscription(relay)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    setUp(() async {
      relay = MockRelay();
      await relay.start();
      remoteSigner = MockRemoteSigner([relay]);

      relayManager = RelayManager(
        nostrTransportFactory: webSocketTransportFactory(pingInterval: null),
      );
      bunkers = Bunkers(
        relayReqs: RelayReqs(
          relayManager: relayManager,
          eventVerifier: Bip340EventVerifier(),
        ),
        relayPublishes: RelayPublishes(relayManager: relayManager),
        signerFactory: const Bip340SignerFactory(),
      );
    });

    tearDown(() async {
      await relayManager.dispose();
      await relay.stop();
    });

    test('sends perms and metadata', () async {
      await bunkers.connectWithBunkerUrl(
        bunkerUrl(),
        clientMetadata: const Nip46ClientMetadata(
          name: 'My app',
          url: 'https://myapp.example',
          perms: ['nip44_encrypt', 'sign_event:4'],
        ),
      );

      final params = remoteSigner.lastConnectParams!;
      expect(params, hasLength(4));
      expect(
        params.sublist(0, 3),
        equals([
          MockRemoteSigner.signerPublicKey,
          's3cret',
          'nip44_encrypt,sign_event:4',
        ]),
      );
      expect(
        jsonDecode(params[3]),
        equals({'name': 'My app', 'url': 'https://myapp.example'}),
      );
    });

    test('sends empty perms before metadata alone', () async {
      await bunkers.connectWithBunkerUrl(
        bunkerUrl(),
        clientMetadata: const Nip46ClientMetadata(name: 'My app'),
      );

      final params = remoteSigner.lastConnectParams!;
      expect(params[2], isEmpty);
      expect(jsonDecode(params[3]), equals({'name': 'My app'}));
    });

    test('without metadata sends pubkey and secret', () async {
      await bunkers.connectWithBunkerUrl(bunkerUrl());

      expect(
        remoteSigner.lastConnectParams,
        equals([MockRemoteSigner.signerPublicKey, 's3cret']),
      );
    });

    test('connects with a bunker URL without a secret', () async {
      final connection = await bunkers.connectWithBunkerUrl(
        bunkerUrl(secret: null),
      );

      expect(connection.remotePubkey, equals(MockRemoteSigner.signerPublicKey));
      expect(
        remoteSigner.lastConnectParams,
        equals([MockRemoteSigner.signerPublicKey]),
      );
    });

    test('sends an empty secret before perms', () async {
      await bunkers.connectWithBunkerUrl(
        bunkerUrl(secret: null),
        clientMetadata: const Nip46ClientMetadata(perms: ['sign_event:1']),
      );

      expect(
        remoteSigner.lastConnectParams,
        equals([MockRemoteSigner.signerPublicKey, '', 'sign_event:1']),
      );
    });

    test('accepts the secret as an answer to connect', () async {
      remoteSigner.answers['connect'] = {'result': 's3cret'};

      final connection = await bunkers.connectWithBunkerUrl(bunkerUrl());

      expect(connection.remotePubkey, equals(MockRemoteSigner.signerPublicKey));
    });

    test('a refused connect throws at once', () async {
      remoteSigner.answers['connect'] = {'error': 'denied'};

      await expectLater(
        bunkers.connectWithBunkerUrl(bunkerUrl()),
        throwsA(
          isA<SignerRequestRejectedException>().having(
            (e) => e.originalMessage,
            'originalMessage',
            'denied',
          ),
        ),
      );
    });

    test('forwards the auth challenge of connect', () async {
      const authUrl = 'https://signer.example/approve';
      remoteSigner.authUrl = authUrl;
      final challenges = <String>[];

      await bunkers.connectWithBunkerUrl(
        bunkerUrl(),
        authCallback: challenges.add,
      );

      expect(challenges, equals([authUrl]));
    });

    test('drops a connect auth challenge that is not https', () async {
      remoteSigner.authUrl = 'intent://approve#Intent;scheme=signer;end';
      final challenges = <String>[];

      await bunkers.connectWithBunkerUrl(
        bunkerUrl(),
        authCallback: challenges.add,
      );

      expect(challenges, isEmpty);
    });

    test('throws for a bunker URL without a hex pubkey', () async {
      await expectLater(
        bunkers.connectWithBunkerUrl('bunker://npub1abc?relay=${relay.url}'),
        throwsArgumentError,
      );
      expect(relay.received('EVENT'), isEmpty);
    });

    test('connect fails at once when no relay takes it', () async {
      relay.rejectEventsWith = 'blocked: not here';

      await expectLater(
        bunkers.connectWithBunkerUrl(bunkerUrl()),
        throwsA(isA<SignerRequestFailedException>()),
      );
    });

    test('connect waits for a relay to serve its subscription', () async {
      serveRequestsLate(relay, const Duration(milliseconds: 300));

      final connection = await bunkers.connectWithBunkerUrl(bunkerUrl());

      expect(connection.remotePubkey, equals(MockRemoteSigner.signerPublicKey));
    });

    test('connect skips the messages it cannot read', () async {
      remoteSigner.contentsBeforeAnswer = ['not a ciphertext'];

      final connection = await bunkers.connectWithBunkerUrl(bunkerUrl());

      expect(connection.remotePubkey, equals(MockRemoteSigner.signerPublicKey));
    });

    test('connect stops waiting for a silent bunker once cancelled', () async {
      final silentRelay = MockRelay();
      await silentRelay.start();
      addTearDown(silentRelay.stop);
      final cancel = Completer<void>();

      final connecting = bunkers.connectWithBunkerUrl(
        'bunker://${MockRemoteSigner.signerPublicKey}?relay=${silentRelay.url}',
        cancel: cancel.future,
      );
      await subscribed(silentRelay);
      cancel.complete();

      await expectLater(
        connecting,
        throwsA(isA<BunkerConnectCancelledException>()),
      );
      await unsubscribed(silentRelay);
    });

    test('createSigner stops waiting once cancelled', () async {
      final connection = await bunkers.connectWithBunkerUrl(bunkerUrl());
      remoteSigner.answers['get_public_key'] = {
        'result': 'auth_url',
        'error': 'https://bunker.example/approve',
      };
      final challenged = Completer<void>();
      final cancel = Completer<void>();

      final creating = bunkers.createSigner(
        connection,
        authCallback: (_) => challenged.complete(),
        cancel: cancel.future,
      );
      await challenged.future;
      cancel.complete();

      await expectLater(
        creating,
        throwsA(isA<BunkerConnectCancelledException>()),
      );
      await unsubscribed(relay);
    });

    test('connect sends no request cancelled while it is signed', () async {
      final signerFactory = _HeldSignerFactory();
      final heldBunkers = Bunkers(
        relayReqs: RelayReqs(
          relayManager: relayManager,
          eventVerifier: Bip340EventVerifier(),
        ),
        relayPublishes: RelayPublishes(relayManager: relayManager),
        signerFactory: signerFactory,
      );
      final cancel = Completer<void>();

      final connecting = heldBunkers.connectWithBunkerUrl(
        bunkerUrl(),
        cancel: cancel.future,
      );
      await signerFactory.encrypting.future;
      cancel.complete();
      signerFactory.release.complete();

      await expectLater(
        connecting,
        throwsA(isA<BunkerConnectCancelledException>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(relay.received('EVENT'), isEmpty);
    });

    test(
      'connects when the remote signer accepts a nostrconnect URL',
      () async {
        final nostrConnect = bunkers.createNostrConnect(relays: [relay.url]);
        expect(
          Uri.parse(nostrConnect.nostrConnectURL).host,
          equals(nostrConnect.publicKey),
        );

        final connecting = bunkers.connectWithNostrConnect(nostrConnect);
        await subscribed(relay);
        await remoteSigner.acceptNostrConnect(
          relay,
          nostrConnect.nostrConnectURL,
        );

        final connection = await connecting;
        expect(
          connection.remotePubkey,
          equals(MockRemoteSigner.signerPublicKey),
        );
        expect(connection.privateKey, equals(nostrConnect.privateKey));
        expect(connection.relays, equals([relay.url]));
      },
    );

    test('nostrconnect skips what it cannot read and a wrong secret', () async {
      final nostrConnect = bunkers.createNostrConnect(relays: [relay.url]);
      final stranger = Bip340.generateKeyPair();
      Nip01Event fromStranger(String content) => Bip340.signEvent(
        event: Nip01Event(
          pubkey: stranger.publicKey,
          kind: BunkerRequest.kKind,
          tags: [
            ['p', nostrConnect.publicKey],
          ],
          content: content,
        ),
        privateKey: stranger.privateKey,
      );

      final connecting = bunkers.connectWithNostrConnect(nostrConnect);
      await subscribed(relay);
      relay.publish(fromStranger('not a ciphertext'));
      relay.publish(
        fromStranger(
          await Bip340Signer(stranger.privateKey).encryptNip44(
            plaintext: jsonEncode({'id': 'x', 'result': 'wrong secret'}),
            recipientPubkey: nostrConnect.publicKey,
          ),
        ),
      );
      await remoteSigner.acceptNostrConnect(
        relay,
        nostrConnect.nostrConnectURL,
      );

      final connection = await connecting;
      expect(connection.remotePubkey, equals(MockRemoteSigner.signerPublicKey));
    });

    test('nostrconnect stops waiting once cancelled', () async {
      final nostrConnect = bunkers.createNostrConnect(relays: [relay.url]);
      final cancel = Completer<void>();

      final connecting = bunkers.connectWithNostrConnect(
        nostrConnect,
        cancel: cancel.future,
      );
      await subscribed(relay);
      cancel.complete();

      await expectLater(
        connecting,
        throwsA(isA<BunkerConnectCancelledException>()),
      );
      await unsubscribed(relay);
    });

    test(
      'nostrconnect ignores a cancel that comes after it connected',
      () async {
        final nostrConnect = bunkers.createNostrConnect(relays: [relay.url]);
        final cancel = Completer<void>();

        final connecting = bunkers.connectWithNostrConnect(
          nostrConnect,
          cancel: cancel.future,
        );
        await subscribed(relay);
        await remoteSigner.acceptNostrConnect(
          relay,
          nostrConnect.nostrConnectURL,
        );
        final connection = await connecting;
        cancel.complete();
        await Future<void>.delayed(Duration.zero);

        expect(
          connection.remotePubkey,
          equals(MockRemoteSigner.signerPublicKey),
        );
      },
    );
  });

  test('nostrconnect URL carries perms and metadata', () {
    final keyPair = Bip340.generateKeyPair();
    final nostrConnect = NostrConnect(
      relays: [RelayUrl.parse('wss://relay.example.com')],
      privateKey: keyPair.privateKey,
      publicKey: keyPair.publicKey,
      clientMetadata: const Nip46ClientMetadata(
        name: 'My app',
        url: 'https://myapp.example',
        image: 'https://myapp.example/icon.png',
        perms: ['nip44_encrypt', 'sign_event:4'],
      ),
    );

    final query = Uri.parse(nostrConnect.nostrConnectURL).queryParameters;
    expect(query['perms'], equals('nip44_encrypt,sign_event:4'));
    expect(query['name'], equals('My app'));
    expect(query['url'], equals('https://myapp.example'));
    expect(query['image'], equals('https://myapp.example/icon.png'));
  });
}

/// Makes signers whose NIP-44 encryption completes [encrypting], then waits
/// for [release].
class _HeldSignerFactory extends Bip340SignerFactory {
  final encrypting = Completer<void>();
  final release = Completer<void>();

  @override
  NostrSigner create(String privateKey) => _HeldSigner(privateKey, this);
}

class _HeldSigner extends Bip340Signer {
  final _HeldSignerFactory _factory;

  _HeldSigner(super.privateKey, this._factory);

  @override
  Future<String> encryptNip44({
    required String plaintext,
    required String recipientPubkey,
  }) async {
    _factory.encrypting.complete();
    await _factory.release.future;
    return super.encryptNip44(
      plaintext: plaintext,
      recipientPubkey: recipientPubkey,
    );
  }
}
