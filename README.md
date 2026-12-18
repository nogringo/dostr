# Dostr

[![Build Status](https://github.com/nogringo/dostr/actions/workflows/tests.yml/badge.svg?branch=master)](https://github.com/nogringo/dostr/actions?query=workflow%3A"tests"+branch%3Amaster)
[![Pub](https://img.shields.io/pub/v/dostr_core.svg)](https://pub.dev/packages/dostr_core)
[![License](https://img.shields.io/github/license/nogringo/dostr.svg)](LICENSE)

Dostr is a set of Dart packages for building Nostr applications.
Each package covers one part of Nostr and depends only on what it needs, so an application can pick the parts it uses.

# Get started here ➡️ [Getting started](doc/getting-started.md)

Each package documents itself in its README, listed below.
[doc/](doc/) covers what spans several packages: the [outbox model](doc/outbox-model.md), [tips](doc/tips.md) and [performance](doc/performance.md).

Try the [demo app](https://nogringo.github.io/dostr/) in your browser.

## Monorepo Packages

### Relays and outbox

#### [🔗 Core](./packages/core/)

`dostr_core`: relay connections, NIP-42 authentication, and REQ and EVENT on the relays you pick.
Start here.

#### [🔗 Fetchers](./packages/fetchers/)

`dostr_fetchers`: an account's metadata, relay list, DM relays, private relays and Blossom servers, fetched from its write relays on top of `dostr_core`, and any filter fetched from the relays a `UrlSet` resolves to.

#### [🔗 URL sets](./packages/url_set/)

`dostr_url_set`: relay and Blossom server sets described rather than listed, stored offline and resolved later, in pure Dart.

#### [🔗 Publish queue](./packages/publish_queue/)

`dostr_publish_queue`: an offline-first queue in front of the publishes of `dostr_core`, kept in a store of your choice and sent until every relay of a `UrlSet` accepts the event, refuses it for good, or stays unreachable while online.

#### [🔗 Publish queue for sembast](./packages/publish_queue_sembast/)

`dostr_publish_queue_sembast`: keeps the queue of `dostr_publish_queue` in a sembast database, so the events it holds survive a restart.

#### [🔗 Relay URLs](./packages/relay_url/)

`dostr_relay_url`: relay url normalization, so two spellings of one relay compare equal, in pure Dart.
`dostr_core` exports it.

#### [🔗 Home relays](./packages/home_relays/)

`dostr_home_relays`: the home relays every client computes from a pubkey to find its NIP-65 relay list (Computed Home Relays NIP), in pure Dart.

#### [🔗 NIP-11](./packages/nip11/)

`dostr_nip11`: NIP-11 relay information, to fetch what a relay declares about itself, such as the limits `dostr_core` can apply, with an optional cache.

#### [🔗 Mock relay](./packages/mock_relay/)

`dostr_mock_relay`: a NIP-01, NIP-42 and NIP-77 relay on a local port, with a NIP-46 remote signer behind it, for the tests of Nostr clients.

### Events, signers and accounts

#### [🔗 NIP-01](./packages/nip01/)

`dostr_nip01`: the NIP-01 event (`Nip01Event`), its id computation, and the `EventVerifier` interface, in pure Dart.

#### [🔗 Event store](./packages/event_store/)

`dostr_event_store`: keeps the events a client received by the rules of a relay (NIP-01 replacement, NIP-09 deletion, NIP-40 expiration) and reads them back by filter, with an in-memory store, in pure Dart.

#### [🔗 Signer](./packages/signer/)

`dostr_signer`: the `NostrSigner` interface that signers implement, with their pending requests and errors, and the accounts a request may authenticate as, with the `AuthPolicy` and `AuthHandler` that decide when one is revealed to a relay (NIP-42) or a Blossom server, in pure Dart.

#### [🔗 secp256k1](./packages/secp256k1/)

`dostr_secp256k1`: the secp256k1 curve arithmetic and BIP-340 Schnorr signatures under the BIP-340, NIP-44 and Cashu packages, without Nostr, in pure Dart.

#### [🔗 BIP-340](./packages/bip340/)

`dostr_bip340`: BIP-340 Schnorr signing and verification for Nostr events (signer and event verifier), in pure Dart.

#### [🔗 Rust verifier](./packages/rust_verifier/)

`dostr_rust_verifier`: fast BIP-340 event verifier in native Rust, through FFI.
Needs the Rust toolchain.

#### [🔗 Noble](./packages/noble/)

`dostr_noble`: fast BIP-340 signer and event verifier for the web, with @noble/curves through JS interop.
Pure Dart, no Flutter needed.

#### [🔗 Accounts](./packages/accounts/)

`dostr_accounts`: log in with a private key, a public key, an external signer or a NIP-46 bunker, switch between the logged accounts and sign as the current one.

#### [🔗 NIP-46](./packages/nip46/)

`dostr_nip46`: NIP-46 remote signing, to connect to a bunker with a `bunker://` or `nostrconnect://` URL and sign and encrypt through it.

#### [🔗 NIP-07](./packages/nip07/)

`dostr_nip07`: NIP-07 signer, to sign and encrypt with the user's browser extension from any Dart web app, without Flutter.

#### [🔗 NIP-55](./packages/nip55/)

`dostr_nip55`: NIP-55 signer, to log in, sign and encrypt with a signer app on Android, as a Flutter plugin.

### NIPs

#### [🔗 NIP-19](./packages/nip19/)

`dostr_nip19`: NIP-19 bech32 encoding and decoding (npub, nsec, note, nprofile, nevent, naddr), in pure Dart.

#### [🔗 NIP-44](./packages/nip44/)

`dostr_nip44`: NIP-44 encryption, and the deprecated NIP-04 encryption, in pure Dart.

#### [🔗 NIP-49](./packages/nip49/)

`dostr_nip49`: NIP-49 private key encryption (`ncryptsec`) with a password.

#### [🔗 NIP-59](./packages/nip59/)

`dostr_nip59`: NIP-59 gift wrap, to create, seal, wrap and unwrap rumors.

#### [🔗 NIP-05](./packages/nip05/)

`dostr_nip05`: NIP-05 identifiers, to resolve a `name@domain` address to a pubkey and its relays and verify it, with caching.

#### [🔗 NIP-13](./packages/nip13/)

`dostr_nip13`: NIP-13 proof of work, to mine, measure and validate the difficulty of event ids without blocking the app.

#### [🔗 Zaps](./packages/zaps/)

`dostr_zaps`: NIP-57 zaps, to create zap requests, fetch the invoice to pay from a lightning address and read zap receipts.

#### [🔗 NIP-77](./packages/nip77/)

`dostr_nip77`: NIP-77 negentropy sync on top of `dostr_core`, with the Negentropy V1 codec of `dostr_negentropy`.

#### [🔗 Negentropy](./packages/negentropy/)

`dostr_negentropy`: the Negentropy V1 set reconciliation codec that NIP-77 runs on, for either side of a sync, in pure Dart.

#### [🔗 Blossom](./packages/blossom/)

`dostr_blossom`: Blossom file storage, to upload, download, mirror and delete blobs on a user's servers.

#### [🔗 Blossom URLs](./packages/blossom_url/)

`dostr_blossom_url`: Blossom server url normalization, so two spellings of one server compare equal, in pure Dart.
`dostr_blossom` exports it.

#### [🔗 Blossom cache](./packages/blossom_cache/)

`blossom_cache`: the cache interface for Blossom blobs, with pins per holder, streamed reads and an in-memory cache, so an app keeps the blobs in the storage it already uses, in pure Dart.

#### [🔗 Blossom cache for sembast](./packages/blossom_cache_sembast/)

`blossom_cache_sembast`: a persistent `blossom_cache` for native and server, with the bytes of each blob in a file, its descriptor in a sembast database, and an optional size limit.

#### [🔗 Upload queue](./packages/upload_queue/)

`dostr_upload_queue`: an offline-first queue of Blossom uploads, reading the blobs from a `blossom_cache`, kept in a store of your choice and sent until every server of a `UrlSet` accepts the blob or refuses it for good.

#### [🔗 Upload queue for sembast](./packages/upload_queue_sembast/)

`dostr_upload_queue_sembast`: keeps the queue of `dostr_upload_queue` in a sembast database, so the uploads it holds survive a restart.

### Other

#### [🔗 String Color](./packages/string_color/)

`dostr_string_color`: String Color, a color derived from any string or pubkey that reads well as text, background or border in dark and light themes, in pure Dart.

#### [🔗 Cashu protocol](./packages/cashu_protocol/)

`dostr_cashu_protocol`: the Cashu protocol (blind signatures, v4 tokens, NUT-13 secrets and the mint API), without Nostr, in pure Dart.

#### [🔗 Dostr Flutter](./packages/flutter/)

Flutter widgets and utilities that require Flutter as a dependency.
It exports the NIP-07 signer of `dostr_nip07` and the NIP-55 signer of `dostr_nip55`.

#### [🔗 Dostr demo app](./packages/demo/)

An example Flutter app built with Dostr packages.
