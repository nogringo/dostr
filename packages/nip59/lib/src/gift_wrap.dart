import 'dart:convert';
import 'dart:math';

import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:dostr_signer/dostr_signer.dart';

import 'gift_wrap_exceptions.dart';
import 'gift_wrap_unwrap_result.dart';

/// Creates rumors, seals them (kind 13), wraps the seals with a one-time key
/// (kind 1059) and opens the wraps back (NIP-59).
class GiftWrap {
  static const int kSealEventKind = 13;
  static const int kGiftWrapEventKind = 1059;
  static const int _createdAtRandomizationWindowSeconds = 172800;
  static final Random _random = Random.secure();

  /// Signer used when a call gets no `customSigner`, such as the logged-in
  /// account's, or null when there is none.
  final NostrSigner? Function() signer;
  final EventVerifier eventVerifier;

  /// Makes the one-time key of each wrap.
  final LocalSignerFactory signerFactory;

  GiftWrap({
    required this.signer,
    required this.eventVerifier,
    required this.signerFactory,
  });

  NostrSigner _getSigner({NostrSigner? customSigner}) =>
      customSigner ?? signer() ?? (throw const GiftWrapNoSignerException());

  /// [rumor] sealed by the signer and wrapped for [recipientPubkey], ready to
  /// publish.
  ///
  /// The seal and the wrap get a `created_at` up to two days before the
  /// rumor's. [additionalTags] go on the wrap after its `p` tag, such as a
  /// NIP-40 `expiration`.
  Future<Nip01Event> toGiftWrap({
    required Nip01Event rumor,
    required String recipientPubkey,
    NostrSigner? customSigner,
    List<List<String>>? additionalTags,
  }) async {
    final seal = await sealRumor(
      rumor: rumor,
      recipientPubkey: recipientPubkey,
      customSigner: customSigner,
    );
    return wrapEvent(
      recipientPubkey: recipientPubkey,
      sealEvent: seal,
      additionalTags: additionalTags,
      randomizeCreatedAtBefore: rumor.createdAt,
    );
  }

  /// The rumor that [giftWrap] holds.
  ///
  /// Unless [verifySignature] is false, it checks the seal's signature, and
  /// that the rumor matches its id.
  ///
  /// It checks neither the wrap's signature, which only binds the wrap to its
  /// one-time key, nor that the rumor has the seal's pubkey, since a rumor can
  /// have any pubkey. NIP-17 requires the latter: use [fromGiftWrapWithInfo]
  /// and its [GiftWrapUnwrapResult.isPubkeyMatch].
  ///
  /// Throws an [ArgumentError] when [giftWrap] is not a kind 1059, a
  /// [GiftWrapDecryptionException] when it cannot be decrypted, and an
  /// [InvalidGiftWrapException] when it does not hold a valid seal and rumor.
  Future<Nip01Event> fromGiftWrap({
    required Nip01Event giftWrap,
    NostrSigner? customSigner,
    bool verifySignature = true,
  }) async {
    _checkKind(giftWrap);
    final seal = await unwrapEvent(
      wrappedEvent: giftWrap,
      customSigner: customSigner,
    );
    return unsealRumor(
      sealedEvent: seal,
      customSigner: customSigner,
      verifySignature: verifySignature,
    );
  }

  /// What [fromGiftWrapWithInfo] gives, read from the cache of a
  /// [CachedNostrSigner] alone, without asking it to decrypt.
  ///
  /// Returns null when the signer is not a [CachedNostrSigner], or when the
  /// wrap or the seal is not in its cache.
  Future<GiftWrapUnwrapResult?> tryFromGiftWrapFromCache({
    required Nip01Event giftWrap,
    NostrSigner? customSigner,
  }) async {
    _checkKind(giftWrap);
    final signer = _getSigner(customSigner: customSigner);
    if (signer is! CachedNostrSigner) {
      return null;
    }

    final cachedSealJson = await signer.decryptNip44FromCache(
      ciphertext: giftWrap.content,
      senderPubkey: giftWrap.pubkey,
    );
    if (cachedSealJson == null) {
      return null;
    }
    final seal = _checkSealKind(_parseEvent(cachedSealJson, 'seal'));

    final cachedRumorJson = await signer.decryptNip44FromCache(
      ciphertext: seal.content,
      senderPubkey: seal.pubkey,
    );
    if (cachedRumorJson == null) {
      return null;
    }
    return _withInfo(giftWrap, seal, _parseEvent(cachedRumorJson, 'rumor'));
  }

