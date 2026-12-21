## 0.1.2

 - `toGiftWrap` and `sealRumor` take an `expiration`, which goes on the seal, and on the wrap for `toGiftWrap`, as NIP-17 asks for a message that disappears. An `expiration` in `additionalTags` still goes on the wrap alone.

## 0.1.1

 - `toGiftWrap` and `wrapSeal` take a `wrapSigner`, which signs the wrap in place of a new key that `GiftWrap` makes and forgets, so that the caller can authenticate as the one-time key (NIP-42) on a relay that takes a wrap only from an authenticated connection, without telling it who the sender is.

## 0.1.0

 - Initial release, moved out of the `ndk` package. The README maps each `ndk` call and parameter to its replacement.
 - Each method is named after the layer it puts in or takes out, and each parameter after the layer it takes: `wrapEvent` and `unwrapEvent` are now `wrapSeal` and `unwrapSeal`, as `sealRumor` and `unsealRumor` are, and take a `seal` and a `giftWrap`. `wrapSeal` is no longer static: it uses the `signerFactory` of `GiftWrap`.
 - `fromGiftWrap` returns a `GiftWrapUnwrapResult` instead of the rumor, so that the caller always holds the seal, and its `sender`. It takes no `verifySignature`: it always checks the seal's signature and the rumor's id. `fromGiftWrapWithInfo`, which opens a wrap that fails them, is now `fromGiftWrapUnverified`, since both return a `GiftWrapUnwrapResult`.
 - `fromGiftWrap` and `unsealRumor` no longer check that the rumor has the seal's pubkey, since a rumor can have any pubkey. NIP-17 requires it: read `isPubkeyMatch` of the `GiftWrapUnwrapResult`, which `isCryptographicallyValid` leaves out, and tell the author by `sender`, not by the rumor's pubkey.
 - `fromGiftWrap` and `fromGiftWrapUnverified` read `signer` once, so that an account switch during an unwrap does not decrypt the seal with another account than the wrap.
 - `createRumor` takes a `customSigner` instead of a `customPubkey`, as every other method does, so that the rumor and the seal take their pubkey from the same signer. A rumor of another pubkey is a `Nip01Event` without `sig`.
 - `toGiftWrap` takes `additionalTags`, which go on the wrap after its `p` tag, such as a NIP-40 `expiration`.
 - `toGiftWrap` and `wrapSeal` take `beforeSign`, which gets the unsigned wrap and returns the one the one-time key signs, so that the wrap can carry a NIP-13 proof of work.
 - `wrapSeal` takes no `randomizeCreatedAtBefore`: the wrap gets `createdAt`, or else the seal's, so that one parameter sets its date. `toGiftWrap` still dates the wrap up to two days before the rumor.
 - `sealRumor` and `toGiftWrap` leave the `sig` of a signed rumor out of its seal, so that the recipient never holds a signature it could show others.
 - A seal that is not a kind `13` throws an `InvalidGiftWrapException`, whether or not signatures are verified, so that no other event its author encrypted for the recipient passes for a seal. `ndk` opened a seal of any kind.
 - `GiftWrap` throws a `GiftWrapException`: a `GiftWrapDecryptionException` when the signer cannot decrypt, an `InvalidGiftWrapException` when the wrap holds no valid seal and rumor, a `GiftWrapEncryptionException` when the signer cannot encrypt, and a `GiftWrapNoSignerException` when there is no signer. An event that is not a kind `1059` throws an `ArgumentError`. In `ndk`, they all threw a bare `Exception`, and a payload that was not JSON a `FormatException`.
 - `decryptedEventPayloads` is gone: wrap the signer in a `CachedNostrSigner` of `dostr_signer` to keep the plaintext of each wrap and seal, and `fromCachedGiftWrap`, formerly `tryFromGiftWrapFromCache`, reads its cache alone. It returns a `GiftWrapUnwrapResult` instead of the rumor, so that it tells the sender, and takes no `verifySignature`: it checks the seal's signature and the rumor's id as `fromGiftWrap` does, so that a result from the cache holds what a result from the signer holds. It returns null instead of throwing when there is no signer. The `cause` of `GiftWrapEncryptionException` and `GiftWrapDecryptionException` is required, since a signer throws instead of returning null.
 - `GiftWrapUnwrapResult` is a `final class` with a `const` constructor, and has no `isGiftWrapSignatureValid`: the wrap's signature only binds the wrap to its one-time key, and relays check it.
