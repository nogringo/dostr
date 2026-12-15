import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_nip59/dostr_nip59.dart';
import 'package:dostr_signer/dostr_signer.dart';

Future<void> main() async {
  final alice = Bip340.generateKeyPair();
  final bob = Bip340.generateKeyPair();
  NostrSigner signerOf(KeyPair key) => Bip340Signer(key.privateKey);

  var current = signerOf(alice);
  final giftWrap = GiftWrap(
    signer: () => current,
    eventVerifier: Bip340EventVerifier(),
    signerFactory: const Bip340SignerFactory(),
  );

  final rumor = giftWrap.createRumor(
    content: 'hello bob',
    kind: 14,
    tags: [
      ['p', bob.publicKey],
    ],
  );
  final wrap = await giftWrap.toGiftWrap(
    rumor: rumor,
    recipientPubkey: bob.publicKey,
  );
  print('kind ${wrap.kind} signed by ${wrap.pubkey}');

  current = signerOf(bob);
  final opened = await giftWrap.fromGiftWrapWithInfo(giftWrap: wrap);
  // NIP-17: the rumor must have the pubkey that signed the seal
  if (opened.isCryptographicallyValid && opened.isPubkeyMatch) {
    print(opened.rumor.content);
  }
}
