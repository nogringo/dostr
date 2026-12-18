import 'dart:async';

import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_core/protocol.dart';
import 'package:dostr_mock_relay/dostr_mock_relay.dart';
import 'package:test/test.dart';

/// the only signature [FakeVerifier] accepts
final String fakeSig = 'f' * 128;

final String alice = 'a' * 64;
final String bob = 'b' * 64;

/// Signs with [fakeSig], whatever the event.
class FakeSigner implements NostrSigner {
  FakeSigner(this.publicKey, {this.signable = true});

  @override
  final String publicKey;
  bool signable;
  int signatures = 0;

  @override
  Future<Nip01Event> sign(Nip01Event event) async {
    signatures++;
    return event.copyWith(sig: fakeSig);
  }

  @override
  bool get canSign => signable;

  @override
  Stream<List<PendingSignerRequest>> get pendingRequestsStream =>
      Stream.value(const []);

  @override
  List<PendingSignerRequest> get pendingRequests => const [];

  @override
  bool cancelRequest(String requestId) => false;

  @override
  Future<void> dispose() async {}

  @override
  Future<String> decryptNip04({
    required String ciphertext,
    required String senderPubkey,
  }) => throw UnimplementedError();

  @override
  Future<String> encryptNip04({
    required String plaintext,
    required String recipientPubkey,
  }) => throw UnimplementedError();

  @override
  Future<String> encryptNip44({
    required String plaintext,
    required String recipientPubkey,
  }) => throw UnimplementedError();

  @override
  Future<String> decryptNip44({
    required String ciphertext,
    required String senderPubkey,
  }) => throw UnimplementedError();
}

/// What [FakeVerifier] accepts. The relays of these tests ask it in place of
/// BIP-340, so they still refuse an event that reaches them unsigned.
bool hasFakeSig(Nip01Event event) => event.sig == fakeSig;

/// Accepts [fakeSig] and nothing else.
class FakeVerifier implements EventVerifier {
  int verifications = 0;

  @override
  Future<bool> verify(Nip01Event event) async {
    verifications++;
    return hasFakeSig(event);
  }
}

/// Still needs the connections behind [keys], so they come back when they drop.
class ClaimConnections extends RelayProtocolHandler {
  ClaimConnections(this.keys);

  final Set<RelayConnectionKey> keys;

  @override
  bool hasWorkOn(RelayConnectionKey key) => keys.contains(key);
}

class FakeAuthAccounts implements AuthAccounts {
  final Map<String, NostrSigner> accounts = {};

  String? loggedPubkey;

  @override
  NostrSigner? getLoggedAccount() => accounts[loggedPubkey];

  @override
  NostrSigner? getAccount(String pubkey) => accounts[pubkey];
}

NostrSigner fakeAccount(String pubkey, {bool canSign = true}) =>
    FakeSigner(pubkey, signable: canSign);

Nip01Event signedEvent({
  String? pubkey,
  int kind = 1,
  String content = '',
  List<List<String>> tags = const [],
  int? createdAt,
}) => Nip01Event(
  pubkey: pubkey ?? alice,
  kind: kind,
  tags: tags,
  content: content,
  createdAt: createdAt,
).copyWith(sig: fakeSig);

RelayManager newRelayManager({
  AuthAccounts? accounts,
  AuthHandler? authHandler,
  NostrTransportFactory? transportFactory,
  SubscriptionLimit? subscriptionLimit,
  MessageLengthLimit? messageLengthLimit,
  void Function(String url, int length)? onMessageLengthLearned,
  bool allowReconnect = true,
}) => RelayManager(
  nostrTransportFactory:
      transportFactory ?? webSocketTransportFactory(pingInterval: null),
  allowReconnect: allowReconnect,
  accounts: accounts,
  authHandler: authHandler,
  subscriptionLimit: subscriptionLimit,
  messageLengthLimit: messageLengthLimit,
  onMessageLengthLearned: onMessageLengthLearned,
);

/// Starts a [MockRelay] for the current test and stops it afterwards.
Future<MockRelay> startRelay({
  bool requireAuthForRequests = false,
  bool requireAuthForEvents = false,
  bool challengeOnConnect = true,
  bool answerRequests = true,
  bool answerEvents = true,
  bool answerAuth = true,
  String? rejectEventsWith,
  int? maxSubscriptions,
  int? maxMessageLength,
}) async {
  final relay = MockRelay(
    requireAuthForRequests: requireAuthForRequests,
    requireAuthForEvents: requireAuthForEvents,
    challengeOnConnect: challengeOnConnect,
    answerRequests: answerRequests,
    answerEvents: answerEvents,
    answerAuth: answerAuth,
    rejectEventsWith: rejectEventsWith,
    maxSubscriptions: maxSubscriptions,
    maxMessageLength: maxMessageLength,
    verifySignature: hasFakeSig,
  );
  await relay.start();
  addTearDown(relay.stop);
  return relay;
}

/// Waits until [condition] holds, failing the test after [timeout].
Future<void> eventually(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
