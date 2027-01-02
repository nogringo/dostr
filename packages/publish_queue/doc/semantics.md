# Semantics

The exact rules of `PublishQueue`, call by call. The [README](../README.md) covers install, setup and the common uses.

## Storage

The queue reads its `PublishQueueStore` once, on its first use, one record at a time, so a store on disk never holds them all in memory. It keeps in memory the entries it still sends, and a summary of the others, a few hundred bytes each. It reads one of those again with `read` when it needs it: for `get`, `watch`, `republish` or `remove`, or to retry a relay cut off. `listAll` reads them all with `readAll`.

Each write is one `put` or `delete` that completes once the change is durable, and the queue applies it in memory only then, so a failed write changes nothing. A store therefore serves one queue at a time, as the [README](../README.md#storage) warns. `dispose` waits for the writes in progress, so the database can be closed after it, and ends the streams of `watch` and `watchPending`.

A stored record the queue cannot read, such as one a newer version of this package wrote, is reported to [`onError`](#background-errors) as a `FormatException` and skipped. It stays in the store, and `remove`, `clearLocalAccountData` and `clearAllLocalData` still delete it.

## `publish(event, {required UrlSet relaySet, String? account})`

Persists `event` and schedules an immediate attempt to the relays of `relaySet` (see [Relay sets](#relay-sets)). `event` must be signed: the queue never signs, and `publish` throws an `ArgumentError` on an unsigned event. It throws an `ArgumentError` too on an ephemeral event (kind 20000 to 29999), which relays do not keep for later, and on an event past its NIP-40 `expiration`. URLs are normalized as `RelayUrl.tryParse` does, and those that are not ws or wss urls are dropped. `publish` never waits on the network. A set that needs no lookup and holds no relay throws an `ArgumentError`.

Records are keyed by the pair `(event.id, account)`. If a record with the same pair already exists, the relay lists are merged: `deliveredAt` is kept if every relay in the merged list has already acked, otherwise the entry goes back to pending so the missing relays get the event. A relay set that needs a lookup is merged the same way once it resolves. Either way the entry is attempted right away and its backoff starts over (that of its lookup only when the new set needs one), and the relays it cut off for staying unreachable are tried again from the first round. The same event queued under a different `account` is a separate record.

An attempt in flight does not hold the relays added meanwhile up: they get the event at once, in an attempt of their own. Only the relays it is sending to wait for it to end, and are tried again right after if the entry still owes them the event. `republish` works the same way: the relays an attempt is sending to get its push once that attempt ends. A relay set still to resolve does not hold the relays already known up either, see [Relay sets](#relay-sets).

A NIP-09 deletion request cancels the pending entries of the events it deletes, see [Deletion requests](#deletion-requests).

`account` is optional and defaults to `null` (unattributed). See [Account-scoped clearing](#account-scoped-clearing) for what it buys you, and [Authentication](#authentication) for the publishes.

## Relay sets

The [README](../README.md#relay-sets) lists the forms of `UrlSet`. Every leaf reads the list of one account. Combine several with `union`: `UrlSet.union([for (final p in recipients) UrlSet.dm(p)])`. `UrlSet.blossom` names Blossom servers, not relays: `publish` rejects it with an `ArgumentError`. Use `dm`, not `inbox`, for gift wraps.

The lookups go through the `relayListFn` you pass, usually `fetcherUrlListFn` of [`dostr_fetchers`](https://pub.dev/packages/dostr_fetchers), which reads the lists from the account's write relays and a few indexers, with its cache. Pass it a `PrivateRelaysFetcher` as `privateRelays` to resolve `UrlSet.private`: the list is encrypted to its owner, so a lookup for an account without a signer here is unavailable and retried. Without a `relayListFn`, only sets that need no lookup are accepted.

The set is persisted with the entry, which stays `pending` with a non-null `pendingRelaySet`, and an empty `relays` list if it is new. The worker resolves it right away and, **the first time every lookup concludes**, freezes the result into `relays` and clears `pendingRelaySet`. Later retries push to those frozen relays and never look the lists up again. A set that needs no lookup is resolved at enqueue time.

Each lookup ends in one of three states:

 - **found**: the list exists (it may hold no relay of the wanted kind).
 - **not found**: relays answered and none holds the list. It counts as an empty list.
 - **unavailable**: no relay answered, or the list could not be decrypted. Whether the list exists is unknown.

If any lookup the result depends on is unavailable, nothing is frozen: the entry records `resolutionError`, increments `resolutionAttempts` and looks it up again with backoff, at `nextResolutionAt`. This matters for `fallback`: an offline lookup never falls through to the next set, so going offline cannot lock an entry onto its fallback relays.

The relays the entry already knows, from an earlier `publish` or a `republish`, do not wait for the lookups: they get the event at once, and are retried at `nextAttemptAt` with a backoff of their own. The entry stays `pending` until its set resolves, even once they all accepted the event. The relays the set adds then get the event at once, and the backoff of the entry starts over.

If the whole set resolves to no relay and the entry knows none, it becomes `failed` with `resolutionError: 'relay set resolved to no relay'`. Calling `publish` again with a set queues a new resolution on the same entry.

The queue never times a lookup out as a whole, so a remote signer (NIP-46, NIP-55) can wait for the user's approval as long as it takes: bound the network part in the fetchers. `dispose` does not wait for such a lookup: the resolution is abandoned without writing and starts over on the next run. Once frozen, private relays are stored in plain text in the queue's database.

## Replaceable and addressable events

Relays keep only the latest version of a replaceable (kind 0, 3, 10000-19999) or addressable (kind 30000-39999, per `d` tag) event: the highest `created_at`, then the lowest id. So an older version only needs to reach the relays no newer version will. A pending record of an older version is weighed against the newer versions of the same address in the store:

 - While the newer versions, together, hold or are still headed to every relay it owes, it waits: it stays `pending` but is not sent.
 - Once they hold every relay it owes, it becomes `QueuedPublishStatus.superseded`: it is no longer retried, `supersededBy` holds the id of the newest version, and it leaves `watchPending()` but stays in `listAll()`.
 - Otherwise it goes to all its relays: those that also get a newer version keep the newer one.

A newer version counts on the relays that acked it, and on those it is still being sent to while it is pending: a relay that refused it for good, or that a cancelled or removed version never reached, does not count. So an older version waiting on a newer one goes out once that one is cancelled, removed or refused for good. A relay set still to resolve only counts for the same set still to resolve, and an older version waiting on it does not look its lists up meanwhile. The relays an older version already knows are weighed without its set still to resolve: it is not sent to them while newer versions hold or are headed to them all.

This spans every `account` label, since relays do not care which local account queued a version. It holds for a version older than one already in the store too: queued after newer versions that hold all its relays, it is stored superseded and never sent. Older versions that were already delivered or failed keep their status. `publish` reopens a superseded record, and `republish` still forces one push of it, which stays superseded.

Edit a NIP-65 list twice offline, sending both versions to the same relays, and only the second version goes out once back online.

## Deletion requests

A NIP-09 deletion request (kind 5) queued with `publish` stops the pending entries of the events relays delete for it, whatever their `account`:

 - the events it names in an `e` tag, signed by its signer;
 - the gift wraps (kind 1059) it names in an `e` tag whose `p` tag is its signer, since NIP-59 leaves the deletion of a wrap to its recipient;
 - the versions of the addresses it names in an `a` tag, signed by its signer, up to its `created_at`.

Each of these entries still pending becomes `cancelled`, with `deletedBy` holding the id of the request, and leaves `watchPending()`. A push `republish` queued on any of them is dropped. Entries already delivered, failed or superseded keep their status: send the request to their relays to delete the event there.

An event queued while a deletion request of it is in the store is stored cancelled and never sent. A cancelled request no longer counts, but leaves its targets cancelled: `publish` reopens them. A deletion request never deletes another one.

Write a note and delete it offline, and the note never goes out.

## Account-scoped clearing

`account` labels the local account an entry was queued under, by its pubkey, so its queue can be dropped on logout with `clearLocalAccountData`, as the [README](../README.md#accounts) shows:

 - It need not be `event.pubkey`. An event may be queued under an account that did not sign it (republishing someone else's note), and for a gift wrap (kind 1059) `event.pubkey` is an ephemeral throwaway key. Pass the real sending account so NIP-17 DMs and other wraps can still be cleared.
 - Leaving `account` `null` leaves the entry **unattributed**: retried like any other, keyed by the bare `event.id`, but never removed by `clearLocalAccountData`.
 - `clearLocalAccountData` removes matching entries for good, delivered or not. It is safe to call while attempts are in flight (a concurrent attempt no-ops once its record is gone). Calls take effect in the order they are made, so a `publish` called before the clear is cleared with it.
 - `get`, `watch`, `republish`, `cancel` and `remove` take the same optional `account` to select which record they act on. `watchPending` and `listAll` span all accounts; filter on `QueuedPublish.account` for one.
 - `clearAllLocalData` empties the queue's store, every account and unattributed entry included.

## Authentication

A relay may ask for NIP-42 authentication before it accepts an event, as private relays (NIP-37) do. `withDostr` takes `authPolicyOf`, which gives the `AuthPolicy` of each publish from the event and the account it was queued under, as the [README](../README.md#authentication) shows.

`AuthPolicy.allow` publishes anonymously first and authenticates once a relay refuses without an identity. A `null` policy publishes as `dostr_core` does by default. Never authenticate a gift wrap as its sender: that tells the recipient's relay who wrote to them. Authenticate it as its one-time key instead, which the queue does not store. A relay that keeps asking for an identity the policy does not give is cut off for that event, see [Terminal failures](#terminal-failures).

## Connectivity

The queue only cuts a relay off while the device is online, so it has to tell a dead relay from a device without network. An attempt counts as:

 - **online** when one of the queue's relays answered while it ran, or when the online signal said so both when it started and when it ended;
 - **offline** when it was not online and the online signal said so when it started or when it ended;
 - neither otherwise.

Only online attempts count towards the dead relay cutoff. An offline attempt is retried after `initialBackoff` without growing the backoff, so everything goes out shortly after the network is back. The backoff grows with the other attempts that leave relays owed, and starts over when `publish` queues the entry again, or when `republish` or its relay set gives it a new relay.

The online signal depends on how the queue was built:

| Queue | Online signal | Pauses the periodic retries while offline |
| --- | --- | --- |
| `withDostr` or the default constructor, with `onlineSignal` | the stream you pass | yes |
| `withDostr` without `onlineSignal` | the connections of the `RelayManager` | no |
| the default constructor without `onlineSignal` | none: only the answers of relays tell | no |

While the latest value of `onlineSignal` is `false`, the periodic retries pause, and the `false -> true` edge replays everything due at once and gives the relays found unreachable, those cut off included, a fresh try.

Without `onlineSignal`, `withDostr` counts the device online once a public relay is connected, and offline once every connection to one failed or dropped. Loopback, private, link-local and shared (CGNAT) addresses, IPv4-mapped IPv6 included, and `localhost`, mDNS `.local`, `.internal` and `.home.arpa` hosts are left out, so a connected dev relay does not mask an outage. `dostr_core` closes idle connections, so having none tells nothing: this signal never pauses the periodic retries. In a process without other open connections, an unreachable relay then looks like an offline device: it is retried every tick and never cut off. Pass `onlineSignal` there too.

The default constructor without `onlineSignal` knows nothing of the network: a relay that does not answer is only cut off while other relays answer, and its backoff grows as if online.

## Device clock

The queue schedules its retries with the device clock, the only one that survives a restart. A wait that ends further ahead than any the queue sets, the longer of `initialBackoff` and `maxBackoff`, means the clock was set back. That wait is over: the entry or the relay is tried at once, rather than held back for as long as the clock went back. Whether a relay answered while an attempt ran does not depend on the clock.

## Order

Each relay gets at most `maxConcurrentPublishes` events at once, 10 by default, and the others wait their turn for that relay, due entries in the order they were queued. So a backlog piled up offline goes out in order, rather than all at once, and a slow relay holds back none of the others. There is no cap on all the relays together, which a few slow ones would fill.

An attempt sends an entry at once to its relays with a turn free. Each of the others gets it in an attempt of its own once its turn comes, unless the entry was cancelled, removed, expired or [left to a newer version](#replaceable-and-addressable-events) meanwhile, or the relay found [unreachable](#terminal-failures). A relay that failed is therefore retried after its own backoff, whatever the turns the entry still waits for. The attempts of an entry that fail before its backoff runs out grow it once. If the app closes before a turn comes, a relay never sent the event gets it as soon as the queue runs again, while those that failed wait out the backoff of the entry.

A relay that answers leaves its turn to the next entry at once. One that does not keeps it until the attempt ends, which tells whether the device was online, so that the next entries skip the relay if it is unreachable.

## `retryNow()`

Forces an immediate scan of due entries, bypassing the online check. It also tries the relays cut off whose wait is over, unless the queue knows the device is offline. Use it as an explicit override (e.g. when the user pulls to refresh).

## `republish(id, {String? account, String? relay})`

`ackedRelays` and `deliveredAt` are monotonic. `republish` never rewrites the past; it queues a one-shot push via a transient `forcedRelays` override that the next attempt consumes. Calls made before that add up: each relay gets one push. It returns `null` if no such record exists.

 - `republish(id)`: schedules an immediate push to **every** relay in the entry's `relays` list, including those that already acked. Useful when you suspect a relay dropped your event. Acks and `deliveredAt` are kept regardless of the new attempt's outcome.
 - `republish(id, relay: r)`: pushes to that relay, along with the relays the entry still owes if it is pending. If `r` is new to the entry, it joins the target list, the entry goes back to pending until `r` acks and its backoff starts over. If `r` was already there, the historical state is kept. A `relay` that is not a ws or wss url throws an `ArgumentError`.

## `cancel(id, {String? account})`

Stops the retries of a pending entry. It becomes `QueuedPublishStatus.cancelled` with a `cancelledAt` timestamp, leaves `watchPending()` and stays in `listAll()`. An unresolved relay set and a push queued by `republish` are dropped. It returns `null` if no such record exists.

 - An entry that is already delivered, failed or superseded keeps its status. Only a queued `republish` push is dropped.
 - An attempt already in flight still completes and records its acks.
 - Relays that acked keep the event. To remove it from them, publish a NIP-09 `kind:5` deletion.
 - `publish` with the same event and `account` reopens the entry. `republish` forces one push and the entry stays cancelled.
 - A [deletion request](#deletion-requests) cancels the pending entries of the events it deletes the same way.

## `remove(id, {String? account})` and `removeSettled({required DateTime settledBefore})`

`remove` drops one entry for good, settled or not, and returns it, or `null` if no such record exists. An attempt in flight still completes, but records nothing.

`removeSettled` drops the entries that settled before `settledBefore`, across all accounts: delivered, failed, superseded or cancelled before that date, as `QueuedPublish.settledAt` gives it, unless a `republish` push is still queued:

```dart
await queue.removeSettled(
  settledBefore: DateTime.now().subtract(const Duration(days: 7)),
);
```

Every entry stays in the store until removed, so the queue does the same at each tick for the entries settled more than `removeSettledAfter` ago, 30 days by default. Pass `null` to keep them until you remove them, to `republish` an old event to a relay found later for instance.

A deletion request removed this way no longer cancels the events it deletes that are queued afterwards.

## Terminal failures

Each relay of an entry accepted the event, refused it for good, or is still tried. The entry becomes `QueuedPublishStatus.failed` once every relay accepted or refused for good, with at least one refusal, and leaves `watchPending()`. `QueuedPublish.terminalErrors` holds why each relay refused for good, and the queue stops sending it the event.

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

Everything else stays retryable with backoff: other refusals, such as `rate-limited:`, `auth-required:` or `error:` (NIP-01's example is `error: could not connect to the database`), unknown prefixes and messages without a colon, the other failures of an identity (`cannotSign`, `authenticationFailed`, etc.), a connection full of requests (`connectionFull`), and the exceptions a `PublishFn` throws for it.

A relay found unreachable while online waits out its backoff before the queue tries it again, for every event owed to it: the others skip it meanwhile and take its count. So a dead relay is tried once a round rather than once per event, and a new event owed to it is cut off without trying it once that count is reached.

`republish` can still force another push. If a relay later accepts an event it refused for good, its terminal error is cleared and the entry can become `delivered`.

## Background errors

`publish`, `republish`, `cancel` and the other calls throw what the store throws. The work the queue does in the background, such as writing what an attempt did, reports its errors to `onError`, which both constructors take, and so does a stored record the queue cannot read. The record stays as last stored, and is tried again. Without `onError`, these errors are uncaught errors of the zone, which end a Dart program that does not catch them.
