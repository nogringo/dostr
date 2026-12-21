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

  /// Makes the one-time key of each wrap that is not given a `wrapSigner`.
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
  /// rumor's. [wrapSigner], [additionalTags] and [beforeSign] work as in
  /// [wrapSeal].
  ///
  /// [expiration], in unix seconds, makes the message disappear (NIP-17): it
  /// goes in a NIP-40 tag on the wrap, before [additionalTags], and on the
  /// seal, in case it leaks.
  Future<Nip01Event> toGiftWrap({
    required Nip01Event rumor,
    required String recipientPubkey,
    NostrSigner? customSigner,
    NostrSigner? wrapSigner,
    int? expiration,
    List<List<String>>? additionalTags,
    Future<Nip01Event> Function(Nip01Event wrap)? beforeSign,
  }) async {
    final seal = await sealRumor(
      rumor: rumor,
      recipientPubkey: recipientPubkey,
      customSigner: customSigner,
      expiration: expiration,
    );
    return wrapSeal(
      recipientPubkey: recipientPubkey,
      seal: seal,
      wrapSigner: wrapSigner,
      additionalTags: [..._expirationTags(expiration), ...?additionalTags],
      createdAt: _randomCreatedAtBefore(rumor.createdAt),
      beforeSign: beforeSign,
    );
  }

  /// [giftWrap] opened, with its seal and its
  /// [GiftWrapUnwrapResult.sender].
  ///
  /// It checks the seal's signature, and that the rumor matches its id. It
  /// checks neither the wrap's signature, which only binds the wrap to its
  /// one-time key, nor that the rumor has the seal's pubkey, since a rumor can
  /// have any pubkey. NIP-17 requires the latter: check
  /// [GiftWrapUnwrapResult.isPubkeyMatch].
  ///
  /// Throws an [ArgumentError] when [giftWrap] is not a kind 1059, a
  /// [GiftWrapNoSignerException] when there is no signer, a
  /// [GiftWrapDecryptionException] when it cannot be decrypted, and an
  /// [InvalidGiftWrapException] when it does not hold a valid seal and rumor.
  /// A request the user rejected or cancelled throws the signer's
  /// [SignerRequestException].
  Future<GiftWrapUnwrapResult> fromGiftWrap({
    required Nip01Event giftWrap,
    NostrSigner? customSigner,
  }) async {
    final (seal, rumor) = await _open(giftWrap, customSigner, verify: true);
    return _verified(giftWrap, seal, rumor);
  }

  /// What [fromGiftWrap] gives, read from the cache of a [CachedNostrSigner]
  /// alone, without asking it to decrypt.
  ///
  /// It checks what [fromGiftWrap] checks, and throws an
  /// [InvalidGiftWrapException] when the cache holds no valid seal and rumor.
  /// Returns null when there is no signer, when it is not a
  /// [CachedNostrSigner], or when the wrap or the seal is not in its cache.
  Future<GiftWrapUnwrapResult?> fromCachedGiftWrap({
    required Nip01Event giftWrap,
    NostrSigner? customSigner,
  }) async {
    _checkKind(giftWrap);
    final signer = customSigner ?? this.signer();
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
    await _checkSealSignature(seal);

    final cachedRumorJson = await signer.decryptNip44FromCache(
      ciphertext: seal.content,
      senderPubkey: seal.pubkey,
    );
    if (cachedRumorJson == null) {
      return null;
    }
    final rumor = _parseEvent(cachedRumorJson, 'rumor');
    _checkRumorId(rumor);
    return _verified(giftWrap, seal, rumor);
  }

  /// [giftWrap] opened, with its seal and whether its layers are valid.
  ///
  /// Unlike [fromGiftWrap], it does not throw when the seal's signature or the
  /// rumor's id is wrong: check [GiftWrapUnwrapResult.isCryptographicallyValid],
  /// and [GiftWrapUnwrapResult.isPubkeyMatch] where the rumor must have the
  /// seal's pubkey. It throws the rest as [fromGiftWrap] does.
  Future<GiftWrapUnwrapResult> fromGiftWrapUnverified({
    required Nip01Event giftWrap,
    NostrSigner? customSigner,
  }) async {
    final (seal, rumor) = await _open(giftWrap, customSigner, verify: false);
    return _withInfo(giftWrap, seal, rumor);
  }

  /// Reads the signer once, so that an account switch cannot split an unwrap.
  Future<(Nip01Event, Nip01Event)> _open(
    Nip01Event giftWrap,
    NostrSigner? customSigner, {
    required bool verify,
  }) async {
    _checkKind(giftWrap);
    final signer = _getSigner(customSigner: customSigner);
    final seal = await unwrapSeal(giftWrap: giftWrap, customSigner: signer);
    final rumor = await unsealRumor(
      seal: seal,
      customSigner: signer,
      verify: verify,
    );
    return (seal, rumor);
  }

  static GiftWrapUnwrapResult _verified(
    Nip01Event giftWrap,
    Nip01Event seal,
    Nip01Event rumor,
  ) => GiftWrapUnwrapResult(
    isSealSignatureValid: true,
    giftWrap: giftWrap,
    seal: seal,
    rumor: rumor,
  );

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

  /// An unsigned event of the signer, the pubkey [sealRumor] signs the seal
  /// with. A rumor of another pubkey is a [Nip01Event] without `sig`.
  Nip01Event createRumor({
    NostrSigner? customSigner,
    required String content,
    required int kind,
    List<List<String>> tags = const [],
  }) => Nip01Event(
    pubkey: _getSigner(customSigner: customSigner).publicKey,
    kind: kind,
    tags: tags,
    content: content,
  );

  /// [rumor] encrypted for [recipientPubkey] in a kind 13 seal signed by the
  /// signer, without the rumor's `sig`.
  ///
  /// The seal gets [createdAt], or else a random one up to two days before the
  /// rumor's.
  ///
  /// [expiration], in unix seconds, is the only tag a seal can have: NIP-59
  /// wants none, and NIP-17 asks for this one on a message that disappears.
  /// Its wrap needs it too, which [toGiftWrap] does.
  Future<Nip01Event> sealRumor({
    required Nip01Event rumor,
    required String recipientPubkey,
    NostrSigner? customSigner,
    int? createdAt,
    int? expiration,
  }) async {
    final signer = _getSigner(customSigner: customSigner);
    final seal = Nip01Event(
      pubkey: signer.publicKey,
      kind: kSealEventKind,
      tags: _expirationTags(expiration),
      content: await _encrypt(
        signer,
        rumor.withoutSig().toJsonString(),
        recipientPubkey,
      ),
      createdAt: createdAt ?? _randomCreatedAtBefore(rumor.createdAt),
    );
    return signer.sign(seal);
  }

  /// The rumor that [seal], a kind 13, holds.
  ///
  /// Unless [verify] is false, it checks the seal's signature before
  /// decrypting it, and that the rumor matches its id. Throws an
  /// [InvalidGiftWrapException] when [seal] is not a kind 13.
  Future<Nip01Event> unsealRumor({
    required Nip01Event seal,
    NostrSigner? customSigner,
    bool verify = true,
  }) async {
    _checkSealKind(seal);
    if (verify) {
      await _checkSealSignature(seal);
    }
    final signer = _getSigner(customSigner: customSigner);
    final rumor = _parseEvent(await _decrypt(seal, signer), 'rumor');
    if (verify) {
      _checkRumorId(rumor);
    }
    return rumor;
  }

  /// [seal] encrypted for [recipientPubkey] in a kind 1059 wrap, signed by a
  /// one-time key, with a `p` tag for the recipient and then [additionalTags],
  /// such as a NIP-40 `expiration`.
  ///
  /// The wrap gets [createdAt], or else the seal's.
  ///
  /// [wrapSigner] holds the one-time key, for a caller that needs it after the
  /// wrap is signed, such as to authenticate as it on the recipient's relays
  /// (NIP-42). Make a new one for each wrap: a key used twice links its wraps,
  /// and the sender's own tells who wrote them. Without it, a new key signs the
  /// wrap and is gone.
  ///
  /// [beforeSign] gets the unsigned wrap and returns the one to sign, such as
  /// one mined by `Nip13.mineEvent` of `dostr_nip13`: a proof of work changes
  /// the id, so it cannot be added once the wrap is signed.
  Future<Nip01Event> wrapSeal({
    required String recipientPubkey,
    required Nip01Event seal,
    NostrSigner? wrapSigner,
    List<List<String>>? additionalTags,
    int? createdAt,
    Future<Nip01Event> Function(Nip01Event wrap)? beforeSign,
  }) async {
    final ephemeralSigner = wrapSigner ?? signerFactory.createWithNewKeyPair();
    final unsigned = Nip01Event(
      pubkey: ephemeralSigner.publicKey,
      kind: kGiftWrapEventKind,
      tags: [
        ['p', recipientPubkey],
        ...?additionalTags,
      ],
      content: await _encrypt(
        ephemeralSigner,
        seal.toJsonString(),
        recipientPubkey,
      ),
      createdAt: createdAt ?? seal.createdAt,
    );
    return ephemeralSigner.sign(
      beforeSign == null ? unsigned : await beforeSign(unsigned),
    );
  }

  /// The seal that [giftWrap] holds.
  ///
  /// Throws an [ArgumentError] when [giftWrap] is not a kind 1059, and an
  /// [InvalidGiftWrapException] when it holds no kind 13 event.
  Future<Nip01Event> unwrapSeal({
    required Nip01Event giftWrap,
    NostrSigner? customSigner,
  }) async {
    _checkKind(giftWrap);
    final signer = _getSigner(customSigner: customSigner);
    return _checkSealKind(
      _parseEvent(await _decrypt(giftWrap, signer), 'seal'),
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

  static List<List<String>> _expirationTags(int? expiration) => [
    if (expiration != null) ['expiration', '$expiration'],
  ];

  static int _randomCreatedAtBefore(int referenceCreatedAt) {
    return referenceCreatedAt -
        _random.nextInt(_createdAtRandomizationWindowSeconds) -
        1;
  }
}
