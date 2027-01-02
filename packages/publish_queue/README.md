# dostr_publish_queue

An offline-first queue for Nostr events, in front of the publishes of [`dostr_core`](https://pub.dev/packages/dostr_core).

`RelayPublishes.publish` sends a signed event to the relays you pick once, and reports what each relay did. If the network is down, the app is backgrounded or the process is killed, the event is gone. This queue stores the event first, in the [store](#storage) you give it, then keeps sending it until every relay has accepted it, refused it for good, or stayed unreachable while the device was online:

 - **Stored before sent.** `publish()` returns once the event is stored, before any network attempt. Delivery goes on asynchronously, and resumes when a queue next opens the [store](#storage).
 - **Delivered to every relay.** An entry is `delivered` only once *every* relay it targets has accepted the event, and a relay that accepted it stays counted. A partial success retries the relays still owed, with backoff.
 - **Relays found later.** Target an account's NIP-65 outbox, its recipients' inboxes or their NIP-17 DM relays with a [`dostr_url_set`](https://pub.dev/packages/dostr_url_set) `UrlSet`, offline included. The set is resolved once online, then frozen.
 - **Only what relays would keep.** A newer version of a replaceable event supersedes an older one still queued, a NIP-09 deletion request cancels the events it deletes before they go out, and an ephemeral or expired event is never sent.
 - **Bounded.** Each relay gets at most `maxConcurrentPublishes` events at once, oldest entry first, so a slow relay holds back none of the others. Settled entries are removed after 30 days.

[Semantics](doc/semantics.md) gives the exact rules: terminal refusals, dead relays, NIP-42, cancellation, removal and the device clock.

## Install

```yaml
dependencies:
  dostr_publish_queue: ^0.1.0
```

## Quick start

```dart
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_fetchers/dostr_fetchers.dart';
import 'package:dostr_publish_queue/dostr_publish_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';

final relayManager = RelayManager(
  nostrTransportFactory: webSocketTransportFactory(),
);
final reqs = RelayReqs(
  relayManager: relayManager,
  eventVerifier: Bip340EventVerifier(),
);
final nip65 = Nip65Fetcher(reqs: reqs);

final queue = PublishQueue.withDostr(
  relayManager,
  store: MemoryPublishQueueStore(), // forgets the queue on restart, see Storage
  relayListFn: fetcherUrlListFn(
    nip65: nip65,
    dmRelays: DmRelaysFetcher(reqs: reqs, nip65Fetcher: nip65),
  ),
)..start();

// Returns as soon as the event is stored. Delivery is now the queue's job.
await queue.publish(
  signedEvent,
  relaySet: const UrlSet.explicit([
    'wss://relay.primal.net',
    'wss://relay.ditto.pub',
  ]),
);

// Or let the queue find the author's write relays later, offline included.
await queue.publish(signedEvent, relaySet: UrlSet.outbox(signedEvent.pubkey));
```

The full example is in [example/dostr_publish_queue_example.dart](example/dostr_publish_queue_example.dart).

## Storage

`PublishQueue` takes a `PublishQueueStore`, where it keeps its records between runs:

 - `MemoryPublishQueueStore` keeps them as long as the process lives, for tests and for queues that need not survive a restart.
 - To keep them across restarts, implement `PublishQueueStore` on your app's database: `readAll`, `read`, `put` and `delete` keep maps of JSON-compatible values under string keys, as the queue gives them. `readAll` gives them one at a time, as a stream.

For [sembast](https://pub.dev/packages/sembast), which keeps its whole database in memory, copy this store:

```dart
import 'package:dostr_publish_queue/dostr_publish_queue.dart';
import 'package:sembast/sembast.dart';

class SembastPublishQueueStore implements PublishQueueStore {
  final Database _db;
  final StoreRef<String, Map<String, Object?>> _store;

  SembastPublishQueueStore(Database db, {String storeName = 'broadcasts'})
    : _db = db,
      _store = stringMapStoreFactory.store(storeName);

  @override
  Stream<MapEntry<String, Map<String, Object?>>> readAll() =>
      _store.stream(_db).map((record) => MapEntry(record.key, record.value));

  @override
  Future<Map<String, Object?>?> read(String key) => _store.record(key).get(_db);

  @override
  Future<void> put(Map<String, Map<String, Object?>> records) =>
      _db.transaction((txn) async {
        for (final MapEntry(:key, :value) in records.entries) {
          await _store.record(key).put(txn, value);
        }
      });

  @override
  Future<void> delete(List<String> keys) => _store.records(keys).delete(_db);
}
```

A store serves one queue at a time. Two queues on the same database, such as the app's and one in a background isolate (workmanager, BGTaskScheduler), undo each other's writes and never see the records the other adds. So on mobile, the events queued before the app was killed go out at its next launch, unless a background task opens its own queue on the store while no other queue has it open. `dispose` waits for the writes in progress, so the database can be closed after it. [Storage](doc/semantics.md#storage) explains how the queue reads and writes its store.

## Usage

### Publish

`publish(event, relaySet:, account:)` stores a signed event, then attempts it at once in the background. It never waits on the network, and never signs: sign the event before queuing it.

Records are keyed by `(event.id, account)`. Publishing an event again under the same account merges the relays into its entry, and under another account makes another entry. `get`, `watch` and `watchPending` show where the entries stand, `republish` pushes an event again, to its relays or to a new one, and `cancel` stops the retries of a pending entry.

### Relay sets

A `UrlSet` of [`dostr_url_set`](https://pub.dev/packages/dostr_url_set) describes where an event goes instead of listing URLs:

```dart
UrlSet.explicit(['wss://a', 'wss://b'])  // fixed URLs
UrlSet.outbox(pubkey)                    // NIP-65 write relays
UrlSet.nip65(pubkey)                     // every NIP-65 relay, read and write
UrlSet.inbox(pubkey)                     // NIP-65 read relays
UrlSet.dm(pubkey)                        // NIP-17 DM relays (kind 10050)
UrlSet.private(pubkey)                   // NIP-37 private relays (kind 10013)
UrlSet.union([a, b])                     // every relay of every set
UrlSet.fallback([a, b])                  // first set with at least one relay
UrlSet.first(count, set)                 // the first count relays of set
```

Combine the sets of several accounts with `union`, and use `dm`, not `inbox`, for gift wraps. A set that needs a lookup goes through the `relayListFn` you pass, usually `fetcherUrlListFn` of [`dostr_fetchers`](https://pub.dev/packages/dostr_fetchers). The queue resolves it once online, then freezes the relays it found into the entry.

### Accounts

`account` labels the local account an entry was queued under, by its pubkey, so its queue can be dropped on logout:

```dart
await queue.publish(event, relaySet: ..., account: myPubkey);
...
await queue.clearLocalAccountData(account: myPubkey); // wipe this account
await queue.clearAllLocalData();                      // wipe everything
```

It need not be `event.pubkey`: for a gift wrap, pass the real sending account, since `event.pubkey` is a throwaway key. An entry queued under no account is never removed by `clearLocalAccountData`.

### Authentication

A relay may ask for NIP-42 authentication before it accepts an event, as private relays (NIP-37) do. `withDostr` takes `authPolicyOf`, which gives the `AuthPolicy` of each publish from the event and the account it was queued under:

```dart
PublishQueue.withDostr(
  relayManager,
  store: store,
  authPolicyOf: (event, account) {
    if (event.kind == 1059) {
      final wrapSigner = wrapSigners[event.pubkey];
      return wrapSigner == null ? null : AuthPolicy.allow(wrapSigner);
    }
    if (account == null) return null;
    final signer = accounts.getAccount(account);
    return signer == null ? null : AuthPolicy.allow(signer);
  },
);
```

Never authenticate a gift wrap as its sender: that tells the recipient's relay who wrote to them. Authenticate it as its one-time key: `wrapSigners` above is a map of yours that holds, by pubkey, the `wrapSigner` you gave to `GiftWrap.toGiftWrap` of [`dostr_nip59`](https://pub.dev/packages/dostr_nip59). The queue does not store that key: keep its private key until the wrap is delivered if the wrap must still authenticate after a restart.

### Connectivity

Pass the platform's connectivity as `onlineSignal`, such as a stream of `connectivity_plus`:

```dart
PublishQueue.withDostr(
  relayManager,
  store: store,
  onlineSignal: yourConnectivityStream, // true while online, false otherwise
);
```

While it says offline, the periodic retries pause, and coming back online sends everything due at once. Without it, `withDostr` reads the network from the connections of the `RelayManager`, which never pauses the retries: see [Connectivity](doc/semantics.md#connectivity).

### Removing records

The periodic ticks of `start()` remove an entry 30 days after it settled. Pass `removeSettledAfter: null` to keep the entries, to `republish` an old event to a relay found later for instance:

```dart
PublishQueue.withDostr(
  relayManager,
  store: store,
  removeSettledAfter: null,
);
```

`remove`, `removeSettled`, `clearLocalAccountData` and `clearAllLocalData` remove entries on demand.

### Errors

The calls throw what the store throws. The work the queue does in the background, such as writing what an attempt did, reports its errors to `onError`, which both constructors take:

```dart
PublishQueue.withDostr(
  relayManager,
  store: store,
  onError: (error, stackTrace) => log('publish queue: $error'),
);
```

Without `onError`, these errors are uncaught errors of the zone, which end a Dart program that does not catch them.

## What the queue does not do

 - **It never signs.** Sign the event before queuing it.
 - **It never removes a pending entry on its own.** Only settled entries go, `removeSettledAfter` after they settled, and `remove`, `clearLocalAccountData` or `clearAllLocalData` remove the others.
 - **It never shares its store.** Two queues on one database, in two isolates for instance, undo each other's writes: see [Storage](#storage) for background tasks.
 - **It applies no max-attempts limit.** Retryable failures continue with exponential backoff until they ack, are cancelled, are terminally refused, or are cut off.

## Tuning

```dart
PublishQueue.withDostr(
  relayManager,
  store: store,
  publishTimeout: defaultPublishTimeout,       // how long each relay has to answer, NIP-42 aside
  tickInterval: const Duration(seconds: 30),   // periodic retry scan
  initialBackoff: const Duration(seconds: 5),  // backoff floor
  maxBackoff: const Duration(minutes: 30),     // backoff ceiling, and the wait between tries of a relay cut off
  maxUnreachableRounds: 12,                    // cuts off dead relays, and those asking for an identity
  maxConcurrentPublishes: 10,                  // events sent to each relay at once, the others wait their turn
  removeSettledAfter: const Duration(days: 30), // removes the records settled that long ago, null keeps them
);
```

## Architecture in one diagram

```
caller.publish(event, relaySet)
        │
        ▼
  store write ────── durable, returns to caller here
        │
        ▼
  deleted by a queued deletion request?  ────►  cancelled, never sent
        │
        ▼
  newer versions of the event?           ────►  wait while headed to its relays, superseded once held
        │
        ▼
  resolve pendingRelaySet (once)         ────►  retry with backoff while unavailable, known relays go on
        │
        ▼
  for each relay still owed:
  wait for a publish slot of the relay   ────►  maxConcurrentPublishes, oldest entry first
        │
        ▼
  skip it if found unreachable           ────►  until its backoff runs out, for every event
        │
        ▼
  RelayPublishes.publish(event, relays: [relay]).done
        │
        ▼
  accepted into ackedRelays              ────►  delivered when ⊇ relays
  terminal refusal into terminalErrors   ────►  failed when all remaining are terminal
  unreachable while online               ────►  cut off after 12 online rounds, tried every maxBackoff
  identity the auth policy does not give ────►  cut off after 12 attempts, tried every maxBackoff
  retryable error into lastErrors              (otherwise schedule backoff)
```

A `Timer.periodic` scans for due entries every `tickInterval` and replays whatever is overdue, oldest entry first. It only reads the entries still to send, however many settled entries the store keeps. `retryNow()` runs the same scan immediately.

## Testing your integration

`PublishQueue` is unit-testable without relays. Pass a `PublishFn` to the default constructor. The queue calls it once per relay, so `relays` holds a single one:

```dart
final queue = PublishQueue(
  publishFn: (event, relays, {account}) async => {
    for (final relay in relays) relay: const RelayPublishOutcome.accepted(),
  },
  store: MemoryPublishQueueStore(),
);
```

The package's own test suite uses exactly this approach, see [test/support/fake_publisher.dart](test/support/fake_publisher.dart).

## Coming from `broadcast_queue_shim_for_ndk`

`OfflineBroadcast` is `PublishQueue`, and `OfflineBroadcast.withNdk(ndk, ...)` is `PublishQueue.withDostr(relayManager, ...)`. The other renames and API changes:

 - `broadcast` is `publish`, `rebroadcast` is `republish`, `QueuedBroadcast` is `QueuedPublish`, `BroadcastStatus` is `QueuedPublishStatus`, and `BroadcastFn` is `PublishFn`, passed as `publishFn`.
 - `db` and `storeName` are `store`, a `PublishQueueStore`: pass `SembastPublishQueueStore(db, storeName: storeName)`, the class to copy from [Storage](#storage). Its default `storeName`, `broadcasts`, is the shim's.
 - `pubkey` is `account`, on `publish`, `get`, `watch`, `republish`, `cancel`, `clearLocalAccountData`, `QueuedPublish` and `QueuedPublish.keyFor`. Stored records keep their `pubkey` field.
 - `maxInaccessibleAttemptsPerRelay` is `maxUnreachableRounds`, and `inaccessibleAttempts` is `QueuedPublish.unreachableRounds`.
 - `PublishFn` takes the event, the relays as `RelayUrl`s and the `account` the event was queued under, and returns the `RelayPublishOutcome` of each relay. `perAttemptTimeout` is `publishTimeout` on `withDostr`: a `PublishFn` bounds its own attempts.
 - `withNdk` built the relay list lookups itself. Pass `relayListFn`, built with `fetcherUrlListFn` of `dostr_fetchers`: `relayListDiscoveryRelays` and `relayListQueryTimeout` are the `relays` and `timeout` of its fetchers.
 - `UrlSet` comes from `dostr_url_set`, which this package does not re-export.
 - `QueuedPublish.relays`, `ackedRelays`, `forcedRelays` and the keys of `lastErrors`, `terminalErrors` and `unreachableRounds` are `RelayUrl`s.
 - `QueuedPublish` has no public constructor, `copyWith`, `toMap` or `fromMap`: the queue alone makes records, and a store keeps the maps it gives.
 - `publish` throws on an unsigned event, where NDK signed it.

The [changelog](CHANGELOG.md) lists the changes in behavior. A queue stored by the shim loads unchanged in a `SembastPublishQueueStore` on the same database and `storeName`. An event the shim stored unsigned, counting on NDK to sign it, is never sent: a signed copy has the same id, so remove the record with `remove` before queuing the event again, signed.
