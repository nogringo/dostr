# dostr_publish_queue

An offline-first queue for Nostr events, in front of the publishes of [`dostr_core`](https://pub.dev/packages/dostr_core).

`RelayPublishes.publish` sends a signed event to the relays you pick once, and reports what each relay did.
If the network is down, the app is backgrounded or the process is killed, the event is gone.
This queue stores the event first, in the [store](#storage) you give it, then keeps sending it until every relay has accepted it, refused it for good, or stayed unreachable while the device was online:

 - **Local persistence first.** `publish()` returns once the event is stored, before any network attempt. Delivery happens in the background and survives restarts.
 - **Full delivery.** An entry is only `delivered` once *every* targeted relay has accepted the event. A partial success keeps it pending and retries the relays still owed.
 - **Monotonic ack history.** A relay that accepted the event never un-acks, so a delivered entry never flips back to pending on a transient outage.
 - **Terminal refusals.** An `OK false` with a `blocked`, `invalid`, `mute`, `pow` or `restricted` prefix, an event too long for the relay, or a relay the `RelayManager` blocks, stops the retries on that relay and shows as `QueuedPublishStatus.failed`.
 - **Dead relay cutoff.** A relay unreachable for 12 online rounds in a row, or asking 12 times in a row for an identity the auth policy does not give, is cut off for that event, then tried again every `maxBackoff`. A relay found unreachable is tried once a round for every event owed to it, not once per event.
 - **Relay sets resolved offline.** Target an account's NIP-65 outbox, its recipients' inboxes, NIP-17 DM relays or NIP-37 private relays with a [`dostr_url_set`](https://pub.dev/packages/dostr_url_set) `UrlSet`, without knowing the URLs yet. The set is stored as is, resolved once online, then frozen.
 - **Superseded versions.** An older version of a replaceable or addressable event still pending waits while newer versions head to all its relays, and is superseded once they hold them. It goes out if a newer version does not reach them.
 - **Deletion requests honored offline.** A NIP-09 deletion request cancels the pending entries of the events it deletes, so a note deleted before it went out never goes out.
 - **No stale events.** `publish` refuses ephemeral events, which relays do not keep for later, and an event past its NIP-40 expiration is no longer sent.
 - **Ordered, capped publishing.** At most `maxConcurrentPublishes` entries publish at once, taken in the order they were queued, so a backlog piled up offline goes out in order.
 - **Cancellation and removal.** `cancel` stops one entry and keeps it in the store, `remove` drops it, `removeSettled` prunes the settled history, and `clearLocalAccountData` wipes one account's queue on logout.
 - **No auto-deletion by default.** Delivered entries stay in the store and can be published again later, to a freshly discovered relay for instance, until you remove them or set `removeSettledAfter`.

## Install

```yaml
dependencies:
  dostr_publish_queue: ^0.1.0
  dostr_publish_queue_sembast: ^0.1.0 # or your own PublishQueueStore
```

## Quick start

```dart
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_fetchers/dostr_fetchers.dart';
import 'package:dostr_publish_queue/dostr_publish_queue.dart';
import 'package:dostr_publish_queue_sembast/dostr_publish_queue_sembast.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:sembast/sembast_io.dart';

final db = await databaseFactoryIo.openDatabase('publish_queue.db');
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
  store: SembastPublishQueueStore(db),
  relayListFn: fetcherUrlListFn(
    nip65: nip65,
    dmRelays: DmRelaysFetcher(reqs: reqs, nip65Fetcher: nip65),
    blossomServers: BlossomServersFetcher(reqs: reqs, nip65Fetcher: nip65),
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

 - [`dostr_publish_queue_sembast`](https://pub.dev/packages/dostr_publish_queue_sembast) keeps them in a sembast database.
 - `MemoryPublishQueueStore` keeps them as long as the process lives, for tests and for queues that need not survive a restart.
 - For another database, implement `PublishQueueStore`: `readAll`, `put` and `delete` keep maps of JSON-compatible values under string keys, as the queue gives them.

The queue reads the store once, on its first use, then keeps every record in memory and only writes to it.
Each write is one `put` or `delete` that completes once the change is durable, and the queue applies it in memory only then, so a failed write changes nothing.
A store therefore serves one queue at a time.
`dispose` waits for the writes in progress, so the database can be closed after it, and ends the streams of `watch` and `watchPending`.

A stored record the queue cannot read, such as one a newer version of this package wrote, is reported to [`onError`](#background-errors) as a `FormatException` and skipped.
It stays in the store, and `remove`, `clearLocalAccountData` and `clearAllLocalData` still delete it.

## Semantics

### `publish(event, {required UrlSet relaySet, String? account})`

Persists `event` and schedules an immediate attempt to the relays of `relaySet` (see [Relay sets](#relay-sets)).
`event` must be signed: the queue never signs, and `publish` throws an `ArgumentError` on an unsigned event.
It throws an `ArgumentError` too on an ephemeral event (kind 20000 to 29999), which relays do not keep for later, and on an event past its NIP-40 `expiration`.
URLs are normalized as `RelayUrl.tryParse` does, and those that are not ws or wss urls are dropped.
`publish` never waits on the network.
A set that needs no lookup and holds no relay throws an `ArgumentError`.

Records are keyed by the pair `(event.id, account)`.
If a record with the same pair already exists, the relay lists are merged: `deliveredAt` is kept if every relay in the merged list has already acked, otherwise the entry goes back to pending so the missing relays get the event.
A relay set that needs a lookup is merged the same way once it resolves.
Either way the entry is attempted right away and its backoff starts over, and the relays it cut off for staying unreachable are tried again from the first round.
The same event queued under a different `account` is a separate record.

A NIP-09 deletion request cancels the pending entries of the events it deletes, see [Deletion requests](#deletion-requests).

`account` is optional and defaults to `null` (unattributed).
See [Account-scoped clearing](#account-scoped-clearing) for what it buys you, and [Authentication](#authentication) for the publishes.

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

Every leaf reads the list of one account.
Combine several with `union`: `UrlSet.union([for (final p in recipients) UrlSet.dm(p)])`.
`UrlSet.blossom` names Blossom servers, not relays: `publish` rejects it with an `ArgumentError`.
Use `dm`, not `inbox`, for gift wraps.

The lookups go through the `relayListFn` you pass, usually `fetcherUrlListFn` of [`dostr_fetchers`](https://pub.dev/packages/dostr_fetchers), which reads the lists from the account's write relays and a few indexers, with its cache.
Pass it a `PrivateRelaysFetcher` as `privateRelays` to resolve `UrlSet.private`: the list is encrypted to its owner, so a lookup for an account without a signer here is unavailable and retried.
Without a `relayListFn`, only sets that need no lookup are accepted.

The set is persisted with the entry, which stays `pending` with an empty `relays` list and a non-null `pendingRelaySet`.
The worker resolves it on its next attempt and, **the first time every lookup concludes**, freezes the result into `relays` and clears `pendingRelaySet`.
Later retries push to those frozen relays and never look the lists up again.
A set that needs no lookup is resolved at enqueue time.

Each lookup ends in one of three states:

 - **found**: the list exists (it may hold no relay of the wanted kind).
 - **not found**: relays answered and none holds the list. It counts as an empty list.
 - **unavailable**: no relay answered, or the list could not be decrypted. Whether the list exists is unknown.

If any lookup the result depends on is unavailable, nothing is frozen: the entry records `resolutionError`, increments `resolutionAttempts` and retries with backoff.
This matters for `fallback`: an offline lookup never falls through to the next set, so going offline cannot lock an entry onto its fallback relays.

If the whole set resolves to no relay, the entry becomes `failed` with `resolutionError: 'relay set resolved to no relay'`.
Calling `publish` again with a set queues a new resolution on the same entry.

The queue never times a lookup out as a whole, so a remote signer (NIP-46, NIP-55) can wait for the user's approval as long as it takes: bound the network part in the fetchers.
`dispose` does not wait for such a lookup: the resolution is abandoned without writing and starts over on the next run.
Once frozen, private relays are stored in plain text in the queue's database.

### Replaceable and addressable events

Relays keep only the latest version of a replaceable (kind 0, 3, 10000-19999) or addressable (kind 30000-39999, per `d` tag) event: the highest `created_at`, then the lowest id.
So an older version only needs to reach the relays no newer version will.
A pending record of an older version is weighed against the newer versions of the same address in the store:

 - While the newer versions, together, hold or are still headed to every relay it owes, it waits: it stays `pending` but is not sent.
 - Once they hold every relay it owes, it becomes `QueuedPublishStatus.superseded`: it is no longer retried, `supersededBy` holds the id of the newest version, and it leaves `watchPending()` but stays in `listAll()`.
 - Otherwise it goes to all its relays: those that also get a newer version keep the newer one.

A newer version counts on the relays that acked it, and on those it is still being sent to while it is pending: a relay that refused it for good, or that a cancelled or removed version never reached, does not count.
So an older version waiting on a newer one goes out once that one is cancelled, removed or refused for good.
A relay set still to resolve only counts for the same set still to resolve, and an older version waiting on it does not look its lists up meanwhile.

This spans every `account` label, since relays do not care which local account queued a version.
It holds for a version older than one already in the store too: queued after newer versions that hold all its relays, it is stored superseded and never sent.
Older versions that were already delivered or failed keep their status.
`publish` reopens a superseded record, and `republish` still forces one push of it, which stays superseded.

Edit a NIP-65 list twice offline, sending both versions to the same relays, and only the second version goes out once back online.

### Deletion requests

A NIP-09 deletion request (kind 5) queued with `publish` stops the pending entries of the events relays delete for it, whatever their `account`:

 - the events it names in an `e` tag, signed by its signer;
 - the gift wraps (kind 1059) it names in an `e` tag whose `p` tag is its signer, since NIP-59 leaves the deletion of a wrap to its recipient;
 - the versions of the addresses it names in an `a` tag, signed by its signer, up to its `created_at`.

Each of these entries still pending becomes `cancelled`, with `deletedBy` holding the id of the request, and leaves `watchPending()`.
A push `republish` queued on any of them is dropped.
Entries already delivered, failed or superseded keep their status: send the request to their relays to delete the event there.

An event queued while a deletion request of it is in the store is stored cancelled and never sent.
A cancelled request no longer counts, but leaves its targets cancelled: `publish` reopens them.
A deletion request never deletes another one.

Write a note and delete it offline, and the note never goes out.

### Account-scoped clearing

`account` labels the local account an entry was queued under, by its pubkey, so its queue can be dropped on logout:

```dart
await queue.publish(event, relaySet: ..., account: myPubkey);
...
await queue.clearLocalAccountData(account: myPubkey); // wipe this account
await queue.clearAllLocalData();                      // wipe everything
```

 - It need not be `event.pubkey`. An event may be queued under an account that did not sign it (republishing someone else's note), and for a gift wrap (kind 1059) `event.pubkey` is an ephemeral throwaway key. Pass the real sending account so NIP-17 DMs and other wraps can still be cleared.
 - Leaving `account` `null` leaves the entry **unattributed**: retried like any other, keyed by the bare `event.id`, but never removed by `clearLocalAccountData`.
 - `clearLocalAccountData` removes matching entries for good, delivered or not. It is safe to call while attempts are in flight (a concurrent attempt no-ops once its record is gone). Calls take effect in the order they are made, so a `publish` called before the clear is cleared with it.
 - `get`, `watch`, `republish`, `cancel` and `remove` take the same optional `account` to select which record they act on. `watchPending` and `listAll` span all accounts; filter on `QueuedPublish.account` for one.
 - `clearAllLocalData` empties the queue's store, every account and unattributed entry included.

### Authentication

A relay may ask for NIP-42 authentication before it accepts an event, as private relays (NIP-37) do.
`withDostr` takes `authPolicyOf`, which gives the `AuthPolicy` of each publish from the event and the account it was queued under:

```dart
PublishQueue.withDostr(
  relayManager,
  store: store,
  authPolicyOf: (event, account) {
    if (event.kind == 1059 || account == null) return null;
    final signer = accounts.getAccount(account);
    return signer == null ? null : AuthPolicy.allow(signer);
  },
);
```

`AuthPolicy.allow` publishes anonymously first and authenticates once a relay refuses without an identity.
A `null` policy publishes as `dostr_core` does by default.
Never authenticate a gift wrap as its sender: that tells the recipient's relay who wrote to them.
A relay that keeps asking for an identity the policy does not give is cut off for that event, see [Terminal failures](#terminal-failures).

### Connectivity

The queue only cuts a relay off while the device is online, so it has to tell a dead relay from a device without network.
An attempt counts as:

 - **online** when one of the queue's relays answered while it ran, or when the online signal said so both when it started and when it ended;
 - **offline** when it was not online and the online signal said so when it started or when it ended;
 - neither otherwise.

Only online attempts count towards the dead relay cutoff.
An offline attempt is retried after `initialBackoff` without growing the backoff, so everything goes out shortly after the network is back.
The backoff grows with the other attempts that leave relays owed, and starts over when `publish` queues the entry again or `republish` gives it a new relay.

The online signal depends on how the queue was built:

| Queue | Online signal | Pauses the periodic retries while offline |
| --- | --- | --- |
| `withDostr` or the default constructor, with `onlineSignal` | the stream you pass | yes |
| `withDostr` without `onlineSignal` | the connections of the `RelayManager` | no |
| the default constructor without `onlineSignal` | none: only the answers of relays tell | no |

Pass the platform's connectivity as `onlineSignal`, such as a stream of `connectivity_plus`:

```dart
PublishQueue.withDostr(
  relayManager,
  store: store,
  onlineSignal: yourConnectivityStream, // true while online, false otherwise
);
```

While its latest value is `false`, the periodic retries pause, and the `false -> true` edge replays everything due at once and gives the relays found unreachable, those cut off included, a fresh try.

Without `onlineSignal`, `withDostr` counts the device online once a public relay is connected, and offline once every connection to one failed or dropped.
Loopback, private, link-local and shared (CGNAT) addresses, IPv4-mapped IPv6 included, and `localhost`, mDNS `.local`, `.internal` and `.home.arpa` hosts are left out, so a connected dev relay does not mask an outage.
`dostr_core` closes idle connections, so having none tells nothing: this signal never pauses the periodic retries.
In a process without other open connections, an unreachable relay then looks like an offline device: it is retried every tick and never cut off.
Pass `onlineSignal` there too.

The default constructor without `onlineSignal` knows nothing of the network: a relay that does not answer is only cut off while other relays answer, and its backoff grows as if online.

### `retryNow()`

Forces an immediate scan of due entries, bypassing the online check.
It also tries the relays cut off whose wait is over, unless the queue knows the device is offline.
Use it as an explicit override (e.g. when the user pulls to refresh).

### `republish(id, {String? account, String? relay})`

`ackedRelays` and `deliveredAt` are monotonic.
`republish` never rewrites the past; it queues a one-shot push via a transient `forcedRelays` override that the next attempt consumes.
It returns `null` if no such record exists.

 - `republish(id)`: schedules an immediate push to **every** relay in the entry's `relays` list, including those that already acked. Useful when you suspect a relay dropped your event. Acks and `deliveredAt` are kept regardless of the new attempt's outcome.
 - `republish(id, relay: r)`: pushes to that relay, along with the relays the entry still owes if it is pending. If `r` is new to the entry, it joins the target list, the entry goes back to pending until `r` acks and its backoff starts over. If `r` was already there, the historical state is kept. A `relay` that is not a ws or wss url throws an `ArgumentError`.

### `cancel(id, {String? account})`

Stops the retries of a pending entry.
It becomes `QueuedPublishStatus.cancelled` with a `cancelledAt` timestamp, leaves `watchPending()` and stays in `listAll()`.
An unresolved relay set and a push queued by `republish` are dropped.
It returns `null` if no such record exists.

 - An entry that is already delivered, failed or superseded keeps its status. Only a queued `republish` push is dropped.
 - An attempt already in flight still completes and records its acks.
 - Relays that acked keep the event. To remove it from them, publish a NIP-09 `kind:5` deletion.
 - `publish` with the same event and `account` reopens the entry. `republish` forces one push and the entry stays cancelled.
 - A [deletion request](#deletion-requests) cancels the pending entries of the events it deletes the same way.

### `remove(id, {String? account})` and `removeSettled({required DateTime settledBefore})`

`remove` drops one entry for good, settled or not, and returns it, or `null` if no such record exists.
An attempt in flight still completes, but records nothing.

`removeSettled` drops the entries that settled before `settledBefore`, across all accounts: delivered, failed, superseded or cancelled before that date, as `QueuedPublish.settledAt` gives it, unless a `republish` push is still queued.
The queue keeps every record in memory, so keep the history bounded. Call it from time to time:

```dart
await queue.removeSettled(
  settledBefore: DateTime.now().subtract(const Duration(days: 30)),
);
```

Or let the queue do it at each tick:

```dart
PublishQueue.withDostr(
  relayManager,
  store: store,
  removeSettledAfter: const Duration(days: 30),
);
```

### Terminal failures

Each relay of an entry accepted the event, refused it for good, or is still tried.
The entry becomes `QueuedPublishStatus.failed` once every relay accepted or refused for good, with at least one refusal, and leaves `watchPending()`.
`QueuedPublish.terminalErrors` holds why each relay refused for good, and the queue stops sending it the event.

A relay refuses an event for good when:

 - it answers `OK false` with one of these NIP-01 prefixes, which a machine reads before the `:`: `blocked`, `invalid`, `mute`, `pow` or `restricted`;
 - the event is longer than it reads (`RelayFailureKind.messageTooLong`);
 - the `RelayManager` blocks it (`RelayFailureKind.blocked`);
 - the event passed its NIP-40 `expiration` before the relay accepted it: the error starts with `expired:`, and the relay set still to resolve and the push queued by `republish` are dropped.

The queue also cuts a relay off an event itself, after `maxUnreachableRounds` (12) in a row of:

 - **online rounds unreachable**: the relay could not be reached, dropped the connection or timed out. The error starts with `max-inaccessible-attempts:`, and `QueuedPublish.unreachableRounds` counts the rounds.
 - **attempts asking for an identity**: the relay asked for a NIP-42 identity that the auth policy of the publish does not give (`RelayFailureKind.identityNotAllowed`), as a relay that only takes events from its members does with a gift wrap. The error starts with `max-identity-refusals:`, and `QueuedPublish.identityRefusals` counts the attempts.

A relay cut off is tried again:

 - **unreachable**: every `maxBackoff`, on one of the entries that cut it off, unless the queue knows the device is offline, and right away when the device comes back online or the queue starts. Once it answers an attempt, for any event, the entries that cut it off go back to pending and retry it right away, after a restart too.
 - **asking for an identity**: every `maxBackoff` after the entry's last attempt, on each entry that cut it off, since the identity depends on the event and its account, unless the queue knows the device is offline. Answering other events does not reopen it.
 - **either way**: right away when `publish` is called again for the entry.

Everything else stays retryable with backoff: other refusals, such as `rate-limited:`, `auth-required:` or `error:` (NIP-01's example is `error: could not connect to the database`), unknown prefixes and messages without a colon, the other failures of an identity (`cannotSign`, `authenticationFailed`, etc.), a connection full of requests (`connectionFull`), and the exceptions a `PublishFn` throws.

A relay found unreachable while online waits out its backoff before the queue tries it again, for every event owed to it: the others skip it meanwhile and take its count.
So a dead relay is tried once a round rather than once per event, and a new event owed to it is cut off without trying it once that count is reached.

`republish` can still force another push.
If a relay later accepts an event it refused for good, its terminal error is cleared and the entry can become `delivered`.

### Background errors

`publish`, `republish`, `cancel` and the other calls throw what the store throws.
The work the queue does in the background, such as writing what an attempt did, reports its errors to `onError`, which both constructors take, and so does a stored record the queue cannot read:

```dart
PublishQueue.withDostr(
  relayManager,
  store: store,
  onError: (error, stackTrace) => log('publish queue: $error'),
);
```

The record stays as last stored, and is tried again.
Without `onError`, these errors are uncaught errors of the zone, which end a Dart program that does not catch them.

### What the queue does not do

 - **It never signs.** Sign the event before queuing it.
 - **It never auto-deletes records** unless `removeSettledAfter` is set. Even after full delivery, an entry stays in the store until `remove`, `removeSettled`, `clearLocalAccountData` or `clearAllLocalData` removes it.
 - **It applies no max-attempts limit.** Retryable failures continue with exponential backoff until they ack, are cancelled, are terminally refused, or are cut off.

## Tuning

```dart
PublishQueue.withDostr(
  relayManager,
  store: store,
  publishTimeout: defaultPublishTimeout,       // how long each attempt waits for the relays, NIP-42 aside
  tickInterval: const Duration(seconds: 30),   // periodic retry scan
  initialBackoff: const Duration(seconds: 5),  // backoff floor
  maxBackoff: const Duration(minutes: 30),     // backoff ceiling, and the wait between tries of a relay cut off
  maxUnreachableRounds: 12,                    // cuts off dead relays, and those asking for an identity
  maxConcurrentPublishes: 10,                  // publishes at once, the others wait their turn
  removeSettledAfter: null,                    // removes the records settled that long ago, see removeSettled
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
  resolve pendingRelaySet (once)         ────►  retry with backoff while unavailable
        │
        ▼
  wait for a publish slot                ────►  maxConcurrentPublishes, oldest entry first
        │
        ▼
  skip relays found unreachable          ────►  until their backoff runs out, for every event
        │
        ▼
  RelayPublishes.publish(event, relays: remaining).done
        │
        ▼
  accepted into ackedRelays              ────►  delivered when ⊇ relays
  terminal refusal into terminalErrors   ────►  failed when all remaining are terminal
  unreachable while online               ────►  cut off after 12 online rounds, tried every maxBackoff
  identity the auth policy does not give ────►  cut off after 12 attempts, tried every maxBackoff
  retryable error into lastErrors              (otherwise schedule backoff)
```

A `Timer.periodic` scans for due entries every `tickInterval` and replays whatever is overdue, oldest entry first.
It only reads the entries still to send, however many settled entries the store keeps.
`retryNow()` runs the same scan immediately.

## Testing your integration

`PublishQueue` is unit-testable without relays.
Pass a `PublishFn` to the default constructor:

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

`OfflineBroadcast` is `PublishQueue`, and `OfflineBroadcast.withNdk(ndk, ...)` is `PublishQueue.withDostr(relayManager, ...)`.
The other renames and API changes:

 - `broadcast` is `publish`, `rebroadcast` is `republish`, `QueuedBroadcast` is `QueuedPublish`, `BroadcastStatus` is `QueuedPublishStatus`, and `BroadcastFn` is `PublishFn`, passed as `publishFn`.
 - `db` and `storeName` are `store`, a `PublishQueueStore`: pass `SembastPublishQueueStore(db, storeName: storeName)` of [`dostr_publish_queue_sembast`](https://pub.dev/packages/dostr_publish_queue_sembast).
 - `pubkey` is `account`, on `publish`, `get`, `watch`, `republish`, `cancel`, `clearLocalAccountData`, `QueuedPublish` and `QueuedPublish.keyFor`. Stored records keep their `pubkey` field.
 - `maxInaccessibleAttemptsPerRelay` is `maxUnreachableRounds`, and `inaccessibleAttempts` is `QueuedPublish.unreachableRounds`.
 - `PublishFn` takes the event, the relays as `RelayUrl`s and the `account` the event was queued under, and returns the `RelayPublishOutcome` of each relay. `perAttemptTimeout` is `publishTimeout` on `withDostr`: a `PublishFn` bounds its own attempts.
 - `withNdk` built the relay list lookups itself. Pass `relayListFn`, built with `fetcherUrlListFn` of `dostr_fetchers`: `relayListDiscoveryRelays` and `relayListQueryTimeout` are the `relays` and `timeout` of its fetchers.
 - `UrlSet` comes from `dostr_url_set`, which this package does not re-export.
 - `QueuedPublish.relays`, `ackedRelays`, `forcedRelays` and the keys of `lastErrors`, `terminalErrors` and `unreachableRounds` are `RelayUrl`s.
 - `QueuedPublish` has no public constructor, `copyWith`, `toMap` or `fromMap`: the queue alone makes records, and a store keeps the maps it gives.
 - `publish` throws on an unsigned event, where NDK signed it.

The [changelog](CHANGELOG.md) lists the changes in behavior.
A queue stored by the shim loads unchanged in a `SembastPublishQueueStore` on the same database and `storeName`.
An event the shim stored unsigned, counting on NDK to sign it, is never sent: a signed copy has the same id, so remove the record with `remove` before queuing the event again, signed.
