# dostr_nip13

[NIP-13](https://github.com/nostr-protocol/nips/blob/master/13.md) proof of work for Nostr events: mine an event until its id has enough leading zero bits, read the difficulty of an id, and check an event against the minimum you require.

Mining runs in its own isolates. On the web, it runs on the main thread in slices of 8 ms, so the page keeps rendering and handling input.

## Install

```yaml
dependencies:
  dostr_nip13: ^0.1.0
  dostr_core: ^0.1.0 # only to publish, as below
```

## Usage

```dart
import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_nip13/dostr_nip13.dart';

final event = Nip01Event(
  pubkey: signer.publicKey,
  kind: 1,
  content: 'hello nostr',
);
final mined = await Nip13.mineEvent(event, 20, cancel: screenClosed);
Nip13.getDifficulty(mined.id); // >= 20
Nip13.meetsMinimum(mined, 20); // true

final signed = await signer.sign(mined);
await RelayPublishes(relayManager: relays)
    .publish(signed, relays: [RelayUrl.parse('wss://relay.example.com')])
    .done;
```

`mineEvent` adds a `["nonce", "<nonce>", "<target>"]` tag (replacing any existing one) and returns an unsigned event, since the id changes with the nonce.
Sign it after mining with a `NostrSigner` (`signer`, for example a `Bip340Signer` of `dostr_bip340`), then publish it with `RelayPublishes` of `dostr_core`, where `relays` is the app's `RelayManager`.
The id covers the pubkey and `created_at`, so set both before mining, to the signer's pubkey, and change neither after.

Each try takes the next nonce, counting up from 0, so a difficulty `d` takes 2^d tries on average, about a million at 20.
`mineEvent` goes on until a nonce meets the target.
Once `cancel` completes, such as `screenClosed` when the user leaves the screen, it stops the isolate and throws a `MiningCancelledException`.
`maxIterations` caps the tries instead, and throws a `MiningLimitReachedException` past it.
Both are a `MiningException`.

`isolates` shares the nonces out across that many isolates, so mining goes about that many times faster on as many free cores, and drains the battery as much faster.
It defaults to 1, and the web ignores it.

## Checking

- `Nip13.meetsMinimum(event, minimum)` is what a client requiring `minimum` bits from others checks: the id has `minimum` bits or more, and the `nonce` tag does not commit to a lower target. NIP-13 lets a client reject a lower commitment even when the id has the bits, since a spammer aiming lower got lucky. An event with no committed target passes on its id, unless `requireCommitment` is true. A target that is not a decimal number, such as `0x20`, counts as none.
- `Nip13.getDifficulty(id)` counts the leading zero bits of an id, and `Nip13.checkDifficulty(id, target)` compares them with a target.
- They read the id as it is and do not recompute it. For an event you did not build, check `event.hasValidId` first, or verify the event.

## Coming from `ndk`

`ndk.proofOfWork` and the `ProofOfWork` usecase have no counterpart here.
Use the static methods of `Nip13`:

| Before | After |
| ------ | ----- |
| `ndk.proofOfWork.minePoW(event: e, targetDifficulty: d)` | `Nip13.mineEvent(e, d)` |
| `ndk.proofOfWork.getPoWDifficulty(e)` | `Nip13.getDifficulty(e.id)` |
| `ndk.proofOfWork.checkPoWDifficulty(event: e, targetDifficulty: d)` | `Nip13.checkDifficulty(e.id, d)`, or `Nip13.meetsMinimum(e, d)` to honor the commitment |
| `ndk.proofOfWork.getTargetDifficultyFromEvent(e)` | `Nip13.getTargetDifficultyFromEvent(e)` |
| `ndk.proofOfWork.powCommitment(e)` | `BigInt.one << Nip13.getDifficulty(e.id)` |
| `Nip13.validateEvent(e)` | `Nip13.meetsMinimum(e, d)`, with `d` the minimum you require |
| `Nip13.countLeadingZeroBits(id)` | `Nip13.getDifficulty(id)` |
| `Nip13.calculateCommitment(id)` | `BigInt.one << Nip13.getDifficulty(id)` |

`package:ndk/shared/nips/nip13/nip13.dart` is now `package:dostr_nip13/dostr_nip13.dart`.

`mineEvent` has no limit by default, where `ndk` gave up after 1,000,000 tries: pass `maxIterations: 1000000` for the old behavior, or a `cancel`.
It throws a `MiningException` instead of a bare `Exception`.
