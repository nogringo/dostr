# dostr_cashu_protocol

The [Cashu](https://cashu.space) ecash protocol in pure Dart, without Nostr: blind signatures, v4 tokens, deterministic secrets and the mint API.
It holds no state: the proofs, keysets and derivation counters are the caller's to store.

> Experimental, do not use in production.

## Install

```yaml
dependencies:
  dostr_cashu_protocol: ^0.1.0
```

## Usage

Decode a token and ask its mint which proofs are still unspent:

```dart
import 'package:http/http.dart' as http;
import 'package:dostr_cashu_protocol/dostr_cashu_protocol.dart';

final token = CashuTokenEncoder.decodedToken(encoded)!;
final mint = HttpCashuRepository(client: http.Client());

final states = await mint.checkTokenState(
  mintUrl: token.mintUrl,
  proofPubkeys: token.proofs.map((proof) => proof.Y).toList(),
);
```

A token can name its keysets by a short id, which mints do not know, so resolve it before anything else:

```dart
final keysets = await mint.getKeysets(mintUrl: token.mintUrl);
final received = token.resolveKeysetIds(keysets.map((keyset) => keyset.id));
```

Swap it for fresh proofs derived from a seed phrase (NUT-13), so they can be restored from the seed alone:

```dart
final seed = CashuSeed(
  userSeedPhrase: CashuUserSeedphrase(seedPhrase: seedPhrase),
);

final keysetInfo = keysets.firstWhere(
  (keyset) => keyset.active && keyset.unit == token.unit,
);
final keys = await mint.getKeys(
  mintUrl: token.mintUrl,
  keysetId: keysetInfo.id,
);
final keyset = CashuKeyset.fromResponses(
  keysetResponse: keysetInfo,
  keysResponse: keys.first,
);

final fee = CashuTools.calculateInputFees(
  proofs: received.proofs,
  inputFeePPKs: {for (final keyset in keysets) keyset.id: keyset.inputFeePPK},
);
final outputs = await CashuBdhke.createBlindedMsgForAmounts(
  keysetId: keyset.id,
  amounts: CashuTools.splitAmount(
    CashuTools.sumOfProofs(proofs: received.proofs) - fee,
  ),
  cashuSeed: seed,
  cashuSeedSecretGenerator: DartCashuKeyDerivation(),
  nextCounter: () => counters.next(keyset.id),
);

final signatures = await mint.swap(
  mintUrl: token.mintUrl,
  proofs: received.proofs,
  outputs: outputs.map((output) => output.blindedMessage).toList(),
);

final proofs = CashuBdhke.unblindSignatures(
  mintSignatures: signatures,
  blindedMessages: outputs,
  mintPublicKeys: keyset,
);
```

The mint returns the signatures in the order of the outputs, which `swap` sends as given: sort the outputs by amount (NUT-03), here already done by `splitAmount`, and unblind them in that order.

`nextCounter` hands out the derivation counter of each output, here from the app's own `counters` store.
Persist it before the swap: a counter used twice derives an output the mint already signed.

### Checking signatures

`CashuBdhke.unblindSignatures` throws a `CashuInvalidSignatureException` when the mint did not sign with its published key.
It always checks on a v3 keyset, and on an older one when the mint sends a DLEQ proof (NUT-12).
`CashuBdhke.verifyProof` does the same for a proof received in a token, without asking the mint, so it cannot tell whether the proof is already spent.
It returns null when a proof of an older keyset has no DLEQ proof.

### Paying an invoice

A melt answers once the payment settles, so `meltTokens` has no timeout unless you give `HttpCashuRepository` a `meltTimeout`.
When the answer gets lost, `checkMeltQuoteState` has the preimage and the NUT-08 change too: keep the blank outputs until then to unblind it.

### Errors

```dart
try {
  await mint.swap(mintUrl: mintUrl, proofs: proofs, outputs: outputs);
} on CashuMintException catch (e) {
  if (e.error == CashuErrorCode.proofsAlreadySpent) {
    // someone else redeemed the token
  }
}
```

A mint that refuses throws a `CashuMintException`, with its error code.
One that does not answer in time throws a `TimeoutException`, and one whose answer does not follow the NUTs a `FormatException`.

### v3 keysets

On a v3 keyset (NUT-02, ids that start with `02`), a mint signs on BLS12-381 and each proof is spent with a private key.
The same calls handle them:

- The proofs of `unblindSignatures` hold their key in `spendInfo.privateKey`. `swap` and `meltTokens` sign with it, and a token carries it. Store it with the proof: `CashuProof.toJson` is what the mint gets and leaves it out.
- `meltTokens` needs `quoteTotal`, the amount of the quote plus its fee reserve.
- `mintTokens` needs the `amountIssued` of a quote that was already partly issued.

Only bearer proofs are covered. Spending conditions (NUT-10, NUT-28) are kept in tokens, but not built, checked or spent: `verifyProof` refuses them, and spending one takes a `witness` you make yourself, over `CashuTransaction.inputDigest`.

The BLS12-381 arithmetic is in pure Dart, passes the test vectors of the NUTs and does not run in constant time.

### Animated QR codes

Show a token too large for one QR code as an animated QR code (NUT-16):

```dart
final encoder = CashuTokenUrEncoder.createMultiPartEncoder(token: token);
Timer.periodic(const Duration(milliseconds: 200), (_) {
  showQrCode(encoder.nextPart());
});
```

And scan one:

```dart
final decoder = CashuTokenUrEncoder.createMultiPartDecoder();

void onScan(String frame) {
  decoder.receivePart(frame);
  if (!decoder.isComplete()) return;
  final token = CashuTokenUrEncoder.decodeFromMultiPartDecoder(decoder);
}
```

The frames can come in any order and some can be missed: the decoder only needs enough of them, and `estimatedPercentComplete()` tells how far it is.
Each frame is a `ur:bytes` Uniform Resource that holds the serialized `cashuB` token, as cashu.me writes and reads it.
A token that fits in one QR code goes in as its `cashuB` string.

## What it covers

- NUT-00: blind signatures (`CashuBdhke`, `CashuTools.hashToCurve`) and v4 `cashuB` tokens (`CashuTokenEncoder`). V3 `cashuA` tokens are not supported.
- NUT-01, NUT-02: keys and keysets (`CashuKeyset`), v3 ones included, and input fees (`CashuTools.calculateInputFees`). Keyset ids are not checked against their keys.
- NUT-03, NUT-04, NUT-05: swap, mint and melt, through `CashuRepository`, whose `HttpCashuRepository` talks to the mint over an `http.Client`.
- NUT-06: mint info (`CashuMintInfo`).
- NUT-07: proof states.
- NUT-09: restore.
- NUT-12: DLEQ proofs (`CashuDleq`).
- NUT-13: deterministic secrets from a BIP-39 seed phrase (`CashuSeed`, `DartCashuKeyDerivation`), for the three keyset id versions.
- NUT-16: animated QR codes (`CashuTokenUrEncoder`), on the Uniform Resources of a copy of [dart-bc-ur](https://github.com/bukata-sa/dart-bc-ur) by Aleksandr Bukata, MIT licensed (see `lib/src/ur/LICENSE`).
- NUT-20: mint quotes locked to a key that `CashuKeyDerivation.deriveQuoteKey` derives from the seed, and signed when minting.

A decoded v4 token holds its keyset ids and signatures in lowercase hex, as mints do.
A blinding factor that `CashuBdhke.blindMessage` generates is a uniformly random secp256k1 scalar.

## Coming from `ndk_cashu`

These types used to live in `ndk_cashu`.
Besides the import:

- `CashuRepo` is `CashuRepository`, and `CashuRepoImpl` is `HttpCashuRepository`.
- `CashuBdhke.createBlindedMsgForAmounts` takes a `nextCounter` callback instead of `cacheManager` and `mintUrl`, and throws when it cannot derive an output instead of leaving it out.
- `CashuBdhke.unblindSignatures` pairs signatures and outputs by position, as the mint returns them, and takes each amount from the signature. It accepts fewer signatures than outputs, for NUT-08 change.
- `HttpCashuRepository.swap` no longer sorts the outputs: sort them before.
- `kQuoteKeyDerivationCounterSlot` is not here, as it names a storage slot.
- `CashuConfig` is not here. Its protocol constants are `CashuTools.apiVersion`, `CashuTools.hashToCurveDomainSeparator` and `HttpCashuRepository.networkTimeout`.
- `CashuBdhke.blindMessage` takes the `keysetId`, which tells the curve.
- `CashuProofState.unspend` and `spend` are `unspent` and `spent`, and `CashuMeltResponse.qoteId` is `quoteId`.
- `CashuSeed.setSeedPhrase` is synchronous: drop the `await`.
- A refusal of the mint is a `CashuMintException` instead of an `Exception`.
- `CashuQuoteState` has an `issued` state, and an unknown quote or proof state throws a `FormatException` instead of reading as unpaid or unspent.