  /// [giftWrap] opened, with its seal and whether its layers are valid.
  ///
  /// Unlike [fromGiftWrap], it does not throw when the seal's signature or the
  /// rumor's id is wrong: check [GiftWrapUnwrapResult.isCryptographicallyValid],
  /// and [GiftWrapUnwrapResult.isPubkeyMatch] where the rumor must have the
  /// seal's pubkey. It still throws when [giftWrap] cannot be decrypted, a
  /// payload is not an event, or the seal is not a kind 13.
  Future<GiftWrapUnwrapResult> fromGiftWrapWithInfo({
    required Nip01Event giftWrap,
    NostrSigner? customSigner,
  }) async {
    _checkKind(giftWrap);
    final seal = await unwrapEvent(
      wrappedEvent: giftWrap,
      customSigner: customSigner,
    );
    final rumor = await unsealRumor(
      sealedEvent: seal,
      customSigner: customSigner,
      verifySignature: false,
    );
    return _withInfo(giftWrap, seal, rumor);
  }

  Future<GiftWrapUnwrapResult> _withInfo(
    Nip01Event giftWrap,
    Nip01Event seal,
    Nip01Event rumor,
  ) async => GiftWrapUnwrapResult(
    isSealSignatureValid: await eventVerifier.verify(seal),
    giftWrap: giftWrap,
    seal: seal,
    rumor: rumor,
  );

  /// An unsigned event of [customPubkey], or else of the signer.
  Nip01Event createRumor({
    String? customPubkey,
    required String content,
    required int kind,
    List<List<String>> tags = const [],
  }) => Nip01Event(
    pubkey: customPubkey ?? _getSigner().publicKey,
    kind: kind,
    tags: tags,
    content: content,
  );

  /// [rumor] encrypted for [recipientPubkey] in a kind 13 seal signed by the
  /// signer, without the rumor's `sig`.
  ///
  /// The seal gets [createdAt], or else a random one up to two days before the
  /// rumor's.
  Future<Nip01Event> sealRumor({
    required Nip01Event rumor,
    required String recipientPubkey,
    NostrSigner? customSigner,
    int? createdAt,
  }) async {
    final signer = _getSigner(customSigner: customSigner);
    final seal = Nip01Event(
      pubkey: signer.publicKey,
      kind: kSealEventKind,
      tags: const [],
      content: await _encrypt(
        signer,
        rumor.withoutSig().toJsonString(),
        recipientPubkey,
      ),
      createdAt: createdAt ?? _randomCreatedAtBefore(rumor.createdAt),
    );
    return signer.sign(seal);
  }

  /// The rumor that [sealedEvent], a kind 13 seal, holds.
  ///
  /// [verifySignature] works as in [fromGiftWrap]. Throws an
  /// [InvalidGiftWrapException] when [sealedEvent] is not a kind 13.
  Future<Nip01Event> unsealRumor({
    required Nip01Event sealedEvent,
    NostrSigner? customSigner,
    bool verifySignature = true,
  }) async {
    _checkSealKind(sealedEvent);
    if (verifySignature) {
      await _checkSealSignature(sealedEvent);
    }
    final signer = _getSigner(customSigner: customSigner);
    final rumor = _parseEvent(await _decrypt(sealedEvent, signer), 'rumor');
    if (verifySignature) {
      _checkRumorId(rumor);
    }
    return rumor;
  }

