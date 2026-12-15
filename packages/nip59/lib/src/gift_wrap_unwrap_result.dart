import 'package:dostr_nip01/dostr_nip01.dart';

/// A gift wrap opened by `GiftWrap.fromGiftWrap`,
/// `GiftWrap.fromGiftWrapUnverified` or `GiftWrap.fromCachedGiftWrap`, with
/// its seal, its [sender], and whether its layers are valid.
final class GiftWrapUnwrapResult {
  /// Whether the seal (kind 13) has a valid signature.
  final bool isSealSignatureValid;

  /// The wrap (kind 1059).
  final Nip01Event giftWrap;

  /// The seal (kind 13) that the wrap holds.
  final Nip01Event seal;

  /// The rumor that the seal holds.
  final Nip01Event rumor;

  const GiftWrapUnwrapResult({
    required this.isSealSignatureValid,
    required this.giftWrap,
    required this.seal,
    required this.rumor,
  });

  /// The pubkey that signed the seal. The rumor's pubkey is whatever the
  /// sender wrote in it, so tell the author by this one.
  String get sender => seal.pubkey;

  /// Whether the rumor has the [sender]'s pubkey, which NIP-17 requires.
  bool get isPubkeyMatch => sender == rumor.pubkey;

  /// Whether the rumor's id matches its content.
  bool get isRumorIdValid => rumor.hasValidId;

  /// Whether the seal's signature is valid and the rumor matches its id, what
  /// `GiftWrap.fromGiftWrap` checks. It leaves out [isPubkeyMatch].
  bool get isCryptographicallyValid => isSealSignatureValid && isRumorIdValid;
}
