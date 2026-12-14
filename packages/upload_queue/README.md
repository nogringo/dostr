# dostr_upload_queue

An offline-first queue for Blossom uploads, reading the blobs from a [`blossom_cache`](https://pub.dev/packages/blossom_cache).

A Blossom upload sends a blob to the servers you pick once.
If the network is down, the app is backgrounded or the process is killed, the upload is lost.
This queue stores the upload first, in the [store](#storage) you give it, with the blob pinned in your cache, then keeps sending it until every server has accepted it or refused it for good:

 - **Stored before sent.** `upload()` returns once the record is stored and the blob pinned, before any network attempt. Delivery goes on asynchronously, and resumes when a queue next opens the [store](#storage).
 - **Delivered to every server.** A record is `delivered` only once *every* server it targets has accepted the blob, and a server that accepted it stays counted. A partial success retries the servers still owed, with backoff.
 - **Servers found later.** Target an account's Blossom servers (kind 10063, BUD-03) with a [`dostr_url_set`](https://pub.dev/packages/dostr_url_set) `UrlSet`, offline included. The set is resolved once online, then frozen.
 - **Signed by the right account.** A record queued under an account is signed by it on every attempt, and waits while it cannot sign. One queued under none is signed by a throwaway key.
 - **Bounded.** At most `maxConcurrentUploads` attempts send at once, and one whose signer has not answered holds back none of them. Each one streams its blob from the cache to every server, so a cache that overrides `getStream` keeps a large blob out of memory. In a browser, `package:http` still reads each request body whole.

[Semantics](#semantics) gives the exact rules: refusals, the BUD-06 check, pins, removal and the device clock.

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
  sha256: blob.sha256,
  serverSet: const UrlSet.explicit(['https://blossom.primal.net']),
  account: myPubkey,
);

// Or let the queue find the account's servers later, offline included.
await queue.upload(
  sha256: blob.sha256,
  serverSet: UrlSet.blossom(myPubkey),
  account: myPubkey,
);
```

The full example is in [example/dostr_upload_queue_example.dart](example/dostr_upload_queue_example.dart).

## Storage

`UploadQueue` takes an `UploadQueueStore`, where it keeps its records between runs, and a `BlossomCache`, where the blobs stay.

`blossom_cache` ships only `MemoryBlossomCache`, which loses the blobs with the process.
For uploads that survive a restart, extend `BlossomCache` on the app's storage, as its [custom backends](https://pub.dev/packages/blossom_cache#custom-backends) explain.

For the records:

 - [`dostr_upload_queue_sembast`](https://pub.dev/packages/dostr_upload_queue_sembast) keeps the records in a sembast database, which keeps its whole content in memory.
 - `MemoryUploadQueueStore` keeps them as long as the process lives, for tests and for queues that need not survive a restart.
 - For another database, implement `UploadQueueStore`: `readAll`, `read`, `put` and `delete` keep maps of JSON-compatible values under string keys, as the queue gives them. `readAll` gives them one at a time, as a stream.

The queue reads the store once, on its first use, one record at a time, so a store on disk never holds them all in memory.
It keeps in memory the records it still sends, and a summary of the others, a few hundred bytes each.
It reads one of those again with `read` when it needs it: for `get`, `watch`, `reupload` or `remove`. `listAll` reads them all with `readAll`.
Each write is one `put` or `delete` that completes once the change is durable, and the queue applies it in memory only then, so a failed write changes nothing.
A store therefore serves one queue at a time.
Two queues on the same database, such as the app's and one in a background isolate (workmanager, BGTaskScheduler), undo each other's writes and never see the records the other adds.
`dispose` waits for the writes in progress, so the database can be closed after it, and ends the streams of `watch` and `watchPending`.

A stored record the queue cannot read, such as one a newer version of this package wrote, is reported to [`onError`](#background-errors) as a `FormatException` and skipped.
It stays in the store, and `remove`, `clearLocalAccountData` and `clearAllLocalData` still delete it.

## Semantics

### `upload(sha256:, serverSet:, contentType:, account:)`

Persists a record for the blob `sha256` and schedules an immediate attempt to every server `serverSet` resolves to (see [Server sets](#server-sets)).
The blob must already be in the `BlossomCache` under `sha256`, or `upload` throws a `StateError`.
`sha256` is lowercase hex, as the queue sends it: the queue never hashes, and throws an `ArgumentError` on anything else.
Without `contentType`, the record takes the type the cache holds for the blob.
Server urls are normalized as `BlossomServerUrl.tryParse` does, and those that are not http or https urls are dropped.
`upload` never waits on the network.

Records are keyed by the pair `(sha256, account)`.
If a record with the same pair already exists, the server lists are merged: `deliveredAt` is kept if every server in the merged list has already accepted or refused the blob, otherwise the record goes back to pending so the missing servers get it.
A server set still to look up always sends it back to pending, until the set resolves.
Either way the record is due at once.
A server that refused the blob for good stays refused: [`reupload`](#reuploadsha256-string-account-string-server) tries it again.
The same blob queued under a different `account` is a separate record.

### `enqueue(sha256:, serverSet:, contentType:, account:)`

Same as `upload`, without the immediate attempt.
The record is due at once, so the next periodic tick, `retryNow()` or `sync()` sends it.
Without `start()`, only `retryNow()` and `sync()` do: see [Sending on demand](#sending-on-demand).

### Server sets

A `UrlSet` of [`dostr_url_set`](https://pub.dev/packages/dostr_url_set) describes where a blob goes instead of listing urls:

```dart
UrlSet.explicit(['https://a', 'https://b']) // fixed servers
UrlSet.blossom(pubkey)                      // the account's kind 10063 (BUD-03)
UrlSet.union([a, b])                        // every server of every set
UrlSet.fallback([a, b])                     // first set with at least one server
UrlSet.first(count, set)                    // the first count servers of set
```

Only Blossom leaves are accepted: a relay leaf such as `UrlSet.dm` throws an `ArgumentError`, and so does a set that needs no lookup and holds no server.

The lookups go through the `serverListFn` you pass, usually `fetcherUrlListFn` of [`dostr_fetchers`](https://pub.dev/packages/dostr_fetchers), which reads the lists from the account's write relays and a few indexers, with its cache.
Without a `serverListFn`, a set that needs a lookup throws a `StateError`.

The set is persisted with the record, which stays `pending` with an empty `servers` list and a non-null `pendingServerSet`, its blob pinned, and nothing is uploaded.
The worker resolves it on its next attempt and, **the first time every lookup concludes**, freezes the result into `servers` and clears `pendingServerSet`.
Later retries push to those frozen servers and never look the lists up again: use `reupload(sha256, server: ...)` to add a server afterwards.
A set that needs no lookup is resolved at enqueue time.

If any lookup the result depends on is unavailable, nothing is frozen: the record records `resolutionError`, increments `resolutionAttempts` and retries with backoff.
This matters for `fallback`: an offline lookup never falls through to the next set, so going offline cannot lock a record onto its default servers.
A set that resolves to no server is retried the same way, with `resolutionError: 'server set resolved to no server'`, since the account may publish its list later.

The queue never times a lookup out as a whole: bound the network part in the fetchers.
`dispose` does not wait for such a lookup: the resolution is abandoned without writing and starts over on the next run.

### Account binding

`account` binds a record to the local account of that pubkey:

 - Every attempt is signed by `accounts.getAccount(account)`, whoever is logged in. A retry firing hours later still uploads under the account that queued it.
 - While that account is missing or cannot sign (logged out, or read-only), the record waits untouched rather than counting a failed attempt.
 - A signature that comes back under another pubkey fails the attempt: the blob is never sent under the wrong identity.
 - `clearLocalAccountData(account: ...)` removes its records on logout.
 - `get`, `watch`, `reupload`, `remove` and `sync` take the same optional `account`. `watchPending` and `listAll` span all accounts: filter on `QueuedUpload.account` for one.

A record queued under no account is signed by a key `signerFactory` makes for each attempt.
Queuing under an account without `accounts`, or under none without `signerFactory`, throws a `StateError`.

### `retryNow()`

Forces an immediate scan of due records, bypassing the online signal.
Use it as an explicit override (e.g. when the user pulls to refresh).
Records waiting out their backoff are left for later: use `sync()` to attempt them too.

### `sync({String? account})`

Attempts every pending record once, plus those awaiting a `reupload`, ignoring both the backoff, that of the [unreachable servers](#unreachable-servers) included, and the online signal.
Unlike `retryNow()`, it completes only when every attempt has finished, and returns a `SyncReport`:

 - `delivered`: every server accepted the blob.
 - `failed`: attempted, but at least one server still owes an answer. See `lastErrors`, or `resolutionError` while a server set is unresolved.
 - `rejected`: settled, but at least one server refused the blob for good. See `rejectedServers`.
 - `skipped`: not attempted, because the record's account cannot sign right now.

The attempts take their turn within `maxConcurrentUploads`, in the order the records were queued.
A record whose signer has not answered lets the others go first.
An attempt already in flight is awaited, not duplicated.
Pass `account` to sync the records of one account only.

### Sending on demand

An app that only sends when asked, such as a CLI with `add` and `sync` commands, never calls `start()`.
Each command is a short-lived process:

```dart
// mycli add photo.png
final blob = await cache.put(bytes, type: 'image/png');
await queue.enqueue(
  sha256: blob.sha256,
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

### `reupload(sha256, {String? account, String? server})`

`ackedServers` is monotonic.
`reupload` never rewrites the past; it lists the servers to push to in `forcedServers`.
Each stays there until it accepts or refuses the blob, and is retried with backoff meanwhile like any server owed an answer, its failure in `lastErrors`.
A refusal moves it to `rejectedServers`, its ack kept, so the record settles as `rejected`.
It returns `null` if no such record exists, and throws a `StateError` if the blob is no longer in the cache, which may evict it once the record settled.

 - `reupload(sha256)`: schedules an immediate push to **every** server in the record's `servers` list, including those that already accepted it. Useful when you suspect a server dropped your blob. Acks and `deliveredAt` are kept regardless of the new attempt's outcome.
 - `reupload(sha256, server: s)`: pushes to that server, along with the servers the record still owes if it is pending and those an earlier `reupload` still pushes to. If `s` is new to the record, it joins the target list and the record goes back to pending until `s` answers. If `s` was already there, the historical state is kept. A `server` that is not an http or https url throws an `ArgumentError`.

Both forms clear the refusals of the servers they push to, so a server that refused the blob is tried again, and the record is pending until it answers.
Both reset the [backoff](#backoff).

### Removing records

A settled record, `delivered` or `rejected`, is removed `removeSettledAfter` after its `deliveredAt`, 30 days by default, at a periodic tick, unless a `reupload` push still owes an answer.
Pass `removeSettledAfter: null` to keep the records until you remove them, for a `reupload` months later for instance.
A record queued again after its removal starts over, and sends the blob to every server again.

 - `removeSettled(settledBefore: ...)` deletes the records settled before that date, as the ticks do. An app that never calls `start()` calls it itself.
 - `remove(sha256, account: ...)` deletes that one record, settled or not, and returns it, or `null` if there is none. An attempt in flight is aborted, and the record stays gone.
 - `clearLocalAccountData(account: ...)` deletes every record queued under that account, settled or not. Other accounts and records without an account are untouched.
 - `clearAllLocalData()` deletes every record.

The blobs stay in the cache either way: only the queue's pins are released.

### Pin ownership

The queue pins the blob in the `BlossomCache` while it still sends it: while a record is pending, or while a server `reupload` pushes to has not answered.
It releases the pin once the record settles, `delivered` or `rejected`, and the push is over.
It pins under its own holder, `pinHolder` (`dostr_upload_queue` by default), followed by `:` and the account for a record queued under one, so each record owns exactly one pin.
**It never touches pins held by anyone else**: pin the blob yourself, before or after `upload()`, and your pin survives delivery.
Keep `pinHolder` stable across restarts, and give each queue sharing a cache its own.

A blob deleted from the cache while still pending fails its next attempt with `lastErrors[server] = 'blob bytes missing from cache'`.
The record stays in the store, and no request is sent.

### Refusals

A server answering 413 (too large) or 415 (type not accepted) would give the same answer on every attempt, so the queue stops sending it the blob.
The server moves to `QueuedUpload.rejectedServers`, with the `X-Reason` it gave if any.
So does a server answering a 2xx whose blob descriptor names another sha256: it altered the blob before storing it, so the URL of the blob sent would not serve it.
A 2xx without a descriptor is an ack.
Every other failure stays retryable, 401, 402 and 403 included: the account or the server's terms may change.

Once every server has accepted or refused, the record is settled.
With at least one refusal its status is `rejected` rather than `delivered`: `deliveredAt` is set, the pin released, the record leaves `watchPending()`, and `sync()` reports it in `rejected`.

Blobs of at least `checkUploadMinSize` bytes (1 MiB by default) are first checked with BUD-06 (`HEAD /upload`), so a server that would refuse one never receives its bytes.
A server may also cut the connection on an oversized upload rather than answer it, and only the check catches that.
A check answered with 401, 402 or 403 holds back the upload to that server for this attempt, since the upload would get the same answer: the server stays owed, with that answer in `lastErrors`, and is checked again at the next attempt.
It is a hint: a server without BUD-06, a check that fails, or one without an answer within `checkUploadTimeout` (30 s by default, then aborted) lets the upload go ahead.
The check carries the same authorization as the upload, so it costs no extra signature.

### Requests

The queue talks to Blossom servers itself, over `package:http`.
Each attempt:

1. Signs one kind 24242 event (BUD-11): `t` set to `upload`, `x` set to the blob's sha256, an `expiration` 24 hours ahead, and one `server` tag per target domain, so the token is only valid for this blob on these servers. It travels in `Authorization: Nostr <token>`, base64url without padding. The later attempts of a record queued under an account reuse it for 12 hours, as long as it covers their servers, which leaves it 12 hours to run. A record queued under none gets a new throwaway key each attempt.
2. For a blob of at least `checkUploadMinSize` bytes, sends `HEAD /upload` to every target with `X-SHA-256`, `X-Content-Length` and `X-Content-Type` (BUD-06).
3. Sends `PUT /upload` to the targets that did not refuse or deny it, with `X-SHA-256` and `Content-Type` (BUD-02). A 2xx is an ack, unless its blob descriptor names another sha256.

With a remote signer, that is one prompt per record every 12 hours at most, however many servers it reaches and however many retries it takes, plus one when `enqueue` or `reupload` adds a server it does not cover.
Each attempt sends the blob to every target at once, and each answer is saved as soon as it comes back, so a slow server does not hold back the acks of the others.

The signature has no timeout: a remote signer may wait for its user to approve.
It takes no upload slot meanwhile, so the other records go ahead.
Nor has the upload as a whole: a slow link, such as Tor, may take hours to send a large blob, and any deadline would assume a minimum speed nobody knows.
An upload is aborted instead once `stallTimeout` (5 minutes by default) passes without the HTTP client taking a byte of the blob or the server answering, as on a connection the network dropped without closing it.
The error is `no progress for 300s`, and the attempt is retried with backoff.
In a browser, `package:http` takes the whole blob before sending it, so a slow upload would look stalled: `defaultStallTimeout` is null there.
An upload also ends when the network fails it, when the device [goes offline](#connectivity), or when `remove`, a `clear*` method or `dispose` aborts it.
`dispose` does not wait for a pending signature either.
An attempt it aborts does not count: the answers it got are kept, and the record stays due for the next launch.

Pass an `httpClient` to choose the transport, for instance one with a proxy or custom certificates.
It stays yours to close.
A client the queue opened itself is closed by `dispose`.

### Connectivity

Pass the platform's connectivity as `onlineSignal`, such as a stream of `connectivity_plus`:

```dart
UploadQueue(
  cache: cache,
  store: store,
  onlineSignal: yourConnectivityStream, // true while online, false otherwise
);
```

While its latest value is `false`, the periodic retries pause, and the `false -> true` edge replays everything due at once.
`retryNow()` and `sync()` run regardless of it.
Without `onlineSignal`, the queue assumes it is online and the periodic retries always run.

The `true -> false` edge aborts the requests in flight, since their connections went with the network.
Their servers get `aborted: the device went offline` in `lastErrors`, and their attempts count as offline: see [Backoff](#backoff).
A signature still pending is kept, and so are the requests an attempt sends after the edge.

### Backoff

A record whose attempt leaves a server owed is tried again after a backoff drawn between `initialBackoff` and an exponential cap, at most `maxBackoff`.
It grows with `QueuedUpload.onlineFailures`, the attempts in a row that left a server owed.
`enqueue` and `reupload` reset it, and an attempt the queue knows ran offline leaves it unchanged: that record is tried again after `initialBackoff`.

An attempt counts as offline when no server answered while it ran and `onlineSignal` said `false` when it started or when it ended, or when going offline aborted one of its requests.
It counts as online when a server answered while it ran, for any record, or when `onlineSignal` said `true` both when it started and when it ended.

### Unreachable servers

A server found unreachable while online, without an answer or with a 502, 503 or 504, waits out a backoff of its own, whatever the record: the other records owed to it skip it meanwhile, with its error in `lastErrors`.
So a dead server is tried once a round, not once per record.
Without `onlineSignal`, a server counts as unreachable only while other servers answer, so an outage of the device is not blamed on the servers.
Any other answer, a 500 included, ends the server's wait.

The `false -> true` edge of `onlineSignal` and `sync()` end every wait.
A server `reupload` pushes to is sent the blob even while it waits.

### Device clock

The queue schedules its retries with the device clock, the only one that survives a restart.
A wait that ends further ahead than any the queue sets, the longer of `initialBackoff` and `maxBackoff`, means the clock was set back.
That wait is over: the record is tried at once, rather than held back for as long as the clock went back.

### Background errors

`upload`, `reupload`, `remove` and the other calls throw what the store throws.
The work the queue does in the background, such as writing what an attempt did, reports its errors to `onError`, and so does a stored record the queue cannot read:

```dart
UploadQueue(
  cache: cache,
  store: store,
  onError: (error, stackTrace) => log('upload queue: $error'),
);
```

The record stays as last stored, and is tried again.
Without `onError`, these errors are uncaught errors of the zone, which end a Dart program that does not catch them.

### What the queue does not do

 - **It never hashes.** The caller gives the sha256, which `BlossomCache.put` computes by default.
 - **It never uses BUD-05 `/media`.** The server would re-encode the blob and change its sha256.
 - **It never mirrors (BUD-04)** from one server to another: each server gets the blob from the device.
 - **It never shares its store.** Two queues on one database, in two isolates for instance, undo each other's writes: see [Storage](#storage).
 - **It does not give up on other failures.** Only a refusal for good stops it for a server. Anything else, such as a server that is down or asks for payment, is retried forever with exponential backoff. Inspect `QueuedUpload.lastErrors` and call `remove` if needed.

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
  removeSettledAfter: const Duration(days: 30),     // remove a settled record this long after, null to keep it
);
```

## Testing your integration

`UploadQueue` is unit-testable without a network or a database.
Pass a `MockClient` of `package:http/testing.dart`:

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
 - `pubkey` is `account`, on `upload`, `enqueue`, `get`, `watch`, `reupload`, `remove`, `sync`, `clearLocalAccountData`, `QueuedUpload` and `QueuedUpload.keyFor`. Stored records keep their `pubkey` field.
 - `UploadQueueStore` keeps maps of JSON-compatible values, and the queue does the rest: it has no `name`, `update`, `watch` or `watchPending`. `SembastUploadQueueStore(db, storeName: storeName)` of [`dostr_upload_queue_sembast`](https://pub.dev/packages/dostr_upload_queue_sembast) reads the queue the shim stored, and `InMemoryUploadQueueStore` is `MemoryUploadQueueStore`.
 - The shim pinned under `blossom_upload_queue_shim:<name>`, the name of its store. Pass `pinHolder: 'blossom_upload_queue_shim:blob_uploads'`, or your `storeName` in place of `blob_uploads`, so the queue releases the pins of the records the shim queued.
 - `sync(concurrency:)` is `maxConcurrentUploads` on the constructor, 4 by default, which caps every attempt, not only those of `sync`.
 - The shim kept settled records until removed. The queue removes them 30 days after they settled: pass `removeSettledAfter: null` to keep them.
 - `watchPending` takes no `pubkey`: filter on `QueuedUpload.account`.
 - `UrlSet` comes from `dostr_url_set`, which this package does not re-export.
 - `QueuedUpload.servers`, `ackedServers`, `forcedServers` and the keys of `lastErrors` and `rejectedServers` are `BlossomServerUrl`s.
 - `QueuedUpload` has no public constructor, `copyWith`, `toMap` or `fromMap`: the queue alone makes records, and a store keeps the maps it gives.
 - `upload` and `enqueue` throw an `ArgumentError` on a `sha256` that is not lowercase hex.

The [changelog](CHANGELOG.md) lists the changes in behavior.
Records stored by the shim 0.8.0 or older still carry `pinnedByShim`, and their pin under `BlossomCache.defaultHolder`, which the shim moved to its own holder on first use: open them once with the shim 0.9.0 or later before switching, or release those pins yourself.
