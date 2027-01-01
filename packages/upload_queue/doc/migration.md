# Coming from `blossom_upload_queue_shim_for_ndk`

What changes when an app moves from the shim to `dostr_upload_queue`. The [README](../README.md) covers install and setup.

`OfflineBlossomUpload` is `UploadQueue`, with a single constructor in place of `withNdk`:

 - `withNdk` signed with the accounts of NDK. Pass `accounts`, an `AuthAccounts` such as `Accounts` of [`dostr_accounts`](https://pub.dev/packages/dostr_accounts), in place of `signEvent` and `canSignFor`.
 - The throwaway keys come from `signerFactory`, such as `Bip340SignerFactory` of [`dostr_bip340`](https://pub.dev/packages/dostr_bip340). Without it, a record queued under no account throws a `StateError`.
 - `withNdk` looked the server lists up itself. Pass `serverListFn`, built with `fetcherUrlListFn` of `dostr_fetchers`: `serverListDiscoveryRelays` and `serverListQueryTimeout` are the `relays` and `timeout` of its fetchers.
 - `withNdk` read the network from the relay connections of NDK. Pass the platform's connectivity as `onlineSignal`.

The other renames and API changes:

 - `QueuedBlobUpload` is `QueuedUpload`, and `BlobUploadStatus` is `QueuedUploadStatus`.
 - `upload` and `enqueue` take the sha256 as their first argument, as `get`, `watch`, `reupload` and `remove` do.
 - `pubkey` is `account`, on `upload`, `enqueue`, `get`, `watch`, `reupload`, `remove`, `sync`, `clearLocalAccountData`, `QueuedUpload` and `QueuedUpload.keyFor`. Stored records keep their `pubkey` field.
 - `UploadQueueStore` keeps maps of JSON-compatible values, and the queue does the rest: it has no `name`, `update`, `watch` or `watchPending`. `SembastUploadQueueStore(db, storeName: storeName)` of [`dostr_upload_queue_sembast`](https://pub.dev/packages/dostr_upload_queue_sembast) reads the queue the shim stored, and `InMemoryUploadQueueStore` is `MemoryUploadQueueStore`.
 - The shim pinned under `blossom_upload_queue_shim:<name>`, the name of its store. Pass `pinHolder: 'blossom_upload_queue_shim:blob_uploads'`, or your `storeName` in place of `blob_uploads`, so the queue releases the pins of the records the shim queued.
 - `sync(concurrency:)` is `maxConcurrentUploads` on the constructor, 4 by default, which caps the blobs sent to each server at once, whatever sends them, not only the attempts of `sync`.
 - The shim kept settled records until removed. The queue removes them 30 days after they settled: pass `removeSettledAfter: null` to keep them.
 - The shim retried every failure forever, a signature the signer turned down included. The queue settles a record once its signer turns the signature down, and gives up on a server that failed for `giveUpAfter` and at least 12 times while online, 7 days by default: pass `giveUpAfter: null` to keep retrying.
 - `watchPending` takes no `pubkey`: filter on `QueuedUpload.account`.
 - `UrlSet` comes from `dostr_url_set`, which this package does not re-export.
 - `QueuedUpload.servers`, `ackedServers`, `forcedServers` and the keys of `lastErrors` and `rejectedServers` are `BlossomServerUrl`s.
 - `QueuedUpload` has no public constructor, `copyWith`, `toMap` or `fromMap`: the queue alone makes records, and a store keeps the maps it gives.
 - `upload` and `enqueue` throw an `ArgumentError` on a `sha256` that is not lowercase hex.

The [changelog](../CHANGELOG.md) lists the changes in behavior. Records stored by the shim 0.8.0 or older still carry `pinnedByShim`, and their pin under `BlossomCache.defaultHolder`, which the shim moved to its own holder on first use: open them once with the shim 0.9.0 or later before switching, or release those pins yourself.
