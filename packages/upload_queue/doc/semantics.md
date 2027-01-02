# Semantics

The exact rules of `UploadQueue`, call by call. The [README](../README.md) covers install, setup and the common uses.

## Storage

The queue reads its `UploadQueueStore` once, on its first use, one record at a time, so a store on disk never holds them all in memory. It keeps in memory the records it still sends, and a summary of the others, a few hundred bytes each. It reads one of those again with `read` when it needs it: for `get`, `watch`, `reupload` or `remove`. `listAll` reads them all with `readAll`.

Each write is one `put` or `delete` that completes once the change is durable, and the queue applies it in memory only then, so a failed write changes nothing. A store therefore serves one queue at a time, as the [README](../README.md#storage) warns. `dispose` waits for the writes in progress, so the database can be closed after it, and ends the streams of `watch` and `watchPending`.

A stored record the queue cannot read, such as one a newer version of this package wrote, is reported to [`onError`](#background-errors) as a `FormatException` and skipped. It stays in the store, and `remove`, `clearLocalAccountData` and `clearAllLocalData` still delete it.

## `upload(sha256, serverSet:, contentType:, account:)`

Persists a record for the blob `sha256` and schedules an immediate attempt to every server `serverSet` resolves to (see [Server sets](#server-sets)). The blob must already be in the `BlossomCache` under `sha256`, or `upload` throws a `StateError`. `sha256` is lowercase hex, as the queue sends it: the queue never hashes, and throws an `ArgumentError` on anything else. Without `contentType`, the record takes the type the cache holds for the blob. Server urls are normalized as `BlossomServerUrl.tryParse` does, and those that are not http or https urls are dropped. `upload` never waits on the network.

Records are keyed by the pair `(sha256, account)`. If a record with the same pair already exists, the server lists are merged: `deliveredAt` is kept if every server in the merged list has already accepted or refused the blob, otherwise the record goes back to pending so the missing servers get it. A server set still to look up always sends it back to pending, until the set resolves. Either way the record is due at once, and so is the lookup of a new set. A server that refused the blob for good stays refused: [`reupload`](#reuploadsha256-string-account-string-server) tries it again. A server the queue [cut off itself](#giving-up) is tried again, and the count toward `giveUpAfter` starts over. The same blob queued under a different `account` is a separate record.

An attempt in flight does not hold the servers added meanwhile up: they get the blob at once, in an attempt of their own. Only the servers it is still sending to wait for it to end, and are tried again right after if the record still owes them the blob. `reupload` works the same way. With `mirrorMinSize`, a server added waits for the upload in flight, to [mirror](#mirroring) the blob from there.

## `enqueue(sha256, serverSet:, contentType:, account:)`

Same as `upload`, without the immediate attempt. The record is due at once, so the next periodic tick, `retryNow()` or `sync()` sends it. Without `start()`, only `retryNow()` and `sync()` do: see [Sending on demand](../README.md#sending-on-demand).

## Server sets

The [README](../README.md#server-sets) lists the forms of `UrlSet`. Only Blossom leaves are accepted: a relay leaf such as `UrlSet.dm` throws an `ArgumentError`, and so does a set that needs no lookup and holds no server.

The lookups go through the `serverListFn` you pass, usually `fetcherUrlListFn` of [`dostr_fetchers`](https://pub.dev/packages/dostr_fetchers), which reads the lists from the account's write relays and a few indexers, with its cache. Without a `serverListFn`, a set that needs a lookup throws a `StateError`.

The set is persisted with the record, which stays `pending` with a non-null `pendingServerSet`, its blob pinned, and an empty `servers` list if it is new. The worker resolves it once the record is due and, **the first time every lookup concludes**, freezes the result into `servers` and clears `pendingServerSet`. Later retries push to those frozen servers and never look the lists up again: use `reupload(sha256, server: ...)` to add a server afterwards. A set that needs no lookup is resolved at enqueue time.

If any lookup the result depends on is unavailable, nothing is frozen: the record records `resolutionError`, increments `resolutionAttempts` and looks it up again with backoff, at `nextResolutionAt`. This matters for `fallback`: an offline lookup never falls through to the next set, so going offline cannot lock a record onto its default servers. A set that resolves to no server, on a record that knows none, is retried the same way, with `resolutionError: 'server set resolved to no server'`, since the account may publish its list later.

The servers the record already knows, from an earlier `upload` or a `reupload`, do not wait for the lookups: they get the blob at once, and are retried at `nextAttemptAt` with a backoff of their own. The record stays `pending` until its set resolves, even once they all answered. The servers the set adds then get the blob at once, and the backoff of the record starts over.

The queue never times a lookup out as a whole: bound the network part in the fetchers. `dispose` does not wait for such a lookup: the resolution is abandoned without writing and starts over on the next run.

## Account binding

`account` binds a record to the local account of that pubkey:

 - Every attempt is signed by `accounts.getAccount(account)`, whoever is logged in. A retry firing hours later still uploads under the account that queued it.
 - While that account is missing or cannot sign (logged out, or read-only), the record waits untouched rather than counting a failed attempt.
 - One signature covers up to 32 blobs of the account with the same servers, so such records attempted together, or queued while the signer is being asked, ask it once: see [Requests](#requests).
 - When its signer turns the signature down (`SignerRequestRejectedException`), or the app cancels the request (`SignerRequestCancelledException`), the record [settles](#giving-up) rather than asking again, and so does every other record that signature covers. A signer that fails otherwise, such as a bunker out of reach, is retried with backoff.
 - A signature that comes back under another pubkey fails the attempt: the blob is never sent under the wrong identity.
 - `clearLocalAccountData(account: ...)` removes its records on logout.
 - `get`, `watch`, `reupload`, `remove` and `sync` take the same optional `account`. `watchPending` and `listAll` span all accounts: filter on `QueuedUpload.account` for one.

A record queued under no account is signed by a key `signerFactory` makes for each attempt. Queuing under an account without `accounts`, or under none without `signerFactory`, throws a `StateError`.

## `retryNow()`

Forces an immediate scan of due records, bypassing the online signal. Use it as an explicit override (e.g. when the user pulls to refresh). Records waiting out their backoff are left for later: use `sync()` to attempt them too.

## `sync({String? account, Duration? timeout})`

Attempts every pending record once, plus those awaiting a `reupload`, ignoring both the backoff, that of the [unreachable servers](#unreachable-servers) and of those that [denied a blob](#backoff) included, and the online signal. Unlike `retryNow()`, it completes only when every attempt has finished, and returns a `SyncReport`:

 - `delivered`: every server accepted the blob.
 - `failed`: attempted, but at least one server still owes an answer. See `lastErrors`, or `resolutionError` while a server set is unresolved.
 - `rejected`: settled, but at least one server refused the blob for good, or the queue [gave up](#giving-up) on it. See `rejectedServers`.
 - `skipped`: not attempted, because the record's account cannot sign right now.

The attempts take their [turn](#requests) for each server within `maxConcurrentUploads`, in the order the records were queued. A record whose signer has not answered lets the others go first. An attempt or a lookup already in flight is awaited, not duplicated, while the servers it leaves out get the blob in an attempt of their own. A record whose [server set](#server-sets) is still to resolve is sent to the servers it knows, and to the others once the set gives them. Pass `account` to sync the records of one account only.

Neither a signature nor a [server set](#server-sets) lookup has a timeout, so a remote signer that never answers holds `sync` back. Pass `timeout` to return once it passes: the records whose attempt has not finished by then are in `unfinished`, and their attempts go on in the background, or end with `dispose`.

## `reupload(sha256, {String? account, String? server})`

`ackedServers` is monotonic. `reupload` never rewrites the past; it lists the servers to push to in `forcedServers`. Each stays there until it accepts or refuses the blob, and is retried with backoff meanwhile like any server owed an answer, its failure in `lastErrors`. A refusal moves it to `rejectedServers`, its ack kept, so the record settles as `rejected`. It returns `null` if no such record exists, and throws a `StateError` if the blob is no longer in the cache, which may evict it once the record settled.

 - `reupload(sha256)`: schedules an immediate push to **every** server in the record's `servers` list, including those that already accepted it. Useful when you suspect a server dropped your blob. Acks and `deliveredAt` are kept regardless of the new attempt's outcome.
 - `reupload(sha256, server: s)`: pushes to that server, along with the servers the record still owes if it is pending and those an earlier `reupload` still pushes to. If `s` is new to the record, it joins the target list and the record goes back to pending until `s` answers. If `s` was already there, the historical state is kept. A `server` that is not an http or https url throws an `ArgumentError`.

Both forms clear the refusals of the servers they push to, so a server that refused the blob is tried again, and the record is pending until it answers. Both reset the [backoff](#backoff).

## Removing records

A settled record, `delivered` or `rejected`, is removed `removeSettledAfter` after its `deliveredAt`, 30 days by default, at a periodic tick, unless a `reupload` push still owes an answer. Pass `removeSettledAfter: null` to keep the records until you remove them, for a `reupload` months later for instance. A record queued again after its removal starts over, and sends the blob to every server again.

 - `removeSettled(settledBefore: ...)` deletes the records settled before that date, as the ticks do. An app that never calls `start()` calls it itself.
 - `remove(sha256, account: ...)` deletes that one record, settled or not, and returns it, or `null` if there is none. The attempts in flight are aborted, and the record stays gone.
 - `clearLocalAccountData(account: ...)` deletes every record queued under that account, settled or not. Other accounts and records without an account are untouched.
 - `clearAllLocalData()` deletes every record.

The blobs stay in the cache either way: only the queue's pins are released.

## Pin ownership

The queue pins the blob in the `BlossomCache` while it still sends it: while a record is pending, or while a server `reupload` pushes to has not answered. It releases the pin once the record settles, `delivered` or `rejected`, and the push is over. It pins under its own holder, `pinHolder` (`dostr_upload_queue` by default), followed by `:` and the account for a record queued under one, so each record owns exactly one pin. **It never touches pins held by anyone else**: pin the blob yourself, before or after `upload()`, and your pin survives delivery. Keep `pinHolder` stable across restarts, and give each queue sharing a cache its own.

A blob deleted from the cache while still pending fails its next attempt with `lastErrors[server] = 'blob bytes missing from cache'`, and no request is sent. The record stays in the store and is retried with backoff, in case the blob comes back, but these attempts count toward [`giveUpAfter`](#giving-up) whatever the network, since no network brings the blob back. So do those where the cache holds the blob but fails to read it, such as when the system purged its file, or gives more or fewer bytes than its descriptor says, such as when the file was truncated: the request is aborted, `lastErrors[server]` is `'blob bytes unreadable in cache: '` followed by the cache's error or the mismatch, and the server is not taken for [unreachable](#unreachable-servers). To clear the cache, call `BlossomCache.deleteUnpinned`, which keeps the blobs the queue pins: `BlossomCache.clearAllLocalData` removes them too.

## Refusals

A server answering 413 (too large) or 415 (type not accepted) would give the same answer on every attempt, so the queue stops sending it the blob. The server moves to `QueuedUpload.rejectedServers`, with the `X-Reason` it gave if any. So does a server answering a 2xx whose blob descriptor names another sha256: it altered the blob before storing it, so the URL of the blob sent would not serve it. So does a server answering 409 to `PUT /<sha256>` (BUD-13): the bytes the cache holds do not hash to the sha256, and would not at the next attempt either. A 2xx without a descriptor is an ack. Every other failure stays retryable, 401, 402 and 403 included: the account or the server's terms may change. An answer that [denies the blob](#backoff) is retried less and less often.

Once every server has accepted or refused, the record is settled. With at least one refusal its status is `rejected` rather than `delivered`: `deliveredAt` is set, the pin released, the record leaves `watchPending()`, and `sync()` reports it in `rejected`.

Blobs of at least `checkUploadMinSize` bytes (1 MiB by default) are first checked with BUD-06 (`HEAD /upload`), so a server that would refuse one never receives its bytes. A server may also cut the connection on an oversized upload rather than answer it, and only the check catches that. A check answered with 401, 402 or 403 holds back the upload to that server for this attempt, since the upload would get the same answer: the server stays owed, with that answer in `lastErrors`, and is checked again at the next attempt. A server that [denies an upload](#backoff), with one of these or another error such as a 400 or a 500, is checked too before it is sent that blob again, even after a restart, or another blob of that account, whatever its size, until it takes one, so that a small blob is not sent again for the same answer either. Some servers answer 400 to an upload they refuse, and give the right code to the check only. The check is a hint: a server without BUD-06, a check that fails, or one without an answer within `checkUploadTimeout` (30 s by default, then aborted) lets the upload go ahead. A server without it that denies a blob thus gets the whole blob each time, so it is sent it again [less and less often](#backoff), up to 12 hours apart. The check carries the same authorization as the upload, so it costs no extra signature.

## Giving up

The queue also stops sending a blob on its own. It then lists each server the record still owes an answer, those a `reupload` push still owes included, in `rejectedServers`, after a prefix that tells it from a refusal of the server:

 - `signer-refused:` when the signer of the record's account turns the signature down (`SignerRequestRejectedException`) or the app cancels the request (`SignerRequestCancelledException`), followed by the exception. A refusal that comes back after `enqueue` or `reupload` made the record due again leaves it pending, its error in `lastErrors`.
 - `gave-up:` when an attempt known to run online leaves a server owed `giveUpAfter` after the first one that did, and at least 11 others did too, followed by the server's last error. `giveUpAfter` is 7 days by default. `QueuedUpload.failingSince` holds when that first attempt started, and `QueuedUpload.failingAttempts` how many there were. `giveUpAfter` also runs while the app is closed or the device offline, so the 12 attempts keep a record that failed once from being given up at the next failure, weeks later. An attempt counts as online as [Backoff](#backoff) says, and one the queue cannot tell never counts: a device without `onlineSignal` whose only server is down never gives up. An attempt that finds the blob missing from the cache, or unreadable in it, counts whatever the network. So does one that only skips [unreachable servers](#unreachable-servers), unless the device is known to be offline: with many blobs queued for a dead server, the last ones would otherwise never count. Skipping a server that answered 429 does not count, since it may take the blob in its turn, nor does skipping one that [denied the blob](#backoff), whose denial counted already.

The record settles as `rejected`, and the queue releases its pin, so that the cache may evict the blob. `QueuedUpload.rejectionCauses` tells these servers from those that refused the blob: `RejectionCause.signer`, `RejectionCause.gaveUp` and `RejectionCause.server`. `upload` and `enqueue` try those servers again, `reupload` too, as for any refusal, and each of them starts the count toward `giveUpAfter` over. Pass `giveUpAfter: null` to keep sending forever. While its server set is still to resolve, a record is never given up. A signer that turns the signature down then only cuts off the servers it was asked for: the record stays pending, and the signer is asked again for the servers the set gives.

## Requests

The queue talks to Blossom servers itself, over `package:http`. Each attempt:

1. Signs one kind 24242 event (BUD-11): `t` set to `upload`, one `x` tag per blob it covers, an `expiration` 24 hours ahead, and one `server` tag per domain of their servers, so the token is only valid for these blobs on these servers. It travels in `Authorization: Nostr <token>`, base64url without padding. For a record queued under an account, the event covers its blob and those of the other records of the account with the same `servers` that no event covers yet, the records due first, up to 32 blobs, which keeps the header around 4 KB. Every server reads the whole event, and a sha256 is all it takes to fetch a blob from a server that asks for no authorization, so a record with other servers never shares it: no server learns of a blob it does not get, nor of the servers that hold it. The attempts of those records reuse it for 12 hours, as long as it covers their servers, which leaves it 12 hours to run, and those that start while it is being signed wait for it. So do the other records of the account with the same servers, for up to a minute, unless it covers 32 blobs already: once the signer answers, they share the next event rather than ask for one each. A record queued under none gets a new throwaway key each attempt, for its blob alone.
2. Asks each target the queue has not asked yet while it runs which endpoints it takes, with `OPTIONS /<sha256>` and no authorization (BUD-01). A server listing `PUT` in both its `Allow` and `Access-Control-Allow-Methods` headers takes uploads at `PUT /<sha256>`, and one listing `POST` in both takes [mirror](#mirroring) requests there (BUD-13). A server lacking either header keeps `PUT /upload`, as does any server in a browser, which hides those headers unless the server exposes them. A server that answers 429 or a 5xx other than 501, or nothing within `checkUploadTimeout`, is asked again at the next attempt.
3. For a blob of at least `checkUploadMinSize` bytes, sends `HEAD /upload` to each target with `X-SHA-256`, `X-Content-Length` and `X-Content-Type` (BUD-06), at the same time as step 2.
4. Sends the blob to the targets that did not refuse or deny it, with `X-SHA-256` and `Content-Type`: at `PUT /<sha256>` (BUD-13) to those that take it, at `PUT /upload` (BUD-02) to the others. A path upload answered 404, 405 or 501 gives way to `PUT /upload` in the same attempt, and the server gets `PUT /upload` while the queue runs. A 2xx is an ack, unless its blob descriptor names another sha256. With `mirrorMinSize`, a large blob goes up to one target at most, and the others are asked to [mirror](#mirroring) it.

With a remote signer, that is one prompt per batch of up to 32 records of an account with the same servers every 12 hours at most, however many servers they reach and however many retries they take, a batch being the records queued before the signer is asked, plus one when `enqueue` or `reupload` adds a server their event does not cover. A server answering 401 to an event covering several blobs either refuses the account or reads only one of its `x` tags. To tell, the next attempt of one of these records gets an event covering its blob alone. If the server takes the blob, each record with that server gets an event of its own. If it answers 401 again, they all go on sharing theirs, so a server that refuses the account costs one signature more, not one per blob. What the server answered holds for 12 hours. Each target goes through steps 2 to 4 on its own, and each answer is saved as soon as it comes back, so a slow or silent server holds back neither the uploads to the others nor their acks.

Each server goes through these steps for `maxConcurrentUploads` blobs at once, 4 by default, and the others wait their turn for that server, in the order they were queued. There is no cap on all the servers together, which a few slow ones would fill: that many blobs at most go to each server with a blob owed, each read from the cache on its own. An attempt goes on until each of its servers had its turn. When it has nothing left to wait for but turns, or a signature made again, and a server failed or is [unreachable](#unreachable-servers), that is recorded at once as an attempt of its own, so that server is retried after its own backoff, whatever the blobs still waiting for a slow one. While the blob is still being sent to another, which may take hours, it is recorded `initialBackoff` after the first failure: the servers that fail together count as one attempt, and an answer of the others meanwhile tells that the device is online. If the app closes before a turn comes, that server gets the blob as soon as the queue runs again, while those that failed meanwhile wait out the backoff of the record.

An event that has less than 3 hours left to run when the turn of its blob comes, as behind a long backlog, is signed again first, so that no server gets a blob with an expired one. The signer is asked once for all the servers still waiting, and the new event covers other records as the first one did. The blob leaves its turn to the next one meanwhile, then goes before those the server was not asked about yet. A signature that fails or is turned down then counts for every server the attempt has not sent the blob to, as the first one does.

The signature has no timeout: a remote signer may wait for its user to approve. It takes no turn meanwhile, so the other records go ahead, save those that wait to share the next event. These ask for it after a minute without an answer, since a remote signer whose answer got lost never gives it. Nor has the upload as a whole: a slow link, such as Tor, may take hours to send a large blob, and any deadline would assume a minimum speed nobody knows. An upload is aborted instead once `stallTimeout` (5 minutes by default) passes without the HTTP client taking a byte of the blob or the server answering, as on a connection the network dropped without closing it. The client is given the blob 64 KB at a time at most, even by a cache that reads it whole, so a slow upload keeps making progress. The error is `no progress for 300s`, and the attempt is retried with backoff. In a browser, `package:http` takes the whole blob before sending it, so a slow upload would look stalled: `defaultStallTimeout` is null there. An upload also ends when the network fails it, when the device [goes offline](#connectivity), or when `remove`, a `clear*` method or `dispose` aborts it. `dispose` does not wait for a pending signature either. An attempt it aborts does not count: the answers it got are kept, and the record stays due for the next launch.

## Mirroring

Pass `mirrorMinSize` so that a blob of at least that many bytes leaves the device once. An attempt then sends it to the servers the record owes in this way:

1. The servers that accepted the blob already are its sources, but those a `reupload` pushes to. Without one, the attempt uploads the blob to the first server it owes that is ready for it, its `OPTIONS` and BUD-06 check done, which becomes the source once it accepts it, at the url of its blob descriptor, or at `<server>/<sha256>` (BUD-01). If that upload fails, the attempt uploads the blob to the other servers too.
2. Every other server is asked to fetch the blob from the sources: `POST /<sha256>` with one source url per line (BUD-13), or, for a server without it, `PUT /mirror` with the first source (BUD-04). A server lacks `POST /<sha256>` when its `OPTIONS` lists no `POST` (see [Requests](#requests)), and lacks an endpoint when it answers 404, 405 or 501 to it: it is not asked with that endpoint again while the queue runs.
3. A mirror that succeeds is an ack, and one refused for good (413, 415, or another blob stored) a [refusal](#refusals), as for an upload. Any other answer, a server without either endpoint, or no answer within `stallTimeout`, gives way to an upload to that server in the same attempt.

A server added while an attempt uploads the blob to another waits for that upload, then mirrors the blob from there, or gets the upload if it failed. It waits neither for an attempt whose signer has not answered or whose [turn](#requests) has not come, nor once a server holds the blob. Waiting for an upload to mirror the blob from takes no turn, so the server gets other blobs meanwhile, and that mirror then goes before the blobs it was not asked about yet.

The mirror requests carry the attempt's authorization: BUD-13 and BUD-04 take the same `upload` token. A source must be reachable from the server, so one on a private network serves no other. Without `mirrorMinSize`, the default, each server gets the blob from the device.

## Progress

`watchProgress(sha256, account:)` emits the `UploadProgress` of the attempts in flight for the record: the blob's `size`, and for each server they send it to, the bytes the HTTP client took so far. It emits at once when listened to, then each time the client takes a chunk, of 64 KB at most, and null while no attempt sends the blob. A server asked to mirror the blob stays at 0, as does one whose turn has not come yet. It counts what the client took, not what the server received: in a browser, `package:http` takes the whole blob at once. The progress is kept in memory only, starts over once no attempt sends the blob, and its stream ends with `dispose`.

## Transport

Pass an `httpClient` to choose the transport, for instance one with a proxy or custom certificates. It stays yours to close. A client the queue opened itself is closed by `dispose`.

## Connectivity

While the latest value of `onlineSignal` is `false`, the periodic retries pause, and the `false -> true` edge replays everything due at once. `retryNow()` and `sync()` run regardless of it. Without `onlineSignal`, the queue assumes it is online and the periodic retries always run.

The `true -> false` edge aborts the requests in flight, since their connections went with the network. Their servers get `aborted: the device went offline` in `lastErrors`, and their attempts count as offline: see [Backoff](#backoff). A signature still pending is kept, and so are the requests an attempt sends after the edge.

## Backoff

A record whose attempt leaves a server owed is tried again after a backoff drawn between `initialBackoff` and an exponential cap, at most `maxBackoff`. It grows with `QueuedUpload.onlineFailures`, the attempts in a row that left a server owed. `enqueue`, `reupload` and a server set that gives the record new servers reset it, and an attempt the queue knows ran offline leaves it unchanged: that record is tried again after `initialBackoff`.

A server denies a blob when it takes it whole only to answer with an error, other than a [refusal for good](#refusals) or a 429, 502, 503 or 504, which are about the [server](#unreachable-servers): a 401, 402 or 403, but also a 400, 404, 500 or 507. It has a longer cap, `maxDeniedBackoff`, 12 hours by default, since each try costs an upload. That backoff grows with `QueuedUpload.denials`, the times that server denied the blob, and starts at `initialBackoff`, so a 500 that lasts a few minutes is retried within minutes, even from a server that was down for days before. `QueuedUpload.deniedUntil` holds when each of these servers may be sent the blob again, across restarts, and the attempts leave it out until then, a `reupload` push included. The other servers of the record keep to `maxBackoff`, and so does a server that answers 401, 402 or 403 to the BUD-06 check, which costs no upload. `sync()` sends the blob to them all the same, and `upload`, `enqueue` and `reupload` of that blob end their wait: call one of them once the user has paid, for instance, rather than let the blobs wait.

An attempt counts as offline when no server answered while it ran and `onlineSignal` said `false` when it started or when it ended, or when going offline aborted one of its requests. It counts as online when a server answered while it ran, for any record, or when `onlineSignal` said `true` both when it started and when it ended.

## Unreachable servers

A server found unreachable while online, without an answer or with a 502, 503 or 504, waits out a backoff of its own, whatever the record: the other records owed to it skip it meanwhile, with its error in `lastErrors`. So a dead server is tried once a round, not once per record. A server answering 429 (too many requests) waits the same way. When the answer carries a `Retry-After`, in seconds or as an HTTP date, the server waits that long instead, up to `maxBackoff`. Without `onlineSignal`, a server counts as unreachable only while other servers answer, so an outage of the device is not blamed on the servers. Any other answer, a 500 included, ends the server's wait.

A record waiting its [turn](#requests) for a server checks again once it comes, so it skips one another record found unreachable meanwhile.

The `false -> true` edge of `onlineSignal` and `sync()` end every wait. A server `reupload` pushes to is sent the blob even while it waits.

## Device clock

The queue schedules its retries with the device clock, the only one that survives a restart. A wait that ends further ahead than any the queue sets, the longer of `initialBackoff` and `maxBackoff`, or `maxDeniedBackoff` for a server that [denied the blob](#backoff), means the clock was set back. That wait is over: the record is tried at once, rather than held back for as long as the clock went back.

`giveUpAfter` counts with the device clock too. A clock set back past `failingSince` starts the count over, that of the attempts included, and a clock set forward ends it sooner.

## Background errors

`upload`, `reupload`, `remove` and the other calls throw what the store throws. The work the queue does in the background, such as writing what an attempt did, reports its errors to `onError`, and so does a stored record the queue cannot read. The record stays as last stored, and is tried again. Without `onError`, these errors are uncaught errors of the zone, which end a Dart program that does not catch them.
