import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:dostr_signer/dostr_signer.dart';

/// The signature a [FakeSigner] gives: nothing checks it.
final String fakeSig = 'f' * 128;

final String alice = 'a' * 64;
final String bob = 'b' * 64;

/// Signs with [fakeSig], whatever the event.
class FakeSigner implements NostrSigner {
  FakeSigner(this.publicKey);

  @override
  final String publicKey;

  bool signable = true;

  /// Thrown by [sign] until cleared.
  Object? error;

  /// Awaited by [sign] before it answers.
  Future<void>? gate;

  /// Signs as this pubkey instead of [publicKey], as a faulty signer would.
  String? signsAs;

  /// The calls to [sign], answered or not.
  int requests = 0;

  int signatures = 0;

  @override
  Future<Nip01Event> sign(Nip01Event event) async {
    requests++;
    await gate;
    if (error case final error?) throw error;
    signatures++;
    final signed = event.copyWith(sig: fakeSig);
    return signsAs == null
        ? signed
        : Nip01Event(
            pubkey: signsAs!,
            kind: event.kind,
            tags: event.tags,
            content: event.content,
            createdAt: event.createdAt,
            sig: fakeSig,
          );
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

/// The accounts of [signers], by pubkey. [alice] and [bob] are logged in.
class FakeAccounts implements AuthAccounts {
  final Map<String, FakeSigner> signers = {
    alice: FakeSigner(alice),
    bob: FakeSigner(bob),
  };

  @override
  NostrSigner? getAccount(String pubkey) => signers[pubkey];

  @override
  NostrSigner? getLoggedAccount() => signers[alice];
}
