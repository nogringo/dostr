# dostr_nip59

[NIP-59](https://github.com/nostr-protocol/nips/blob/master/59.md) gift wrap for Nostr: create rumors, seal them (kind `13`), wrap them with a one-time key (kind `1059`) and unwrap them back.

## Standalone

```yaml
dependencies:
  dostr_nip59: ^0.1.0
  dostr_bip340: ^0.1.0
```

```dart
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_nip59/dostr_nip59.dart';

final giftWrap = GiftWrap(
  signer: () => mySigner,
  eventVerifier: Bip340EventVerifier(),
  signerFactory: const Bip340SignerFactory(),
);

final rumor = giftWrap.createRumor(content: 'hello', kind: 14);
final wrap = await giftWrap.toGiftWrap(rumor: rumor, recipientPubkey: pubkey);
```

On the recipient's side, a kind `14` is a NIP-17 message: keep it only if the rumor has the seal's pubkey (see [Checking the sender](#checking-the-sender)).

```dart
final opened = await giftWrap.fromGiftWrap(giftWrap: wrap);
if (opened.isPubkeyMatch) {
  show(opened.rumor);
}
```

`signer` is read on each call, so it can follow whoever is logged in, for example `() => accounts.getLoggedAccount()` with [`dostr_accounts`](https://pub.dev/packages/dostr_accounts).
Every method also takes a `customSigner`.

The wrap is a signed kind `1059` event: publish it with the `RelayPublishes` of [`dostr_core`](https://pub.dev/packages/dostr_core), for example to the recipient's DM relays that `UrlSet.dm` of [`dostr_url_set`](https://pub.dev/packages/dostr_url_set) resolves to.

More in [example/](example/).

## API

- `createRumor`: an unsigned event of the signer, with no tags unless `tags` are given. A rumor of another pubkey is a `Nip01Event` without `sig`.
- `sealRumor` and `unsealRumor`: the kind `13` seal of a rumor, signed by the sender. The seal has no tags, unless `expiration` is given (see [Disappearing messages](#disappearing-messages)).
- `wrapSeal` and `unwrapSeal`: the kind `1059` wrap of a seal, signed by a one-time key.
- `toGiftWrap`: seals the rumor and wraps the seal for `recipientPubkey`. The seal and the wrap get a `created_at` up to two days before the rumor's. `expiration` goes on both (see [Disappearing messages](#disappearing-messages)). `additionalTags` go on the wrap alone, `wrapSigner` signs it (see [Relays that ask for authentication](#relays-that-ask-for-authentication)), and `beforeSign` can mine it (see [Proof of work](#proof-of-work)).
- `fromGiftWrap`: unwraps a kind `1059` and returns the seal, its `sender`, the rumor and whether the rumor has the sender's pubkey (`isPubkeyMatch`). It throws when the seal's signature is wrong or the rumor does not match its id.
- `fromGiftWrapUnverified`: the same, without throwing on a bad seal signature or rumor id: `isCryptographicallyValid` tells whether both are valid.
- `fromCachedGiftWrap`: what `fromGiftWrap` gives, with the same checks, read from the plaintexts a `CachedNostrSigner` kept, without asking the signer (see [Caching the plaintext](#caching-the-plaintext)).

## Errors

What cannot be wrapped or opened throws a `GiftWrapException`:

- `GiftWrapDecryptionException`: the signer cannot decrypt the wrap or the seal, because it is for someone else or because the signer failed. `cause` holds what the signer threw.
- `InvalidGiftWrapException`: the wrap decrypts but holds no valid seal and rumor. A payload is not an event, the seal is not a kind `13`, the seal's signature is wrong, or the rumor does not match its id. `fromGiftWrapUnverified` reports the last two instead of throwing.
- `GiftWrapEncryptionException`: the signer cannot encrypt for the recipient.
- `GiftWrapNoSignerException`: the call has no `customSigner`, and `signer` returns null.

A `SignerRequestException` of the signer, rejected or cancelled, passes through unchanged.
An event that is not a kind `1059` throws an `ArgumentError`.

## Checking the sender

The sender is the seal's pubkey, which `sender` gives: the seal is the layer they sign.
A rumor can have any pubkey, such as a random one, so `fromGiftWrap` does not compare it with the seal's: tell the author by `sender`, not by `rumor.pubkey`.
NIP-17 requires them to match: drop a message whose `isPubkeyMatch` is false.

```dart
final opened = await giftWrap.fromGiftWrap(giftWrap: wrap);
if (opened.isPubkeyMatch) {
  show(from: opened.sender, message: opened.rumor);
}
```

The wrap's signature is not checked: it only binds the wrap to its one-time key, and relays check it, as does `dostr_core` on receipt.

## Disappearing messages

[NIP-17](https://github.com/nostr-protocol/nips/blob/master/17.md) makes a message disappear with a [NIP-40](https://github.com/nostr-protocol/nips/blob/master/40.md) `expiration` on its wrap, and on its seal as well, in case it leaks.
`expiration`, in unix seconds, puts it on both:

```dart
final wrap = await giftWrap.toGiftWrap(
  rumor: rumor,
  recipientPubkey: pubkey,
  expiration: rumor.createdAt + 7 * 24 * 60 * 60,
);
```

An `expiration` in `additionalTags` goes on the wrap alone.

## Relays that ask for authentication

Some relays take a wrap only from a connection that authenticated ([NIP-42](https://github.com/nostr-protocol/nips/blob/master/42.md)).
Authenticating as the sender would tell them who wrote to the recipient. Authenticate as the one-time key instead, on the relays that accept it: make it yourself and pass it as `wrapSigner`.

```dart
final wrapSigner = const Bip340SignerFactory().createWithNewKeyPair();
final wrap = await giftWrap.toGiftWrap(
  rumor: rumor,
  recipientPubkey: pubkey,
  wrapSigner: wrapSigner,
);
final outcomes = await publishes
    .publish(wrap, relays: dmRelays, auth: AuthPolicy.allow(wrapSigner))
    .done;
```

Make a new one for each wrap, the copy you send to yourself included: a key used twice links its wraps.
Without `wrapSigner`, `GiftWrap` makes the key and forgets it once the wrap is signed.

## Proof of work

NIP-59 lets a wrap carry a [NIP-13](https://github.com/nostr-protocol/nips/blob/master/13.md) proof of work, for relays that ask for one.
A proof of work changes the wrap's id, so it cannot be added once the wrap is signed: `beforeSign` gets it unsigned and returns the one to sign.

```dart
final wrap = await giftWrap.toGiftWrap(
  rumor: rumor,
  recipientPubkey: pubkey,
  beforeSign: (wrap) => Nip13.mineEvent(wrap, 20),
);
```

`Nip13` comes from [`dostr_nip13`](https://pub.dev/packages/dostr_nip13).

## Fetching the wraps

A wrap is dated up to two days before its rumor, so a filter with `since: lastSeen` misses the messages sent after `lastSeen` whose wrap is dated before it.
Move `since` two days back, and order the messages by the rumor's `created_at`, never the wrap's:

```dart
final filter = Filter(
  kinds: [GiftWrap.kGiftWrapEventKind],
  pTags: [myPubkey],
  since: lastSeen - 2 * 24 * 60 * 60,
);
```

The overlap brings back wraps you already opened: a cache spares decrypting them again.

## Caching the plaintext

Without a cache, every unwrap asks the signer to decrypt again, which is slow with a remote signer.
Wrap the signer in a `CachedNostrSigner` of [`dostr_signer`](https://pub.dev/packages/dostr_signer): it keeps the plaintext of each wrap and seal it decrypts, and later unwraps reuse it.

```dart
final cachedSigner = CachedNostrSigner(signer, cache: MemoryDecryptionCache());
final giftWrap = GiftWrap(
  signer: () => cachedSigner,
  eventVerifier: verifier,
  signerFactory: const Bip340SignerFactory(),
);
```

`fromCachedGiftWrap` gives what `fromGiftWrap` gives, the seal and its `sender` included, from that cache alone, or null when a payload is missing, or when there is no signer or it is not a `CachedNostrSigner`.
It checks what `fromGiftWrap` checks and throws the same `InvalidGiftWrapException`, so a cache hit holds the same guarantees as a call to the signer.
`MemoryDecryptionCache` forgets everything on restart: implement `DecryptionCache` on your storage to keep the plaintexts.

## Deleting a gift wrap

The wrap is signed by a one-time key, so its author cannot delete it.
NIP-59 hands that to the recipient: relays should delete a kind `1059` whose `p` tag matches the signer of a NIP-09 deletion (kind `5`) or a NIP-62 vanish request.
Target the wrap id, the only id a relay holds: the rumor id is never published.

## Coming from `ndk`

`ndk.giftWrap` and the deep import `package:ndk/domain_layer/usecases/gift_wrap/gift_wrap.dart` become a `GiftWrap` from `package:dostr_nip59/dostr_nip59.dart`.

What changed:

| `ndk` | `dostr_nip59` |
|-------|---------------|
| `accounts` | `signer`, a function that returns the signer to use, or null |
| `eventSignerFactory` | `signerFactory` |
| `decryptedEventPayloads`, required | a `CachedNostrSigner` of `dostr_signer` as the signer |
| the static `GiftWrap.wrapEvent(sealEvent: ..., recipientPublicKey: ..., eventSignerFactory: ...)` | `giftWrap.wrapSeal(seal: ..., recipientPubkey: ...)`, with the `signerFactory` of `GiftWrap` |
| `randomizeCreatedAtBefore` of `wrapEvent` | gone: `wrapSeal` takes `createdAt`, or else the seal's, and `toGiftWrap` still dates the wrap up to two days before the rumor |
| `unwrapEvent(wrappedEvent: ...)` | `unwrapSeal(giftWrap: ...)`, which throws an `ArgumentError` for an event that is not a kind `1059` |
| `unsealRumor(sealedEvent: ...)` | `unsealRumor(seal: ...)` |
| `fromGiftWrap` returned the rumor, and took `verifySignature` | returns a `GiftWrapUnwrapResult`, so the seal and its `sender`, and always checks: `fromGiftWrapUnverified` opens a wrap that fails |
| `fromGiftWrapWithInfo` | `fromGiftWrapUnverified`, since `fromGiftWrap` returns a `GiftWrapUnwrapResult` too |
| `verifySignature` of `unsealRumor` | `verify`, since it checks the rumor's id as well as the seal's signature |
| `kGiftWrapEventkind` | `kGiftWrapEventKind` |
| `createRumor` returned a `Future` | returns the rumor |
| `customPubkey` of `createRumor` | `customSigner`, as in every other method, or a `Nip01Event` without `sig` for a rumor of another pubkey |
| `toGiftWrap` put no other tag than `p` on the wrap | takes `additionalTags` |
| the wrap could not carry a NIP-13 proof of work | `beforeSign` of `toGiftWrap` and `wrapSeal` mines it |
| a bare `Exception` | a `GiftWrapException`, or an `ArgumentError` for an event that is not a kind `1059` |
| the `sig` of a signed rumor went into its seal | is left out |
| a seal of any kind was opened | a seal that is not a kind `13` throws an `InvalidGiftWrapException` |
| `createRumor` required `tags` | they default to none |
| `fromGiftWrap` checked that the rumor has the seal's pubkey | it does not: read `isPubkeyMatch` of its result |
| `isGiftWrapSignatureValid` | gone: the wrap's signature is not checked |
| `tryFromGiftWrapFromCache` returned the rumor, and took `verifySignature` | `fromCachedGiftWrap` returns a `GiftWrapUnwrapResult`, and always checks, as `fromGiftWrap` does |
