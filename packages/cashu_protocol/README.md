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
    keyset: keyset,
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

`CashuBdhke.unblindSignatures` throws a `FormatException` when the mint did not sign every output for the amount it asks, and a `CashuInvalidSignatureException` when it did not sign with its published key.
It always checks on a v3 keyset, and on an older one when the mint sends a DLEQ proof (NUT-12).
`CashuBdhke.verifyProof` does the same for a proof received in a token, without asking the mint, so it cannot tell whether the proof is already spent.
It returns null when it cannot tell, on an older keyset: the proof has no DLEQ proof, or its secret holds spending conditions other than P2PK, or P2PK with `SIG_ALL`, which are not checked. Only accept a payment offline on `true`.

### Minting from an onchain payment

Leave out the `amount` of `getMintQuote` with the `onchain` method (NUT-30): the quote has none, and whatever reaches its `request`, a Bitcoin address, can be minted once confirmed.
The address can be paid several times, so ask `getMintQuoteByQuoteId` again, mint up to `amountPaid` minus `amountIssued`, and give that `amountIssued` to `mintTokens`.
Ignore an answer whose `updatedAt` is lower than the one you stored: it is stale.
Mint with the `quoteKey` of the first quote: the mint only knows its public key, so that of a quote fetched by its id is null.
A payment below the `min_amount` of the mint, or that it first sees after the `expiry`, is lost.

### Paying an invoice

A melt answers once the payment settles, so `meltTokens` has no timeout unless you give `HttpCashuRepository` a `meltTimeout`.
An onchain quote (NUT-30) has `feeOptions` instead of one fee reserve: give the index of one to `total` and to `meltTokens`. Its melt answers at once as pending, so ask `checkMeltQuoteState` until it is paid.
When the answer gets lost, `checkMeltQuoteState` has the preimage and the NUT-08 change too: keep the blank outputs until then.
Unblind the change with `CashuBdhke.unblindBlankOutputs`: the mint sets the amounts, and signs only the outputs it needs.

### Restoring from the seed

Derive the outputs again from counter 0, with an amount of 0 as the mint tells the real ones, and ask the mint which ones it signed (NUT-09):

```dart
final (restoredOutputs, signatures) = await mint.restore(
  mintUrl: mintUrl,
  outputs: outputs.map((output) => output.blindedMessage).toList(),
);
final proofs = CashuBdhke.unblindRestored(
  restoredOutputs: restoredOutputs,
  mintSignatures: signatures,
  blindedMessages: outputs,
  mintPublicKeys: keyset,
);
```

The mint leaves out the outputs it never signed, and `unblindRestored` finds which of yours each signature is for.
Some proofs may be spent already: ask `checkTokenState`.

### Storing proofs and outputs

`CashuProof` and `CashuBlindedMessageItem` have a `toJson` and a `fromJson` for the storage of the app.
Their JSON holds private keys and blinding factors in clear, so never send it to the mint: `CashuProof.toServerMap` is what the mint gets.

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
A mint that cannot be reached, or a connection that drops, throws the `ClientException` of `package:http`.

After a `TimeoutException` or a `ClientException`, the mint may still have done what you asked, so keep the outputs.
Make the same call again, with the same proofs and outputs: it sends the same request, and a mint that lists its path in `mintInfo.nuts[19]?.cachedEndpoints` gives the answer that got lost (NUT-19).
With another mint, or once the `ttl` of its cache is over, get the signatures of a swap or a mint with `restore`.

### v3 keysets

On a v3 keyset (NUT-02, ids that start with `02`), a mint signs on BLS12-381 and each proof is spent with a private key.
The same calls handle them:

- The proofs of `unblindSignatures` hold their key in `spendInfo.privateKey`. `swap` and `meltTokens` sign with it, and a token carries it. `CashuProof.toJson` stores it with the proof, and `toServerMap`, what the mint gets, leaves it out.
- `meltTokens` needs `quoteTotal`, the `total()` of the quote: its amount plus its fee reserve.
- `mintTokens` needs the `amountIssued` of a quote that was already partly issued.

