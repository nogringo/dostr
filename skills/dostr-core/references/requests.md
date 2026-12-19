# Requests and publishes

## REQ on chosen relays (`RelayReqs`)

No cache, no outbox routing, no deduplication across relays.

```dart
final req = reqs.req(
  relays: {
    RelayUrl.parse('wss://relay.example.com'): [Filter(kinds: [1], authors: [pubkey], limit: 20)],
  },
  timeout: Duration(seconds: 10),
);
await for (final received in req.events) {
  print('${received.relayUrl}: ${received.event.content}');
}
final outcomes = await req.done; // Map<RelayUrl, RelayRequestOutcome>
```

- `reqs.req` returns a `RelayReq`: `events` is a `Stream<RelayReqEvent>` (`event`, `relayUrl`), `done` a `Future<Map<RelayUrl, RelayRequestOutcome>>`.
- Each `RelayRequestOutcome` has a `status` (`RelayRequestStatus`: `eose`, `closed`, `notSent`, `disconnected`, `timedOut` or `cancelled` once done), the `message` of a CLOSED, and a `failure` when `notSent`.
- `closeOnEose: false` makes it a subscription; `req.close()` or cancelling the listener sends CLOSE.
- Without `timeout`, a query ends after `defaultQueryTimeout` (10 s); a subscription has none unless given one.
- Relays are `RelayUrl`s: `RelayUrl.parse(url)` throws on a url that is not a relay's, `RelayUrl.tryParse(url)` returns null, and `urls.map(RelayUrl.tryParse).nonNulls` drops them. A `RelayUrl` is a `String`.
- `auth: AuthPolicy.never() / allow(account) / require(account)` picks the identity (NIP-42).
- Events are verified; an event two relays hold arrives twice.

## EVENT on chosen relays (`RelayPublishes`)

```dart
final signed = await signer.sign(event);
final outcomes = await publishes
    .publish(signed, relays: [RelayUrl.parse('wss://relay.example.com')])
    .done; // Map<RelayUrl, RelayPublishOutcome>
```

The event must be signed. No retry, no cache.
`publishes.publish` returns a `RelayPublish`.
Each `RelayPublishOutcome` has a `status` (`RelayPublishStatus`), `accepted`, the `message` of the relay's OK, and a `failure` when the event never reached the relay or its connection went away for good before the OK.

## Outbox model (`dostr_fetchers` + `dostr_url_set`)

```dart
final nip65 = Nip65Fetcher(reqs: reqs);
final dmRelays = DmRelaysFetcher(reqs: reqs, nip65Fetcher: nip65);
final blossomServers = BlossomServersFetcher(reqs: reqs, nip65Fetcher: nip65);
final metadata = MetadataFetcher(reqs: reqs, nip65Fetcher: nip65);

final profile = await metadata.fetch(pubkey); // also watch, lookup, fetchAll

// any filter, from the write relays of an author
final eventFetcher = EventFetcher(
  reqs: reqs,
  urlLists: fetcherUrlListWatchFn(
    nip65: nip65,
    dmRelays: dmRelays,
    blossomServers: blossomServers,
  ),
);
final fetch = eventFetcher.fetch(
  Filter(kinds: [1], authors: [alice]),
  from: UrlSet.outbox(alice),
);

// publish to own write relays and tagged pubkeys' read relays
final resolution = await resolveUrlSet(
  UrlSet.union([UrlSet.outbox(me), for (final p in tagged) UrlSet.inbox(p)]),
  fetcherUrlListFn(nip65: nip65, dmRelays: dmRelays, blossomServers: blossomServers),
);
if (resolution case UrlsResolved(:final urls)) {
  await publishes.publish(signed, relays: urls.map(RelayUrl.tryParse).nonNulls).done;
}
```

`UrlSet` leaves: `explicit`, `outbox`, `inbox`, `nip65`, `dm`, `private`, `blossom`; combinators: `union`, `fallback`, `first`. It serializes with `toMap()` / `UrlSet.fromMap()`.

Lookups end `EventFound`, `EventNotFound` (a relay answered, none holds it) or `EventUnavailable` (no relay answered).
