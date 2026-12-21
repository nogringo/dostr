import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:dostr_nip13/dostr_nip13.dart';
import 'package:dostr_nip59/dostr_nip59.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:test/test.dart';

class _CountingSigner extends Bip340Signer {
  int decryptions = 0;

  _CountingSigner(KeyPair key) : super(key.privateKey);

  @override
  Future<String> decryptNip44({
    required String ciphertext,
    required String senderPubkey,
  }) {
    decryptions++;
    return super.decryptNip44(
      ciphertext: ciphertext,
      senderPubkey: senderPubkey,
    );
  }
}

class _RejectingSigner extends Bip340Signer {
  _RejectingSigner(KeyPair key) : super(key.privateKey);

  @override
  Future<String> decryptNip44({
    required String ciphertext,
    required String senderPubkey,
  }) => throw SignerRequestRejectedException(requestId: 'decrypt');
}

void main() {
  NostrSigner? loggedSigner;
  late GiftWrap giftWrap;

  final alice = Bip340.generateKeyPair();
  final bob = Bip340.generateKeyPair();
  final carol = Bip340.generateKeyPair();

  NostrSigner signerOf(KeyPair key) => Bip340Signer(key.privateKey);

  Nip01Event rumorOf(KeyPair author, {String content = 'hello'}) =>
      Nip01Event(pubkey: author.publicKey, kind: 14, content: content);

  /// [rumor] wrapped by alice for bob, then bob logged in.
  Future<Nip01Event> wrapForBob(Nip01Event rumor) async {
    final wrap = await giftWrap.toGiftWrap(
      rumor: rumor,
      recipientPubkey: bob.publicKey,
    );
    loggedSigner = signerOf(bob);
    return wrap;
  }

  /// A wrap for bob of [payload], which no seal holds.
  Future<Nip01Event> wrapPayloadForBob(String payload) async {
    final ephemeral = const Bip340SignerFactory().createWithNewKeyPair();
    loggedSigner = signerOf(bob);
    return ephemeral.sign(
      Nip01Event(
        pubkey: ephemeral.publicKey,
        kind: GiftWrap.kGiftWrapEventKind,
        tags: [
          ['p', bob.publicKey],
        ],
        content: (await ephemeral.encryptNip44(
          plaintext: payload,
          recipientPubkey: bob.publicKey,
        )),
      ),
    );
  }

  setUp(() {
    loggedSigner = signerOf(alice);
    giftWrap = GiftWrap(
      signer: () => loggedSigner,
      eventVerifier: Bip340EventVerifier(),
      signerFactory: const Bip340SignerFactory(),
    );
  });

  group('GiftWrap', () {
    test('a wrap opens back to its rumor', () async {
      final rumor = giftWrap.createRumor(
        content: 'hello bob',
        kind: 14,
        tags: [
          ['p', bob.publicKey],
        ],
      );
      expect(rumor.pubkey, alice.publicKey);

      final wrap = await wrapForBob(rumor);
      expect(wrap.kind, GiftWrap.kGiftWrapEventKind);
      expect(wrap.tags, [
        ['p', bob.publicKey],
      ]);

      final opened = await giftWrap.fromGiftWrap(giftWrap: wrap);
      expect(opened.sender, alice.publicKey);
      expect(opened.isPubkeyMatch, isTrue);
      final received = opened.rumor;
      expect(received.id, rumor.id);
      expect(received.content, rumor.content);
      expect(received.kind, rumor.kind);
      expect(received.pubkey, rumor.pubkey);
      expect(received.tags, rumor.tags);
    });

    test(
      'toGiftWrap puts additionalTags on the wrap after its p tag',
      () async {
        final wrap = await giftWrap.toGiftWrap(
          rumor: rumorOf(alice),
          recipientPubkey: bob.publicKey,
          additionalTags: [
            ['expiration', '1700000000'],
          ],
        );

        expect(wrap.tags, [
          ['p', bob.publicKey],
          ['expiration', '1700000000'],
        ]);
      },
    );

    test('wrapSeal puts additionalTags on the wrap after its p tag', () async {
      final seal = await giftWrap.sealRumor(
        rumor: rumorOf(alice),
        recipientPubkey: bob.publicKey,
      );

      final wrap = await giftWrap.wrapSeal(
        recipientPubkey: bob.publicKey,
        seal: seal,
        additionalTags: [
          ['expiration', '1700000000'],
        ],
      );

      expect(wrap.tags, [
        ['p', bob.publicKey],
        ['expiration', '1700000000'],
      ]);
    });

    test('toGiftWrap puts expiration on the wrap and on the seal', () async {
      final wrap = await giftWrap.toGiftWrap(
        rumor: rumorOf(alice),
        recipientPubkey: bob.publicKey,
        expiration: 1700000000,
        additionalTags: [
          ['k', '14'],
        ],
      );

      expect(wrap.tags, [
        ['p', bob.publicKey],
        ['expiration', '1700000000'],
        ['k', '14'],
      ]);
      loggedSigner = signerOf(bob);
      final opened = await giftWrap.fromGiftWrap(giftWrap: wrap);
      expect(opened.seal.tags, [
        ['expiration', '1700000000'],
      ]);
      expect(opened.rumor.tags, isEmpty);
    });

    test('sealRumor puts no tag but expiration on the seal', () async {
      Future<Nip01Event> seal({int? expiration}) => giftWrap.sealRumor(
        rumor: rumorOf(alice),
        recipientPubkey: bob.publicKey,
        expiration: expiration,
      );

      expect((await seal()).tags, isEmpty);
      expect((await seal(expiration: 1700000000)).tags, [
        ['expiration', '1700000000'],
      ]);
    });

    test('a wrapSigner signs the wrap, and the sender its seal', () async {
      final wrapSigner = signerOf(Bip340.generateKeyPair());
      final seal = await giftWrap.sealRumor(
        rumor: rumorOf(alice),
        recipientPubkey: bob.publicKey,
      );

      final wraps = [
        await giftWrap.toGiftWrap(
          rumor: rumorOf(alice),
          recipientPubkey: bob.publicKey,
          wrapSigner: wrapSigner,
        ),
        await giftWrap.wrapSeal(
          recipientPubkey: bob.publicKey,
          seal: seal,
          wrapSigner: wrapSigner,
        ),
      ];

      loggedSigner = signerOf(bob);
      for (final wrap in wraps) {
        expect(wrap.pubkey, wrapSigner.publicKey);
        expect(await Bip340EventVerifier().verify(wrap), isTrue);
        final opened = await giftWrap.fromGiftWrap(giftWrap: wrap);
        expect(opened.sender, alice.publicKey);
        expect(opened.rumor.content, 'hello');
      }
    });

    test('without a wrapSigner, each wrap has a key of its own', () async {
      final wraps = [
        for (var i = 0; i < 2; i++)
          await giftWrap.toGiftWrap(
            rumor: rumorOf(alice),
            recipientPubkey: bob.publicKey,
          ),
      ];

      expect({
        alice.publicKey,
        for (final wrap in wraps) wrap.pubkey,
      }, hasLength(3));
    });

    test(
      'beforeSign mines the wrap before the one-time key signs it',
      () async {
        final wrap = await giftWrap.toGiftWrap(
          rumor: rumorOf(alice),
          recipientPubkey: bob.publicKey,
          beforeSign: (wrap) => Nip13.mineEvent(wrap, 8),
        );

        expect(Nip13.checkDifficulty(wrap.id, 8), isTrue);
        expect(wrap.tags.first, ['p', bob.publicKey]);
        expect(wrap.getFirstTag('nonce'), isNotNull);
        expect(await Bip340EventVerifier().verify(wrap), isTrue);
        loggedSigner = signerOf(bob);
        expect(
          (await giftWrap.fromGiftWrap(giftWrap: wrap)).rumor.content,
          'hello',
        );
      },
    );

    test(
      'the seal and the wrap are dated up to two days before the rumor',
      () async {
        const twoDays = 172800;
        final rumor = rumorOf(alice);

        final wrap = await wrapForBob(rumor);
        final seal = await giftWrap.unwrapSeal(giftWrap: wrap);

        for (final createdAt in [wrap.createdAt, seal.createdAt]) {
          expect(createdAt, greaterThanOrEqualTo(rumor.createdAt - twoDays));
          expect(createdAt, lessThan(rumor.createdAt));
        }
        expect(
          (await giftWrap.fromGiftWrap(giftWrap: wrap)).rumor.createdAt,
          rumor.createdAt,
        );
      },
    );

    test('the seal and the wrap take a given createdAt', () async {
      final seal = await giftWrap.sealRumor(
        rumor: rumorOf(alice),
        recipientPubkey: bob.publicKey,
        createdAt: 1700000000,
      );
      expect(seal.createdAt, 1700000000);

      final wrap = await giftWrap.wrapSeal(
        recipientPubkey: bob.publicKey,
        seal: seal,
        createdAt: 1700000500,
      );
      expect(wrap.createdAt, 1700000500);
    });

    test("without a date, the wrap takes the seal's", () async {
      final seal = await giftWrap.sealRumor(
        rumor: rumorOf(alice),
        recipientPubkey: bob.publicKey,
      );

      final wrap = await giftWrap.wrapSeal(
        recipientPubkey: bob.publicKey,
        seal: seal,
      );

      expect(wrap.createdAt, seal.createdAt);
    });

    test('a seal opens back to its rumor', () async {
      final rumor = rumorOf(alice, content: 'sealed only');
      final seal = await giftWrap.sealRumor(
        rumor: rumor,
        recipientPubkey: bob.publicKey,
      );
      loggedSigner = signerOf(bob);

      final opened = await giftWrap.unsealRumor(seal: seal);

      expect(opened.id, rumor.id);
      expect(opened.content, 'sealed only');
      expect(opened.sig, isNull);
    });

    test('the seal is signed by the sender', () async {
      final wrap = await wrapForBob(rumorOf(alice));

      final seal = await giftWrap.unwrapSeal(giftWrap: wrap);

      expect(seal.pubkey, alice.publicKey);
      expect(await Bip340EventVerifier().verify(seal), isTrue);
    });

    test('a custom signer seals and opens instead of the logged one', () async {
      final rumor = giftWrap.createRumor(
        customSigner: signerOf(carol),
        content: 'from carol',
        kind: 14,
      );

      final wrap = await giftWrap.toGiftWrap(
        rumor: rumor,
        recipientPubkey: bob.publicKey,
        customSigner: signerOf(carol),
      );
      final received = (await giftWrap.fromGiftWrap(
        giftWrap: wrap,
        customSigner: signerOf(bob),
      )).rumor;

      expect(received.pubkey, carol.publicKey);
      expect(received.content, 'from carol');
    });

    test('a rumor of any pubkey opens, isPubkeyMatch tells it', () async {
      final anyone = Bip340.generateKeyPair();
      final wrap = await wrapForBob(rumorOf(anyone, content: 'from anyone'));

      final opened = await giftWrap.fromGiftWrap(giftWrap: wrap);
      expect(opened.rumor.pubkey, anyone.publicKey);
      expect(opened.sender, alice.publicKey);
      expect(opened.isPubkeyMatch, isFalse);
      expect(opened.isCryptographicallyValid, isTrue);
    });

    test('the wrap signature is left to the relay layer', () async {
      final wrap = (await wrapForBob(rumorOf(alice))).copyWith(sig: '0' * 128);

      expect(
        (await giftWrap.fromGiftWrap(giftWrap: wrap)).rumor.content,
        'hello',
      );
      expect(
        (await giftWrap.fromGiftWrapUnverified(
          giftWrap: wrap,
        )).isCryptographicallyValid,
        isTrue,
      );
    });

    test('leaves the sig of a signed rumor out of its seal', () async {
      final wrap = await wrapForBob(
        Nip01Event(
          pubkey: alice.publicKey,
          kind: 14,
          content: 'signed',
          sig: 'a' * 128,
        ),
      );

      final rumor = (await giftWrap.fromGiftWrap(giftWrap: wrap)).rumor;

      expect(rumor.content, 'signed');
      expect(rumor.sig, isNull);
    });
  });

  group('refuses', () {
    test('an event that is not a gift wrap', () async {
      final note = Nip01Event(pubkey: alice.publicKey, kind: 1, content: '');

      await expectLater(
        giftWrap.fromGiftWrap(giftWrap: note),
        throwsArgumentError,
      );
      await expectLater(
        giftWrap.fromGiftWrapUnverified(giftWrap: note),
        throwsArgumentError,
      );
      await expectLater(
        giftWrap.fromCachedGiftWrap(giftWrap: note),
        throwsArgumentError,
      );
      await expectLater(
        giftWrap.unwrapSeal(giftWrap: note),
        throwsArgumentError,
      );
    });

    test('a wrap for someone else', () async {
      final wrap = await wrapForBob(rumorOf(alice));
      loggedSigner = signerOf(carol);

      await expectLater(
        giftWrap.fromGiftWrap(giftWrap: wrap),
        throwsA(
          isA<GiftWrapDecryptionException>()
              .having((e) => e.eventId, 'eventId', wrap.id)
              .having((e) => e.cause, 'cause', isNotNull),
        ),
      );
    });

    test(
      'a seal whose signature is wrong, unless told not to verify',
      () async {
        final seal = await giftWrap.sealRumor(
          rumor: rumorOf(alice, content: 'forged seal'),
          recipientPubkey: bob.publicKey,
        );
        final wrap = await giftWrap.wrapSeal(
          recipientPubkey: bob.publicKey,
          seal: seal.copyWith(sig: '0' * 128),
        );
        loggedSigner = CachedNostrSigner(
          signerOf(bob),
          cache: MemoryDecryptionCache(),
        );

        await expectLater(
          giftWrap.fromGiftWrap(giftWrap: wrap),
          throwsA(isA<InvalidGiftWrapException>()),
        );
        final result = await giftWrap.fromGiftWrapUnverified(giftWrap: wrap);
        expect(result.isSealSignatureValid, isFalse);
        expect(result.isCryptographicallyValid, isFalse);
        expect(result.rumor.content, 'forged seal');
        await expectLater(
          giftWrap.fromCachedGiftWrap(giftWrap: wrap),
          throwsA(isA<InvalidGiftWrapException>()),
        );
        expect(
          (await giftWrap.unsealRumor(
            seal: result.seal,
            verify: false,
          )).content,
          'forged seal',
        );
      },
    );

    test('a rumor whose id does not match its content', () async {
      final wrap = await wrapForBob(
        Nip01Event(
          id: 'f' * 64,
          pubkey: alice.publicKey,
          kind: 14,
          content: 'forged id',
        ),
      );
      loggedSigner = CachedNostrSigner(
        signerOf(bob),
        cache: MemoryDecryptionCache(),
      );

      await expectLater(
        giftWrap.fromGiftWrap(giftWrap: wrap),
        throwsA(isA<InvalidGiftWrapException>()),
      );
      await expectLater(
        giftWrap.fromCachedGiftWrap(giftWrap: wrap),
        throwsA(isA<InvalidGiftWrapException>()),
      );
      final result = await giftWrap.fromGiftWrapUnverified(giftWrap: wrap);
      expect(result.isRumorIdValid, isFalse);
      expect(result.isCryptographicallyValid, isFalse);
    });

    test('a seal that is not a kind 13', () async {
      final aliceSigner = signerOf(alice);
      final note = await aliceSigner.sign(
        Nip01Event(
          pubkey: alice.publicKey,
          kind: 1,
          content: await aliceSigner.encryptNip44(
            plaintext: rumorOf(alice).toJsonString(),
            recipientPubkey: bob.publicKey,
          ),
        ),
      );
      final wrap = await giftWrap.wrapSeal(
        recipientPubkey: bob.publicKey,
        seal: note,
      );
      loggedSigner = CachedNostrSigner(
        signerOf(bob),
        cache: MemoryDecryptionCache(),
      );

      for (final open in [
        () => giftWrap.fromGiftWrap(giftWrap: wrap),
        () => giftWrap.fromGiftWrapUnverified(giftWrap: wrap),
        () => giftWrap.fromCachedGiftWrap(giftWrap: wrap),
        () => giftWrap.unsealRumor(seal: note),
        () => giftWrap.unsealRumor(seal: note, verify: false),
      ]) {
        await expectLater(open(), throwsA(isA<InvalidGiftWrapException>()));
      }
    });

    test('a payload that is not an event', () async {
      for (final payload in ['not json', '{"kind": 13}']) {
        final wrap = await wrapPayloadForBob(payload);

        await expectLater(
          giftWrap.fromGiftWrap(giftWrap: wrap),
          throwsA(isA<InvalidGiftWrapException>()),
          reason: payload,
        );
      }
    });
  });

  group('signer', () {
    test('without one, throws GiftWrapNoSignerException', () async {
      final wrap = await wrapForBob(rumorOf(alice));
      loggedSigner = null;

      expect(
        () => giftWrap.createRumor(content: '', kind: 14, tags: const []),
        throwsA(isA<GiftWrapNoSignerException>()),
      );
      await expectLater(
        giftWrap.toGiftWrap(
          rumor: rumorOf(alice),
          recipientPubkey: bob.publicKey,
        ),
        throwsA(isA<GiftWrapNoSignerException>()),
      );
      await expectLater(
        giftWrap.fromGiftWrap(giftWrap: wrap),
        throwsA(isA<GiftWrapNoSignerException>()),
      );
    });

    test('a recipient it cannot encrypt for', () async {
      await expectLater(
        giftWrap.toGiftWrap(rumor: rumorOf(alice), recipientPubkey: 'f' * 64),
        throwsA(
          isA<GiftWrapEncryptionException>()
              .having((e) => e.recipientPubkey, 'recipientPubkey', 'f' * 64)
              .having((e) => e.cause, 'cause', isNotNull),
        ),
      );
    });

    test('an unwrap keeps the signer it started with', () async {
      final wrap = await wrapForBob(rumorOf(alice));
      final switching = GiftWrap(
        signer: () {
          final current = loggedSigner;
          loggedSigner = signerOf(carol);
          return current;
        },
        eventVerifier: Bip340EventVerifier(),
        signerFactory: const Bip340SignerFactory(),
      );

      loggedSigner = signerOf(bob);
      expect(
        (await switching.fromGiftWrap(giftWrap: wrap)).rumor.content,
        'hello',
      );
      loggedSigner = signerOf(bob);
      expect(
        (await switching.fromGiftWrapUnverified(giftWrap: wrap)).rumor.content,
        'hello',
      );
    });

    test('a request the user rejects passes through', () async {
      final wrap = await wrapForBob(rumorOf(alice));

      await expectLater(
        giftWrap.fromGiftWrap(
          giftWrap: wrap,
          customSigner: _RejectingSigner(bob),
        ),
        throwsA(isA<SignerRequestRejectedException>()),
      );
    });
  });

  group('cache', () {
    test('the cache-only unwrap returns null unless a signer caches', () async {
      final wrap = await wrapForBob(rumorOf(alice));

      expect(await giftWrap.fromCachedGiftWrap(giftWrap: wrap), isNull);
      loggedSigner = null;
      expect(await giftWrap.fromCachedGiftWrap(giftWrap: wrap), isNull);
    });

    test('an unwrap fills the signer cache, later unwraps reuse it', () async {
      final wrap = await wrapForBob(rumorOf(alice));
      final bobSigner = _CountingSigner(bob);
      loggedSigner = CachedNostrSigner(
        bobSigner,
        cache: MemoryDecryptionCache(),
      );

      expect(await giftWrap.fromCachedGiftWrap(giftWrap: wrap), isNull);

      final rumor = (await giftWrap.fromGiftWrap(giftWrap: wrap)).rumor;
      expect(bobSigner.decryptions, 2);
      final cached = await giftWrap.fromCachedGiftWrap(giftWrap: wrap);
      expect(cached?.rumor.id, rumor.id);
      expect(cached?.sender, alice.publicKey);
      expect(cached?.isCryptographicallyValid, isTrue);

      await giftWrap.fromGiftWrap(giftWrap: wrap);
      expect(bobSigner.decryptions, 2);
    });

    test('a failed decryption is not cached', () async {
      final wrap = await wrapForBob(rumorOf(alice));
      loggedSigner = CachedNostrSigner(
        signerOf(carol),
        cache: MemoryDecryptionCache(),
      );

      await expectLater(
        giftWrap.fromGiftWrap(giftWrap: wrap),
        throwsA(isA<GiftWrapDecryptionException>()),
      );
      expect(await giftWrap.fromCachedGiftWrap(giftWrap: wrap), isNull);
    });
  });
}