A mint can give each user other keys to tell them apart, so `CashuKeyset.fromResponses` throws a `FormatException` when a keyset id is not the one of its keys, on every version of NUT-02.

The BLS12-381 arithmetic is in Dart, passes the test vectors of the NUTs and does not run in constant time.
On the web it computes with the BigInt of JavaScript.
On an Apple Silicon laptop, in Chrome as in a native app, `unblindSignatures` takes about 0.1 s for 10 outputs of different amounts, and `verifyProof` about 15 ms.
Both are synchronous.

### Spending conditions

On a v3 keyset, lock an output to someone's public key (NUT-28), here with a refund to the sender after a time (NUT-10):

```dart
final output = CashuBdhke.createLockedMsg(
  keysetId: keyset.id,
  amount: 8,
  lock: CashuLock.toKey(
    receiverPublicKey,
    leaves: [
      CashuConditionLeaf.after(time: refundTime, keys: [senderPublicKey]),
    ],
  ),
);
```

Swap for it and unblind it like any other output, and send the proof in a token.
Make a lock for each output, and store the output before the swap: the seed phrase cannot restore it.
Public keys are compressed, so put `02` in front of a Nostr one.

`CashuLock.toConditions` locks to the leaves only, for a hashlock or several signers: `CashuConditionLeaf` has `threshold`, `after`, `hashlock` and `commit`.
A mint refuses to spend the types it does not list in `mintInfo.nuts[10]?.leaves`, so check their `CashuLeafType.id` there first.

The receiver gives the private keys the proofs may be locked to, and the preimages of their hashlocks:

```dart
final isValid = CashuBdhke.verifyProof(
  proof: proof,
  keyset: keyset,
  privateKeys: [receiverPrivateKey],
);
final signatures = await mint.swap(
  mintUrl: mintUrl,
  proofs: [proof],
  outputs: outputs,
  privateKeys: [receiverPrivateKey],
);
```

`verifyProof` tells whether you can spend the proof now, not whether you are the only one.
Swap it at once, or read `CashuSpendPaths.of(proof, privateKeys: [...])` before keeping it: its `leaves` are the conditions others can use, and unless `isScriptOnly` someone may hold the key that needs none.

When a leaf needs several signers, each one signs the same `CashuTransaction.inputDigest` with `CashuSpendPaths.signLeaf`, and `scriptWitness` makes the `witness` of the proof from their signatures.

### P2PK on older keysets

A keyset older than v3 locks an output with a P2PK secret (NUT-11), the one NIP-61 nutzaps use:

```dart
final output = CashuBdhke.createP2pkMsg(
  keysetId: keyset.id,
  amount: 8,
  lock: CashuP2pk.toKeys(
    [receiverPublicKey],
    locktime: refundTime,
    refundKeys: [senderPublicKey],
  ),
);
```

Without `refundKeys`, anyone can spend the proof after the `locktime`.
On a mint that does not support P2PK, anyone can spend it at any time, so check `mintInfo.nuts[11]?.supported` first.
As on v3 keysets, make a lock for each output, and store the output before the swap.

The receiver gives `privateKeys` to `verifyProof`, `swap` and `meltTokens`, as above: they check the lock and sign the witness.
`CashuP2pk.parse(proof.secret)` tells who else can spend the proof, and when.
When a lock needs several signers, each one signs with `CashuP2pk.sign`, and the `witness` of the proof is the JSON `{"signatures": [...]}` of them all.

