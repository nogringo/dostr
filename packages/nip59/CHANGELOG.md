## 0.1.0

 - Initial release, moved out of the `ndk` package.
 - `GiftWrap` takes its factory as `signerFactory` instead of `eventSignerFactory`. `wrapEvent` is no longer static: it uses that factory instead of taking one.
 - `toGiftWrap` takes `additionalTags`, which go on the wrap after its `p` tag, such as a NIP-40 `expiration`.
 - `sealRumor` and `toGiftWrap` leave the `sig` of a signed rumor out of its seal, so that the recipient never holds a signature it could show others.
 - A seal that is not a kind `13` throws an `InvalidGiftWrapException`, whether or not signatures are verified, so that no other event its author encrypted for the recipient passes for a seal. `ndk` opened a seal of any kind.
 - `GiftWrap` throws a `GiftWrapException`: a `GiftWrapDecryptionException` when the signer cannot decrypt, an `InvalidGiftWrapException` when the wrap holds no valid seal and rumor, a `GiftWrapEncryptionException` when the signer cannot encrypt, and a `GiftWrapNoSignerException` when there is no signer. An event that is not a kind `1059` throws an `ArgumentError`. In `ndk`, they all threw a bare `Exception`, and a payload that was not JSON a `FormatException`.
 - `decryptedEventPayloads` is gone: wrap the signer in a `CachedNostrSigner` of `dostr_signer` to keep the plaintext of each wrap and seal, and `tryFromGiftWrapFromCache` reads its cache alone. It returns a `GiftWrapUnwrapResult`, as `fromGiftWrapWithInfo` does, instead of the rumor, so that it tells the sender, and takes no `verifySignature`. The `cause` of `GiftWrapEncryptionException` and `GiftWrapDecryptionException` is required, since a signer throws instead of returning null.
 - `createRumor` returns the rumor instead of a `Future`, and its `tags` default to none.
 - `fromGiftWrap` and `unsealRumor` no longer check that the rumor has the seal's pubkey, since a rumor can have any pubkey. NIP-17 requires it: read `isPubkeyMatch` of `fromGiftWrapWithInfo` or `tryFromGiftWrapFromCache`, which `isCryptographicallyValid` leaves out.
 - `GiftWrapUnwrapResult` is a `final class` with a `const` constructor, and has no `isGiftWrapSignatureValid`: the wrap's signature only binds the wrap to its one-time key, and relays check it.
 - `recipientPublicKey` of `wrapEvent` is now `recipientPubkey`, as in `toGiftWrap`, and `kGiftWrapEventkind` is now `kGiftWrapEventKind`.
