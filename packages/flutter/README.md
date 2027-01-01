# dostr_flutter

Ready-made Nostr widgets for Flutter apps (login, profiles, account switcher, pending signer requests), and logged in accounts kept across restarts.

It re-exports [`dostr_nip07`](https://pub.dev/packages/dostr_nip07), [`dostr_nip55`](https://pub.dev/packages/dostr_nip55) and [`dostr_noble`](https://pub.dev/packages/dostr_noble).

## Install

```bash
flutter pub add dostr_core dostr_accounts dostr_flutter material_ui
```

The widgets are built on [`material_ui`](https://pub.dev/packages/material_ui), so your app must use it too.
Its `Theme` and `Material` are separate from those of `package:flutter/material.dart`: inside a `MaterialApp` from the latter, the widgets ignore your theme and fail their `Material` checks.
See the [migration steps](https://pub.dev/packages/material_ui#migrating-existing-code-to-this-package).

## Usage

```dart
import 'package:dostr_accounts/dostr_accounts.dart';
import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_flutter/dostr_flutter.dart';
import 'package:dostr_flutter/l10n/app_localizations.dart' as dostr_flutter;
import 'package:material_ui/material_ui.dart';

final relayManager = RelayManager(
  nostrTransportFactory: webSocketTransportFactory(),
);

final dostrFlutter = DostrFlutter(
  accounts: Accounts(const DostrSignerFactory()),
  relayReqs: RelayReqs(
    relayManager: relayManager,
    eventVerifier: DostrEventVerifier(),
  ),
  relayPublishes: RelayPublishes(relayManager: relayManager),
);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await dostrFlutter.restoreAccountsState();

  runApp(
    MaterialApp(
      localizationsDelegates: const [
        dostr_flutter.AppLocalizations.delegate,
        ...GlobalMaterialLocalizations.delegates,
      ],
      supportedLocales: dostr_flutter.AppLocalizations.supportedLocales,
      home: Scaffold(
        body: StreamBuilder(
          stream: dostrFlutter.accounts.authStateChanges,
          builder: (context, _) => ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (dostrFlutter.accounts.isLoggedIn)
                NUserProfile(dostrFlutter: dostrFlutter)
              else
                NLogin(dostrFlutter: dostrFlutter),
            ],
          ),
        ),
      ),
    ),
  );
}
```

`DostrSignerFactory` and `DostrEventVerifier` pick an implementation per platform.
On the web they are `WebSignerFactory` and `WebEventVerifier` from `dostr_noble`.
Elsewhere they are `Bip340SignerFactory` and `Bip340EventVerifier` from [`dostr_bip340`](https://pub.dev/packages/dostr_bip340), in pure Dart, so the app builds without any native toolchain.
To verify faster on Android, iOS or desktop, give `RelayReqs` the `RustEventVerifier` of [`dostr_rust_verifier`](https://pub.dev/packages/dostr_rust_verifier) instead.
Its build hook compiles Rust, so it needs the [Rust toolchain](https://rustup.rs).

`DostrFlutter` also holds `bunkers`, the `Bunkers` of [`dostr_nip46`](https://pub.dev/packages/dostr_nip46), a `metadataFetcher` and a `nip05Resolver`.
`dostrFlutter.logout()` and `dostrFlutter.removeAccount(pubkey: ...)` remove an account as `accounts` does, and also end the session of a bunker account on its bunker: `NUserProfile` and `NSwitchAccount` log out through them.
`dostrFlutter.bunkerAuthUrls` streams the auth challenges of the bunker accounts it logged in or restored: the https urls where the user approves a request.
The `authCallback` of `loginWithBunkerUrl` and `loginWithNostrConnect` only gets those of the login.
To send the challenges of a `Nip46Signer` you log in yourself to the same stream, set its `authCallback` to `dostrFlutter.addBunkerAuthUrl`.
Both logins wait for the remote signer until their `cancel` future completes, without a time limit: `NLogin` stops waiting when its Nostr Connect QR code closes or when it is disposed.
The widgets read profiles through `dostrFlutter.loadMetadata`, which asks the write relays of each pubkey with a `MetadataFetcher` of [`dostr_fetchers`](https://pub.dev/packages/dostr_fetchers).
Pass the `Nip65Fetcher` of the rest of the app as `nip65Fetcher`, or your own `metadataFetcher`, so they share their lookups and cache.
Otherwise `dostrFlutter.nip65Fetcher` gives the one it made, to build the other fetchers on.
`NLogin` resolves NIP-05 addresses with `nip05Resolver`, a `Nip05Resolver` of [`dostr_nip05`](https://pub.dev/packages/dostr_nip05) that keeps them in memory unless you pass your own.
It asks the domain again on every login, so an address fixed after a failed attempt is found.

To answer NIP-42 authentication, give the same `Accounts` to the `RelayManager`, see the relay authentication of [`dostr_accounts`](https://pub.dev/packages/dostr_accounts#relay-authentication).

## Localization

The widgets read their texts from `AppLocalizations` in `package:dostr_flutter/l10n/app_localizations.dart`, and throw when its delegate is missing.
Add `dostr_flutter.AppLocalizations.delegate` next to `GlobalMaterialLocalizations.delegates` from `material_ui`, which covers the Material, Cupertino and widgets texts.
Don't use `AppLocalizations.localizationsDelegates`: gen-l10n fills it with the `flutter_localizations` delegates, which `material_ui` widgets don't read.
See Flutter's [internationalization guide](https://docs.flutter.dev/ui/accessibility-and-internationalization/internationalization).

It ships 13 locales: `de`, `en`, `es`, `fi`, `fr`, `it`, `ja`, `pl`, `pt`, `pt_BR`, `ru`, `sk` and `zh`.
`NLocaleSwitcher` (a button that opens a dialog) and `NLocaleSwitcherDropdown` let the user pick one of them and pass it to `onLocaleChanged`.
Applying it to `MaterialApp.locale` is up to you.

## Widgets

Each widget takes the `DostrFlutter` as `dostrFlutter`.

- `NLogin`: the login form. A NIP-05 address or an npub logs in read-only, an nsec with the private key. It also offers the browser extension (on the web only), a `bunker://` url and the signer app (on Android only). Each method has an `enable...Login` flag, and `enablePubkeyLogin: false` hides both the NIP-05 and npub fields. Pass a `NostrConnect` from `dostrFlutter.bunkers.createNostrConnect(...)` as `nostrConnect` to also show a `nostrconnect://` QR code, and a `Nip46ClientMetadata` as `clientMetadata` to name your app to the bunker. `onLoggedIn` runs once an account is logged in.
- `NUserProfile`: the banner, picture, name and NIP-05 of a profile, with a logout button on the logged account.
- `NPicture`, `NName` and `NBanner`: the picture, name or banner alone. Without a picture, `NPicture` shows an initial on the pubkey's String Color, `StringColor.fromHex(pubkey).toColor()`.
- `NSwitchAccount`: the accounts, with a tap to switch and a logout for the others. Give it `onAddAccount` to show an add account button.
- `NPendingRequests`: a floating panel of the requests waiting on the logged account's external signer, where the user can cancel them. It also shows the `authUrl` of each request that has one, the page where the user approves it on the bunker, which opens on tap. It is a `Positioned`, so put it in a `Stack` over your content.

The profile widgets show the logged account unless given a `pubkey`.
Pass a `metadata` (`Metadata.fromEvent(event)`) when you already have the profile, to skip the fetch.

## Saving accounts

`restoreAccountsState()` logs the saved accounts in again and switches to the one that was logged last.
`saveAccountsState()` saves them.
`NLogin`, `NSwitchAccount` and `NUserProfile` call it themselves, so call it only after changing `accounts` from your own code.

The accounts are written to [`flutter_secure_storage`](https://pub.dev/packages/flutter_secure_storage), private keys included, under `defaultAccountsKey` (`ndk_flutter_accounts`, or `dev_ndk_flutter_accounts` in debug builds).
Pass an `accountsKey` to save them under a key of your own, used as it is in debug builds too.
Pass a `FlutterSecureStorage` as `storage` to change its options.
NIP-07, NIP-46 and NIP-55 accounts come back without asking the signer again.
An account with any other external signer is not saved.

On macOS, an app that turns the data protection keychain off, as an ad-hoc signed build must, shares its keychain with the other apps.
Give the storage an `accountName` of your own there, or your app and another one using `dostr_flutter` can restore each other's accounts:

```dart
const storage = FlutterSecureStorage(
  mOptions: MacOsOptions(
    accountName: 'com.example.myapp',
    usesDataProtectionKeychain: false,
  ),
);
```

Changing the `accountName` or the `accountsKey` of an app already in use logs its users out: the accounts saved before are no longer read, and stay in the keychain.

## Coming from `ndk_flutter`

`package:ndk_flutter/ndk_flutter.dart` is now `package:dostr_flutter/dostr_flutter.dart`.
`NdkFlutter` is now `DostrFlutter`, and the widgets take it as `dostrFlutter` instead of `ndkFlutter`.
`NdkEventSigner`, `NdkEventSignerFactory` and `NdkEventVerifier` are now `DostrSigner`, `DostrSignerFactory` and `DostrEventVerifier`.
Saved accounts are still read from `ndk_flutter_accounts`, so users stay logged in.
The constant `accountsKey` is now `defaultAccountsKey`.
`restoreAccountsState` skips a saved account of a kind it does not know, instead of throwing a `StateError`.
`Metadata.pubKey` is now `pubkey`.

The other files are internal: import `package:dostr_flutter/dostr_flutter.dart` instead of `main/`, `models/`, `signers/`, `utils/`, `verifiers/` or `widgets/`.
Only `package:dostr_flutter/l10n/app_localizations.dart` stays, for the delegate.
`NipAvatar` is no longer public, and `Nip05Result` is gone.
`NdkFlutter.getColorFromPubkey(pubkey)` is gone: `StringColor.fromHex(pubkey).toColor()` gives the color `NPicture` and `NBanner` draw, which is not the old one.
`StringColor` now comes from `dostr_string_color`, exported here, whose README lists what changed.
`NdkFlutter.fetchNip05(nip05)` is gone too: `NLogin` resolves through `dostrFlutter.nip05Resolver`.
On Android, iOS and desktop, `DostrEventVerifier` verifies in Dart instead of Rust, and `dostr_flutter` no longer depends on `dostr_rust_verifier`.

## TODO

- [ ] NUserProfile optionnal show nsec and copy
- [ ] NUserProfile show the letter in the Picture and make it as big as possible

## Need more Widgets

Open an Issue
