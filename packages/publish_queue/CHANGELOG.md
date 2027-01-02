## 0.1.4

 - A slow relay no longer sets the pace of the others. `maxConcurrentPublishes` caps the events sent to each relay at once, where it capped the attempts, each of which lasted until its slowest relay answered: with 50 events for two relays, one of which took a second to answer, the other got its last event after 4 seconds, and now gets it at once. A relay that failed is also retried after its own backoff while the event waits for its turn at a slow one.
 - The queue calls the `PublishFn` once per relay, with a list of one, where it gave it all the relays of an attempt.
 - `onError` gets the errors of `onlineSignal`, which were uncaught errors of the zone even with `onError`, and ended a Dart program.
 - Listening to `watchPending` no longer slows a long queue down. Each write sorted every pending entry again for the listener: queuing 2,000 events took 6 seconds of CPU, and now takes 60 milliseconds.

## 0.1.3

 - The relays an event was cut off from are tried again together, and even while the event is being sent to another relay. They were tried one at a time, so with a `maxBackoff` no longer than `tickInterval`, only the first was ever tried: the event never reached another one that came back.

## 0.1.2

 - The README no longer asks for `dostr_publish_queue_sembast`, which was never published and no longer exists. Its Storage section gives the `SembastPublishQueueStore` of that package to copy into an app, which loads the same stored queues.

## 0.1.1

 - A relay that `publish` or `republish` adds to an entry gets the event at once, where it waited for the attempt in flight to end: up to `publishTimeout`, 10 seconds by default, when another relay of the entry was silent. Only the relays that attempt is sending to are asked again once it ends.
 - The relays an entry already knows get the event at once while its relay set is still to resolve, where they waited for every lookup to conclude, as long as a signer needs or a list stays unavailable. The lookups are retried on a backoff of their own, at `QueuedPublish.nextResolutionAt`, and `nextAttemptAt` is only the date of the next send.
 - `republish(id, relay: r)` adds `r` to the push not sent yet, where it replaced it: of two calls in a row, the first relay never got its push.
 - An attempt that leaves none of its relays owed no longer grows the backoff of the entry, and an attempt no longer brings back the unreachable rounds of a relay that answered while it ran.

