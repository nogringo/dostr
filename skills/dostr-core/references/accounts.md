# Signers and accounts

## Signers

Every signer implements `NostrSigner` from `dostr_signer`.

| Signer | Package |
|--------|---------|
| `Bip340Signer(privateKey:, publicKey:)` | `dostr_bip340` |
| `Nip46Signer` (bunker) | `dostr_nip46` |
| `Nip07Signer` (browser extension) | `dostr_nip07` |
| `Nip55Signer` (Android signer app, Flutter) | `dostr_nip55` |

```dart
final signer = Bip340SignerFactory().createWithNewKeyPair();
final signed = await signer.sign(
  Nip01Event(pubkey: signer.publicKey, kind: 1, tags: [], content: 'hi'),
);
```

External signers expose `pendingRequests`, `pendingRequestsStream` and `cancelRequest(id)`, and throw `SignerRequestRejectedException` or `SignerRequestCancelledException`, both a `SignerRequestException`.

## Accounts

`dostr_signer`, which `dostr_core` exports, gives the `AuthAccounts` interface: implement it on the accounts of the app.

```dart
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_core/dostr_core.dart';

class AppAccounts implements AuthAccounts {
  final Map<String, NostrSigner> signers = {};
  String? loggedPubkey;

  @override
  NostrSigner? getLoggedAccount() => signers[loggedPubkey];

  @override
  NostrSigner? getAccount(String pubkey) => signers[pubkey];
}

final signer = const Bip340SignerFactory().create(privkey); // or an external signer
final accounts = AppAccounts();
accounts.signers[signer.publicKey] = signer;
accounts.loggedPubkey = signer.publicKey;

final signed = await accounts.getLoggedAccount()!.sign(event);

// logout
accounts.loggedPubkey = null;
await accounts.signers.remove(signer.publicKey)?.dispose();
```

A request without `auth` stays anonymous. To answer a relay that asks for NIP-42 authentication as the logged account, name it: `auth: AuthPolicy.allow(accounts.getLoggedAccount()!)`.