  /// [sealEvent] encrypted for [recipientPubkey] in a kind 1059 wrap, signed
  /// by a one-time key, with a `p` tag for the recipient and then
  /// [additionalTags].
  ///
  /// The wrap gets [createdAt], or else a random one up to two days before
  /// [randomizeCreatedAtBefore], or else the seal's.
  Future<Nip01Event> wrapEvent({
    required String recipientPubkey,
    required Nip01Event sealEvent,
    List<List<String>>? additionalTags,
    int? createdAt,
    int? randomizeCreatedAtBefore,
  }) async {
    final ephemeralSigner = signerFactory.createWithNewKeyPair();
    final giftWrap = Nip01Event(
      pubkey: ephemeralSigner.publicKey,
      kind: kGiftWrapEventKind,
      tags: [
        ['p', recipientPubkey],
        ...?additionalTags,
      ],
      content: await _encrypt(
        ephemeralSigner,
        sealEvent.toJsonString(),
        recipientPubkey,
      ),
      createdAt:
          createdAt ??
          (randomizeCreatedAtBefore != null
              ? _randomCreatedAtBefore(randomizeCreatedAtBefore)
              : sealEvent.createdAt),
    );
    return ephemeralSigner.sign(giftWrap);
  }

  /// The seal that [wrappedEvent], a kind 1059 wrap, holds.
  ///
  /// Throws an [InvalidGiftWrapException] when it holds no kind 13 event.
  Future<Nip01Event> unwrapEvent({
    required Nip01Event wrappedEvent,
    NostrSigner? customSigner,
  }) async {
    final signer = _getSigner(customSigner: customSigner);
    return _checkSealKind(
      _parseEvent(await _decrypt(wrappedEvent, signer), 'seal'),
    );
  }

  Future<String> _encrypt(
    NostrSigner signer,
    String plaintext,
    String recipientPubkey,
  ) => _callSigner(
    () => signer.encryptNip44(
      plaintext: plaintext,
      recipientPubkey: recipientPubkey,
    ),
    (cause) => GiftWrapEncryptionException(recipientPubkey, cause: cause),
  );

  Future<String> _decrypt(Nip01Event event, NostrSigner signer) => _callSigner(
    () => signer.decryptNip44(
      ciphertext: event.content,
      senderPubkey: event.pubkey,
    ),
    (cause) => GiftWrapDecryptionException(event.id, cause: cause),
  );

  /// A request the user cancelled or rejected passes through unchanged.
  static Future<String> _callSigner(
    Future<String> Function() call,
    GiftWrapException Function(Object cause) failure,
  ) async {
    try {
      return await call();
    } on SignerRequestCancelledException {
      rethrow;
    } on SignerRequestRejectedException {
      rethrow;
    } on Exception catch (e) {
      throw failure(e);
    }
  }

  static void _checkKind(Nip01Event giftWrap) {
    if (giftWrap.kind != kGiftWrapEventKind) {
      throw ArgumentError.value(
        giftWrap.kind,
        'giftWrap.kind',
        'is not a gift wrap ($kGiftWrapEventKind)',
      );
    }
  }

  /// Any other event its author encrypted for the recipient would pass for a
  /// seal.
  static Nip01Event _checkSealKind(Nip01Event seal) =>
      seal.kind == kSealEventKind
      ? seal
      : throw const InvalidGiftWrapException(
          'the seal is not a kind $kSealEventKind',
        );

  Future<void> _checkSealSignature(Nip01Event seal) async {
    if (!await eventVerifier.verify(seal)) {
      throw const InvalidGiftWrapException("the seal's signature is invalid");
    }
  }

  static Nip01Event _parseEvent(String json, String name) {
    Object? data;
    try {
      data = jsonDecode(json);
    } on FormatException {
      data = null;
    }
    return Nip01Event.tryFromJson(data) ??
        (throw InvalidGiftWrapException('the $name is not an event'));
  }

  static void _checkRumorId(Nip01Event rumor) {
    if (!rumor.hasValidId) {
      throw const InvalidGiftWrapException(
        "the rumor's id does not match its content",
      );
    }
  }

  static int _randomCreatedAtBefore(int referenceCreatedAt) {
    return referenceCreatedAt -
        _random.nextInt(_createdAtRandomizationWindowSeconds) -
        1;
  }
}
