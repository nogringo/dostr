import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_mock_relay/dostr_mock_relay.dart';
import 'package:test/test.dart';

import '../mocks/fakes.dart';

void main() {
  late RelayManager manager;
  late RelayReqs reqs;
  late RelayPublishes publishes;

  final notes = [
    Filter(kinds: [1]),
  ];

  void build({AuthAccounts? accounts, AuthHandler? authHandler}) {
    manager = newRelayManager(accounts: accounts, authHandler: authHandler);
    reqs = RelayReqs(relayManager: manager, eventVerifier: FakeVerifier());
    publishes = RelayPublishes(relayManager: manager);
  }

  setUp(build);

  tearDown(() => manager.dispose());

  group('REQ', () {
    test('an anonymous connection never answers a challenge', () async {
      final relay = await startRelay();
      relay.events.add(signedEvent(createdAt: 1));

      final events = await reqs
          .req(
            relays: {relay.url: notes},
            auth: AuthPolicy.allow(fakeAccount(alice)),
          )
          .events
          .toList();

      expect(events, hasLength(1));
      expect(relay.clients, hasLength(1));
      expect(relay.received('AUTH'), isEmpty);
    });

    test('AuthPolicy.never leaves an auth-required REQ unserved', () async {
      final relay = await startRelay(requireAuthForRequests: true);

      final outcomes = await reqs
          .req(relays: {relay.url: notes}, auth: const AuthPolicy.never())
          .done;

      expect(outcomes[relay.url]!.status, RelayRequestStatus.closed);
      expect(outcomes[relay.url]!.message, startsWith('auth-required'));
      expect(relay.clients, hasLength(1));
      expect(relay.received('AUTH'), isEmpty);
    });

    for (final challengeOnConnect in [true, false]) {
      test(
        'AuthPolicy.allow moves a refused REQ to a bound connection '
        '(challenge ${challengeOnConnect ? 'on connect' : 'on demand'})',
        () async {
          final relay = await startRelay(
            requireAuthForRequests: true,
            challengeOnConnect: challengeOnConnect,
          );
          relay.events.add(signedEvent(createdAt: 1));

          final req = reqs.req(
            relays: {relay.url: notes},
            auth: AuthPolicy.allow(fakeAccount(alice)),
          );
          final events = await req.events.toList();

          expect(events, hasLength(1));
          expect((await req.done)[relay.url]!.status, RelayRequestStatus.eose);
          expect(relay.clients, hasLength(2));
          expect(relay.clients.first.receivedOfType('AUTH'), isEmpty);
          expect(relay.clients.last.authenticatedAs, alice);
          expect(relay.received('AUTH'), hasLength(1));
        },
      );
    }

    group('"ERROR: " before the reason of a CLOSED, as strfry sends it,', () {
      const reason = 'auth-required: requested filter requires authentication';
      late MockRelay relay;

      setUp(() async {
        relay = await startRelay();
        relay.events.add(signedEvent(createdAt: 1));
        relay.onMessage = (client, message) {
          if (message[0] != 'REQ' || client.authenticatedAs != null) {
            return false;
          }
          client.send(['CLOSED', message[1], 'ERROR: $reason']);
          return true;
        };
      });

      test('does not keep the REQ from moving to a bound connection', () async {
        final req = reqs.req(
          relays: {relay.url: notes},
          auth: AuthPolicy.allow(fakeAccount(alice)),
        );

        expect(await req.events.toList(), hasLength(1));
        expect((await req.done)[relay.url]!.status, RelayRequestStatus.eose);
        expect(relay.clients.last.authenticatedAs, alice);
      });

      test('is left out of the outcome', () async {
        final outcomes = await reqs
            .req(relays: {relay.url: notes}, auth: const AuthPolicy.never())
            .done;

        expect(outcomes[relay.url]!.status, RelayRequestStatus.closed);
        expect(outcomes[relay.url]!.message, reason);
      });
    });

    for (final (name, policy) in [
      ('allow', AuthPolicy.allow),
      ('require', AuthPolicy.require),
    ]) {
      test('a REQ under AuthPolicy.$name never shows as closed while it '
          'authenticates', () async {
        final relay = await startRelay(
          requireAuthForRequests: true,
          challengeOnConnect: false,
        );
        relay.events.add(signedEvent(createdAt: 1));

        final req = reqs.req(
          relays: {relay.url: notes},
          auth: policy(fakeAccount(alice)),
        );
        final statuses = req.outcomesStream
            .map((outcomes) => outcomes[relay.url]!.status)
            .toList();
        await req.events.toList();

        expect(await statuses, [
          RelayRequestStatus.pending,
          RelayRequestStatus.eose,
        ]);
      });
    }

    test(
      'a REQ handed over to a bound connection reports how it ended there',
      () async {
        final relay = await startRelay(
          requireAuthForRequests: true,
          answerRequests: false,
        );

        final outcomes = await reqs
            .req(
              relays: {relay.url: notes},
              auth: AuthPolicy.allow(fakeAccount(alice)),
              timeout: const Duration(seconds: 1),
            )
            .done;

        expect(relay.clients.last.authenticatedAs, alice);
        expect(relay.clients.last.receivedOfType('REQ'), isNotEmpty);
        expect(
          outcomes[relay.url],
          const RelayRequestOutcome(RelayRequestStatus.timedOut),
        );
      },
    );

    test('AuthPolicy.require never opens the anonymous connection', () async {
      final relay = await startRelay();
      relay.events.add(signedEvent(createdAt: 1));

      final events = await reqs
          .req(
            relays: {relay.url: notes},
            auth: AuthPolicy.require(fakeAccount(alice)),
          )
          .events
          .toList();

      expect(events, hasLength(1));
      expect(relay.clients, hasLength(1));
      await eventually(() => relay.clients.single.authenticatedAs == alice);
    });

    test(
      'AuthPolicy.require with a signer that cannot sign sends nothing',
      () async {
        final relay = await startRelay();

        final outcomes = await reqs
            .req(
              relays: {relay.url: notes},
              auth: AuthPolicy.require(fakeAccount(alice, canSign: false)),
            )
            .done;

        expect(outcomes[relay.url]!.status, RelayRequestStatus.notSent);
        expect(relay.clients, isEmpty);
      },
    );

    test('an AuthHandler that says no keeps the identity hidden', () async {
      final asked = <(String, String)>[];
      build(
        authHandler: (url, pubkey) async {
          asked.add((url, pubkey));
          return false;
        },
      );
      final relay = await startRelay(requireAuthForRequests: true);

      final outcomes = await reqs
          .req(
            relays: {relay.url: notes},
            auth: AuthPolicy.allow(fakeAccount(alice)),
          )
          .done;

      expect(asked, [(relay.url, alice)]);
      expect(outcomes[relay.url]!.status, RelayRequestStatus.closed);
      expect(relay.clients, hasLength(1));
      expect(relay.received('AUTH'), isEmpty);
    });

    test('the timeout does not count the authentication', () async {
      final relay = await startRelay(requireAuthForRequests: true);
      relay.events.add(signedEvent(createdAt: 1));

      final outcomes = await reqs
          .req(
            relays: {relay.url: notes},
            auth: AuthPolicy.allow(_SlowAuthSigner(alice)),
            timeout: _shorterThanAuth,
          )
          .done;

      expect(outcomes[relay.url]!.status, RelayRequestStatus.eose);
    });
  });

  group('without a policy', () {
    setUp(
      () => build(
        accounts: FakeAuthAccounts()
          ..accounts[alice] = fakeAccount(alice)
          ..loggedPubkey = alice,
        authHandler: (_, _) async => true,
      ),
    );

    test('a REQ never authenticates as the logged account', () async {
      final relay = await startRelay(requireAuthForRequests: true);

      final outcomes = await reqs.req(relays: {relay.url: notes}).done;

      expect(outcomes[relay.url]!.status, RelayRequestStatus.closed);
      expect(relay.clients, hasLength(1));
      expect(relay.received('AUTH'), isEmpty);
    });

    test('a publish never authenticates, even as its author', () async {
      final relay = await startRelay(requireAuthForEvents: true);

      final responses = await publishes
          .publish(signedEvent(pubkey: alice), relays: [relay.url])
          .done;

      final failure = responses.values.single.failure!;
      expect(failure.kind, RelayFailureKind.identityNotAllowed);
      expect(relay.clients, hasLength(1));
      expect(relay.received('AUTH'), isEmpty);
    });
  });

  group('EVENT', () {
    test(
      'AuthPolicy.allow publishes on a bound connection once refused',
      () async {
        final relay = await startRelay(requireAuthForEvents: true);
        final event = signedEvent();

        final responses = await publishes
            .publish(
              event,
              relays: [relay.url],
              auth: AuthPolicy.allow(fakeAccount(bob)),
            )
            .done;

        expect(responses.values.single.accepted, isTrue);
        expect(relay.events.single.id, event.id);
        expect(relay.clients.last.authenticatedAs, bob);
        expect(relay.clients.first.receivedOfType('AUTH'), isEmpty);
      },
    );

    test('an auth-required refusal once authenticated is final', () async {
      final relay = await startRelay(
        requireAuthForEvents: true,
        rejectEventsWith: 'auth-required: not on the whitelist',
      );

      final responses = await publishes
          .publish(
            signedEvent(),
            relays: [relay.url],
            auth: AuthPolicy.allow(fakeAccount(bob)),
          )
          .done;

      final response = responses.values.single;
      expect(
        response,
        const RelayPublishOutcome.refused(
          'auth-required: not on the whitelist',
        ),
      );
      // anonymous, bound, and one resend if the bound EVENT raced the AUTH
      expect(relay.received('EVENT').length, lessThanOrEqualTo(3));
    });

    test('AuthPolicy.never fails an auth-required broadcast', () async {
      final relay = await startRelay(requireAuthForEvents: true);

      final responses = await publishes
          .publish(
            signedEvent(),
            relays: [relay.url],
            auth: const AuthPolicy.never(),
          )
          .done;

      expect(responses.values.single.accepted, isFalse);
      final failure = responses.values.single.failure!;
      expect(failure.kind, RelayFailureKind.identityNotAllowed);
      expect(failure.detail, startsWith('auth-required'));
      expect(relay.received('AUTH'), isEmpty);
    });

    test('AuthPolicy.require publishes on the bound connection only', () async {
      final relay = await startRelay();

      final responses = await publishes
          .publish(
            signedEvent(),
            relays: [relay.url],
            auth: AuthPolicy.require(fakeAccount(bob)),
          )
          .done;

      expect(responses.values.single.accepted, isTrue);
      expect(relay.clients, hasLength(1));
    });

    test('the timeout does not count the authentication', () async {
      final relay = await startRelay(requireAuthForEvents: true);

      final responses = await publishes
          .publish(
            signedEvent(),
            relays: [relay.url],
            auth: AuthPolicy.require(_SlowAuthSigner(bob)),
            timeout: _shorterThanAuth,
          )
          .done;

      expect(responses.values.single.accepted, isTrue);
    });

    test(
      'the AUTH and the EVENT hold for a relay that checks BIP-340',
      () async {
        final relay = MockRelay(requireAuthForEvents: true);
        await relay.start();
        addTearDown(relay.stop);
        final (:privateKey, :publicKey) = Bip340.generateKeyPair();
        final signer = Bip340Signer(privateKey);
        final event = await signer.sign(
          Nip01Event(pubkey: publicKey, kind: 1, content: 'signed'),
        );

        final responses = await publishes
            .publish(event, relays: [relay.url], auth: AuthPolicy.allow(signer))
            .done;

        expect(responses.values.single.accepted, isTrue);
        expect(relay.events.single.id, event.id);
        expect(relay.clients.last.authenticatedAs, publicKey);
      },
    );
  });
}

const _authSigningTime = Duration(milliseconds: 500);
const _shorterThanAuth = Duration(milliseconds: 200);

/// Takes [_authSigningTime] to sign an AUTH, as a remote signer waiting for
/// its user does.
class _SlowAuthSigner extends FakeSigner {
  _SlowAuthSigner(super.publicKey);

  @override
  Future<Nip01Event> sign(Nip01Event event) async {
    if (event.kind == 22242) await Future<void>.delayed(_authSigningTime);
    return super.sign(event);
  }
}
