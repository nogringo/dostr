# dostr_upload_queue

An offline-first queue for Blossom uploads, reading the blobs from a [`blossom_cache`](https://pub.dev/packages/blossom_cache).

A Blossom upload sends a blob to the servers you pick once. If the network is down, the app is backgrounded or the process is killed, the upload is lost. This queue stores the upload first, in the [store](#storage) you give it, with the blob pinned in your cache, then keeps sending it until every server has accepted it or refused it for good, or the queue gives up:

 - **Stored before sent.** `upload()` returns once the record is stored and the blob pinned, before any network attempt. Delivery goes on asynchronously, and resumes when a queue next opens the [store](#storage).
 - **Delivered to every server.** A record is `delivered` only once *every* server it targets has accepted the blob, and a server that accepted it stays counted. A partial success retries the servers still owed, with backoff.
 - **Servers found later.** Target an account's Blossom servers (kind 10063, BUD-03) with a [`dostr_url_set`](https://pub.dev/packages/dostr_url_set) `UrlSet`, offline included. The set is resolved once online, then frozen.
 - **Signed by the right account.** A record queued under an account is signed by it on every attempt, and waits while it cannot sign. A signature its signer turns down stops the upload rather than asking again. One queued under none is signed by a throwaway key.
 - **Gives up in the end.** A server that keeps failing while online is given up on after `giveUpAfter`, 7 days by default, so that the queue releases the blob's pin.
 - **Sent once, if you like.** With `mirrorMinSize`, a large blob leaves the device once: its other servers mirror it from the first (BUD-13, else BUD-04).
 - **Bounded.** At most `maxConcurrentUploads` attempts send at once, and one whose signer has not answered holds back none of them. Each one streams its blob from the cache to every server, so a cache that overrides `getStream` keeps a large blob out of memory. In a browser, `package:http` still reads each request body whole.

[Semantics](doc/semantics.md) gives the exact rules: refusals, giving up, the BUD-06 check, mirroring, pins, removal and the device clock.

## Install

```yaml
dependencies:
  blossom_cache: ^0.6.0
  dostr_upload_queue: ^0.1.0
  dostr_upload_queue_sembast: ^0.1.0 # or your own UploadQueueStore
```

## Quick start

```dart
import 'package:blossom_cache/blossom_cache.dart';
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_upload_queue/dostr_upload_queue.dart';
import 'package:dostr_upload_queue_sembast/dostr_upload_queue_sembast.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:sembast/sembast_io.dart';

final db = await databaseFactoryIo.openDatabase('upload_queue.db');
final BlossomCache cache = ...; // your backend on the app's storage, see Storage

final queue = UploadQueue(
  cache: cache,
  store: SembastUploadQueueStore(db),
  accounts: accounts, // an AuthAccounts, such as Accounts of dostr_accounts
  signerFactory: const Bip340SignerFactory(),
  serverListFn: fetcherUrlListFn(...), // of dostr_fetchers
)..start();

// The blob goes in the cache first, which gives its sha256.
final blob = await cache.put(bytes, type: 'image/png');

// Returns as soon as the record is stored. Delivery is now the queue's job.
await queue.upload(
  blob.sha256,
  serverSet: const UrlSet.explicit(['https://blossom.primal.net']),
  account: myPubkey,
);

// Or let the queue find the account's servers later, offline included.
await queue.upload(
  blob.sha256,
  serverSet: UrlSet.blossom(myPubkey),
  account: myPubkey,
);
```

The full example is in [example/dostr_upload_queue_example.dart](example/dostr_upload_queue_example.dart).

## Storage

`UploadQueue` takes an `UploadQueueStore`, where it keeps its records between runs, and a `BlossomCache`, where the blobs stay.

`blossom_cache` ships only `MemoryBlossomCache`, which loses the blobs with the process. For uploads that survive a restart, extend `BlossomCache` on the app's storage, as its [custom backends](https://pub.dev/packages/blossom_cache#custom-backends) explain. The queue pins each blob in the cache while it sends it, under a holder of its own, and never touches the other pins: see [Pin ownership](doc/semantics.md#pin-ownership).

For the records:

 - [`dostr_upload_queue_sembast`](https://pub.dev/packages/dostr_upload_queue_sembast) keeps the records in a sembast database, which keeps its whole content in memory.
 - `MemoryUploadQueueStore` keeps them as long as the process lives, for tests and for queues that need not survive a restart.
 - For another database, implement `UploadQueueStore`: `readAll`, `read`, `put` and `delete` keep maps of JSON-compatible values under string keys, as the queue gives them. `readAll` gives them one at a time, as a stream.

A store serves one queue at a time. Two queues on the same database, such as the app's and one in a background isolate (workmanager, BGTaskScheduler), undo each other's writes and never see the records the other adds. `dispose` waits for the writes in progress, so the database can be closed after it. [Storage](doc/semantics.md#storage) explains how the queue reads and writes its store.

## Usage

### Upload or enqueue

`upload(sha256, serverSet:, contentType:, account:)` stores a record for a blob already in the cache, then attempts it at once in the background. `enqueue` stores the record without the attempt: the next periodic tick, `retryNow()` or `sync()` sends it. Neither waits on the network.

Records are keyed by `(sha256, account)`. Queuing a blob again under the same account merges the servers into its record, and under another account makes another record. `get`, `watch` and `watchPending` show where the records stand, and `reupload` pushes a blob again, to its servers or to a new one.

### Server sets

A `UrlSet` of [`dostr_url_set`](https://pub.dev/packages/dostr_url_set) describes where a blob goes instead of listing urls:

```dart
UrlSet.explicit(['https://a', 'https://b']) // fixed servers
UrlSet.blossom(pubkey)                      // the account's kind 10063 (BUD-03)
UrlSet.union([a, b])                        // every server of every set
UrlSet.fallback([a, b])                     // first set with at least one server
UrlSet.first(count, set)                    // the first count servers of set
```

A set that needs a lookup, such as `UrlSet.blossom`, goes through the `serverListFn` you pass, usually `fetcherUrlListFn` of [`dostr_fetchers`](https://pub.dev/packages/dostr_fetchers). The queue resolves it once online, then freezes the servers it found into the record.

### Accounts

A record queued under an `account` is signed by `accounts.getAccount(account)` on every attempt, whoever is logged in, and waits while that account cannot sign. If its signer turns the signature down, or the app cancels the request, the record settles as `rejected` rather than asking again: `upload` it again to ask again. `QueuedUpload.rejectionCauses` tells a server the signer or `giveUpAfter` cut off from one that refused the blob. One queued under none is signed by a throwaway key `signerFactory` makes. Call `clearLocalAccountData(account: ...)` on logout to remove the records of that account.

### Connectivity

Pass the platform's connectivity as `onlineSignal`, such as a stream of `connectivity_plus`:

```dart
UploadQueue(
  cache: cache,
  store: store,
  onlineSignal: yourConnectivityStream, // true while online, false otherwise
);
```

While it says offline, the periodic retries pause, and coming back online sends everything due at once. Without it, the queue assumes it is online.

### Progress

`watchProgress(sha256, account:)` follows the attempt sending a blob: the bytes each server took so far, out of `size`. It gives null while no attempt sends the blob.

```dart
queue.watchProgress(blob.sha256, account: pubkey).listen((progress) {
  if (progress == null) return;
  final sent = progress.sent.values.fold(0, max);
  showProgress(sent / progress.size);
});
```

The progress is kept in memory only, and starts over with each attempt. A server asked to mirror the blob takes no bytes from the device.

### Sending on demand

An app that only sends when asked, such as a CLI with `add` and `sync` commands, never calls `start()`. Each command is a short-lived process:

```dart
// mycli add photo.png
final blob = await cache.put(bytes, type: 'image/png');
await queue.enqueue(
  blob.sha256,
  serverSet: UrlSet.blossom(pubkey),
  account: pubkey,
);
await queue.dispose();

// mycli sync
final report = await queue.sync();
for (final record in report.failed) {
  print('${record.sha256}: ${record.lastErrors}');
}
await queue.dispose();
```

`sync` attempts every pending record once, whatever its backoff, and sorts them in its `SyncReport` into `delivered`, `failed`, `rejected` and `skipped`. A signature has no timeout, so a remote signer that never answers holds `sync` back: pass `timeout` to return once it passes, the records still attempted in `unfinished`.

### Removing records

The periodic ticks of `start()` remove a settled record 30 days after it settled. Pass `removeSettledAfter: null` to keep the records, for a `reupload` months later for instance. `remove`, `removeSettled`, `clearLocalAccountData` and `clearAllLocalData` delete records on demand, and the blobs stay in the cache.

### Errors

The calls throw what the store throws. The work the queue does in the background, such as writing what an attempt did, reports its errors to `onError`:

```dart
UploadQueue(
  cache: cache,
  store: store,
  onError: (error, stackTrace) => log('upload queue: $error'),
);
```

Without `onError`, these errors are uncaught errors of the zone, which end a Dart program that does not catch them.

## What the queue does not do

 - **It never hashes.** The caller gives the sha256, which `BlossomCache.put` computes by default.
 - **It never uses BUD-05 `/media`.** The server would re-encode the blob and change its sha256.
 - **It does not mirror unless asked.** Each server gets the blob from the device, unless `mirrorMinSize` lets a server that has it already serve it to the others: see [Mirroring](doc/semantics.md#mirroring).
 - **It never shares its store.** Two queues on one database, in two isolates for instance, undo each other's writes: see [Storage](#storage).
 - **It does not give up early.** Only a refusal for good stops it for a server at once. Anything else, such as a server that is down or asks for payment, is retried with exponential backoff until it has failed for `giveUpAfter` while online, 7 days by default: see [Giving up](doc/semantics.md#giving-up). Inspect `QueuedUpload.lastErrors` meanwhile, and call `remove` if needed.

## Tuning

```dart
UploadQueue(
  cache: cache,
  store: store,
  pinHolder: defaultPinHolder,                      // the holder of the queue's pins in the cache
  tickInterval: const Duration(seconds: 30),        // periodic retry scan
  initialBackoff: const Duration(seconds: 5),       // backoff floor
  maxBackoff: const Duration(minutes: 30),          // backoff ceiling
  maxConcurrentUploads: 4,                          // attempts sending at once, the others wait their turn
  checkUploadMinSize: 1024 * 1024,                  // BUD-06 check before sending blobs this big
  checkUploadTimeout: const Duration(seconds: 30),  // abort a BUD-06 check after this
  stallTimeout: defaultStallTimeout,                // abort an upload without progress for this, 5 minutes, none in a browser
  mirrorMinSize: null,                              // mirror blobs this big from a server that has them, null to upload them to each
  giveUpAfter: const Duration(days: 7),             // stop after failing this long while online, null to retry forever
  removeSettledAfter: const Duration(days: 30),     // remove a settled record this long after, null to keep it
);
```

## Testing your integration

`UploadQueue` is unit-testable without a network or a database. Pass a `MockClient` of `package:http/testing.dart`:

```dart
final queue = UploadQueue(
  cache: MemoryBlossomCache(),
  store: MemoryUploadQueueStore(),
  signerFactory: const Bip340SignerFactory(),
  httpClient: MockClient((request) async => http.Response('{}', 201)),
);
```

The package's own test suite uses this approach, see [test/support/fake_blossom.dart](test/support/fake_blossom.dart).

## Coming from `blossom_upload_queue_shim_for_ndk`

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
 - `sync(concurrency:)` is `maxConcurrentUploads` on the constructor, 4 by default, which caps every attempt, not only those of `sync`.
 - The shim kept settled records until removed. The queue removes them 30 days after they settled: pass `removeSettledAfter: null` to keep them.
 - The shim retried every failure forever, a signature the signer turned down included. The queue settles a record once its signer turns the signature down, and gives up on a server that failed for `giveUpAfter` while online, 7 days by default: pass `giveUpAfter: null` to keep retrying.
 - `watchPending` takes no `pubkey`: filter on `QueuedUpload.account`.
 - `UrlSet` comes from `dostr_url_set`, which this package does not re-export.
 - `QueuedUpload.servers`, `ackedServers`, `forcedServers` and the keys of `lastErrors` and `rejectedServers` are `BlossomServerUrl`s.
 - `QueuedUpload` has no public constructor, `copyWith`, `toMap` or `fromMap`: the queue alone makes records, and a store keeps the maps it gives.
 - `upload` and `enqueue` throw an `ArgumentError` on a `sha256` that is not lowercase hex.

The [changelog](CHANGELOG.md) lists the changes in behavior. Records stored by the shim 0.8.0 or older still carry `pinnedByShim`, and their pin under `BlossomCache.defaultHolder`, which the shim moved to its own holder on first use: open them once with the shim 0.9.0 or later before switching, or release those pins yourself.