HTLC proofs (NUT-14) and those locked with `SIG_ALL` need a `witness` you make yourself.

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
- NUT-01, NUT-02: keys and keysets (`CashuKeyset`), v3 ones included, and input fees (`CashuTools.calculateInputFees`). `CashuTools.deriveKeysetId` gives the id of some keys.
- NUT-03, NUT-04, NUT-05: swap, mint and melt, through `CashuRepository`, whose `HttpCashuRepository` talks to the mint over an `http.Client`.
- NUT-06: mint info (`CashuMintInfo`).
- NUT-07: proof states.
- NUT-09: restore.
- NUT-10, NUT-28: spending conditions and blinded keys on v3 keysets (`CashuLock`, `CashuSpendPaths`).
- NUT-11: P2PK secrets on older keysets (`CashuP2pk`), with several signers, a locktime and refund keys, signed with `SIG_INPUTS`.
- NUT-12: DLEQ proofs (`CashuDleq`).
- NUT-13: deterministic secrets from a BIP-39 seed phrase (`CashuSeed`, `DartCashuKeyDerivation`), for the three keyset id versions.
- NUT-16: animated QR codes (`CashuTokenUrEncoder`), on the Uniform Resources of a copy of [dart-bc-ur](https://github.com/bukata-sa/dart-bc-ur) by Aleksandr Bukata, MIT licensed (see `lib/src/ur/LICENSE`).
- NUT-20: mint quotes locked to a key that `CashuKeyDerivation.deriveQuoteKey` derives from the seed, and signed when minting.
- NUT-30: onchain mints and melts.

A decoded v4 token holds its keyset ids and signatures in lowercase hex, as mints do.
A blinding factor that `CashuBdhke.blindMessage` generates is a uniformly random secp256k1 scalar.

## Coming from `ndk_cashu`

These types used to live in `ndk_cashu`.
Besides the import:

- `CashuRepo` is `CashuRepository`, and `CashuRepoImpl` is `HttpCashuRepository`.
- `CashuBdhke.createBlindedMsgForAmounts` takes a `nextCounter` callback instead of `cacheManager` and `mintUrl`, and throws when it cannot derive an output instead of leaving it out.
- `CashuBdhke.unblindSignatures` pairs signatures and outputs by position, as the mint returns them, and throws when an output is missing or has another amount. NUT-08 change goes through `CashuBdhke.unblindBlankOutputs`, which takes the amounts from the signatures, and restored outputs through `CashuBdhke.unblindRestored`.
- `CashuProof.toJson` is the JSON to store, with the private key of a v3 proof. What the mint gets is `CashuProof.toServerMap`.
- `HttpCashuRepository.swap` no longer sorts the outputs: sort them before.
- `CashuTools.splitAmount` takes the `keyset`, and only gives amounts it has a key for.
- `CashuProof.state` is final: use `copyWith`.
- `kQuoteKeyDerivationCounterSlot` is not here, as it names a storage slot.
- `CashuConfig` is not here. Its network timeout is the `networkTimeout` of `HttpCashuRepository`, and its protocol constants are internal.
- `CashuBdhke.blindMessage` takes the `keysetId`, which tells the curve.
- `CashuProofState.unspend` and `spend` are `unspent` and `spent`, and `CashuMeltResponse.qoteId` is `quoteId`.
- `CashuTools` only keeps the calculations of the NUTs. Its hex, random, point and URL helpers are internal, and its keyset and proof filters are gone, as is `CashuSeed.keysetIdToInt`.
- `CashuQuote.quoteKey` and `quoteKeyCounter` are null when unknown, instead of an empty private key and `-1`, and `pubkey` is the key the mint locked the quote to.
- The `quoteID` parameters are `quoteId`.
- A wrong argument throws an `ArgumentError`, and an unset seed phrase a `StateError`, which `on Exception` does not catch.
- `CashuSeed.setSeedPhrase` is synchronous: drop the `await`.
- A refusal of the mint is a `CashuMintException` instead of an `Exception`.
- `CashuQuoteState` has an `issued` state, and an unknown quote or proof state throws a `FormatException` instead of reading as unpaid or unspent.