## 0.1.0

 - Initial release, moved out of `broadcast_queue_shim_for_ndk` 0.8.2 onto `dostr_core`. Stored queues keep the same format.
 - `OfflineBroadcast` is `PublishQueue`, and `OfflineBroadcast.withNdk` is `PublishQueue.withDostr`, which publishes through a `RelayManager` and takes the `relayListFn` that `withNdk` built itself, such as `fetcherUrlListFn` of `dostr_fetchers`.
 - `broadcast` is `publish`, `rebroadcast` is `republish`, `QueuedBroadcast` is `QueuedPublish`, `BroadcastStatus` is `QueuedPublishStatus`, and `BroadcastFn` is `PublishFn`, passed as `publishFn`.
 - `PublishQueue` takes a `PublishQueueStore` as `store`, where it took a sembast `db` and `storeName`, and no longer depends on sembast. `SembastPublishQueueStore` of `dostr_publish_queue_sembast` keeps the queue in sembast in the same format, and `MemoryPublishQueueStore` keeps it in memory.
 - A `PublishQueueStore` keeps maps of JSON-compatible values under string keys, which the queue reads and writes itself. `QueuedPublish` has no public constructor, `copyWith`, `toMap` or `fromMap`.
 - The queue reads its store once, one record at a time from the stream `PublishQueueStore.readAll` gives, then keeps in memory the records it still sends and a summary of the others, which it reads again with `PublishQueueStore.read` when it needs them.
 - A stored record the queue cannot read is reported to `onError` as a `FormatException` and skipped, where it made every call fail. It stays in the store, and `remove`, `clearLocalAccountData` and `clearAllLocalData` still delete it.
 - `pubkey` is `account` throughout the API. Stored records keep their `pubkey` field.
 - `maxInaccessibleAttemptsPerRelay` is `maxUnreachableRounds`, and `inaccessibleAttempts` is `QueuedPublish.unreachableRounds`. Stored records keep their `inaccessibleAttempts` field.
 - `PublishFn` takes the relays as `RelayUrl`s and the `account` the event was queued under, and returns the `RelayPublishOutcome` of each relay. `perAttemptTimeout` is `publishTimeout` on `withDostr`.
 - `withDostr` takes `authPolicyOf`, the NIP-42 `AuthPolicy` of each publish.
 - `QueuedPublish` holds its relays as `RelayUrl`s, normalized by `RelayUrl.tryParse`, and drops urls that are not ws or wss urls.
 - `UrlSet` comes from `dostr_url_set`, which is no longer re-exported.
 - `publish` throws an `ArgumentError` on an unsigned event, an ephemeral event and an event past its NIP-40 expiration.
 - An event that expires while queued is no longer sent: the relays that did not accept it refuse it for good with an `expired:` error, and a push queued by `republish` is dropped.
 - An event too long for a relay, a `mute:` refusal and a relay the `RelayManager` blocks are refused for good. An `error:` refusal is retried.
 - An attempt counts as online when one of the queue's relays answered while it ran, or when `onlineSignal` said so when it started and when it ended. Without `onlineSignal`, a relay that does not answer is only cut off while other relays answer.
 - An attempt made offline is retried after `initialBackoff` without growing the backoff. `QueuedPublish.onlineFailures` drives the backoff, and starts over when `publish` queues the entry again or `republish` gives it a new relay.
 - A relay found unreachable while online is tried once a round for every event owed to it: the other events skip it until its backoff runs out and take its count. The `false -> true` edge of `onlineSignal` gives these relays a fresh try.
 - A relay cut off for staying unreachable is tried again every `maxBackoff` on one of the entries that cut it off, unless the device is known offline, and right away when it comes back online or the queue starts. Once it answers, for any event, the entries that cut it off retry it, after a restart too.
 - `publish` called again for an entry gives the relays it cut off a fresh start, where they stayed cut off.
 - A relay that keeps asking for an identity the auth policy does not give (`RelayFailureKind.identityNotAllowed`) is cut off for the event after `maxUnreachableRounds` attempts in a row, counted by `QueuedPublish.identityRefusals`, and tried again on it every `maxBackoff`. Such an answer shows the relay is reachable.
 - An older version of a replaceable or addressable event waits while newer versions hold, or are headed to, every relay it owes, and is superseded only once they hold them all. It goes out if they do not reach one, cancelled, removed or refused for good. `publish` reopens a superseded record.
 - A NIP-09 deletion request cancels the pending records of the events relays delete for it, gift wraps addressed to its signer included, and an event queued while a deletion request of it is in the store is stored cancelled. `QueuedPublish.deletedBy` names the request.
 - `publish` and `republish` made while an attempt is in flight are no longer undone by it: the acks it records are kept, and the push they ask for follows it. Calls take effect in the order they are made, so a `publish` called before `clearLocalAccountData` is cleared with it.
 - `remove` drops one record, and `removeSettled` the records settled before a date, as `QueuedPublish.settledAt` gives it. `removeSettledAfter`, 30 days by default, removes them at each tick once settled that long, and `null` keeps them. `QueuedPublish.supersededAt` tells when a record was superseded.
 - `republish(id, relay: r)` on a pending entry also retries the relays it still owes, instead of putting them off by a longer backoff.
 - The lists and maps of `QueuedPublish` cannot be changed.
 - `clearLocalAccountData` and `clearAllLocalData` throw a `StateError` once the queue is disposed, as the other calls that change it do.
 - `onError` gets the errors of the work the queue does in the background, such as a write the store refuses.
 - The backoff is drawn evenly between `initialBackoff` and its exponential cap, where most draws used to land on `initialBackoff`.
 - A device clock set back no longer holds back an entry, a relay found unreachable or a relay cut off: a wait that ends further ahead than the longer of `initialBackoff` and `maxBackoff` is over. Whether a relay answered while an attempt ran no longer depends on the clock.
 - `maxConcurrentPublishes`, 10 by default, caps the publishes at once. Due entries take their turn in the order they were queued.
 - Without `onlineSignal`, `withDostr` reads the network from the connections of the `RelayManager` and never pauses the periodic retries, since `dostr_core` closes idle connections.
 - That connectivity also leaves out shared (CGNAT) addresses, `0.0.0.0`, IPv4-mapped IPv6 addresses of local hosts, and `.localhost`, `.internal` and `.home.arpa` hosts.
 - `dispose` abandons an attempt still waiting on the relays, and waits for the scans of due entries and the writes to the store before the database can be closed. It ends the streams of `watch` and `watchPending`.
 - `listAll` and `watchPending` give the records in the order they were queued.
