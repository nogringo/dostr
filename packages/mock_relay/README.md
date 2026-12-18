# dostr_mock_relay

A [NIP-01](https://github.com/nostr-protocol/nips/blob/master/01.md), [NIP-42](https://github.com/nostr-protocol/nips/blob/master/42.md) and [NIP-77](https://github.com/nostr-protocol/nips/blob/master/77.md) relay on a local port, with a [NIP-46](https://github.com/nostr-protocol/nips/blob/master/46.md) remote signer behind it, for the tests of Nostr clients.

```yaml
dev_dependencies:
  dostr_mock_relay: ^0.1.0
```

```dart
import 'package:dostr_mock_relay/dostr_mock_relay.dart';

final relay = MockRelay(requireAuthForRequests: true);
await relay.start(events: [note]);

// connect to relay.url, then look at what reached the relay
print(relay.received('REQ'));
print(relay.connectionsAuthenticatedAs(pubkey));

await relay.stop();
```

It stores the events it accepts by the NIP-01 rules: ephemeral ones are only delivered, and a replaceable or addressable event replaces the older version, or is refused when the stored one is newer.
A kind 5 deletes the events of its author that its `e` and `a` tags name, and the gift wraps addressed to it (NIP-59).
While it is stored, the relay refuses them when they are sent again.
It refuses an event past its `expiration` (NIP-40), and once a stored one expires, no longer serves it, nor refuses an older version of it or what it deleted.
A REQ gets the newest events first, and the lower id first among those of one `created_at`, which is what its `limit` keeps.
Every socket gets its own AUTH challenge.
A NEG-OPEN reconciles against the stored events its filter matches.

It refuses an EVENT or an AUTH whose id is not the hash of its payload, or whose signature is not its author's, as a relay does.
It also refuses an AUTH whose `created_at` is more than ten minutes from now, or whose `relay` tag is not its `url` once normalized as `RelayUrl.tryParse` does.
A message it cannot read, such as a REQ without an id or without a filter, or a binary frame, gets a NOTICE.
Pass `verifySignature` to replace the BIP-340 check, for tests that sign with a fake signature.
The events a test gives it, through `start`, `publish` or `events`, are stored as they are, so it can serve a forged one.
`start` and `publish` leave out one that is already stored or that expired.

`url` is known before `start`, and stays the same across a `stop` and a new `start`, so a test can point a client at a relay that is not up yet or restart it.
Its port is one nothing listens on when it is picked, below those an OS gives on its own.
Pass `port` to pick it.
`start` throws when that port is taken: it never moves to another one.

The flags of `MockRelay` make it refuse or leave unanswered what a real relay may: REQs, EVENTs and NEG-OPENs before AUTH, with the challenge sent on connect or with the refusal, every EVENT, REQs past a number per socket (`maxSubscriptions`, like strfry), messages past a number of bytes (`maxMessageLength`, by closing the socket with a 1009), both of which its NIP-11 document publishes, or AUTH, REQ and EVENT answers, the OK of an EVENT it already has included.
`start` can also hold every message or handshake for a while.
`onMessage` and `onEvent` let a test answer in place of the relay, and `publish` and `sendToAll` push from the relay side.

`MockRemoteSigner` answers the NIP-46 requests that reach the relays it is given.
It does so under a fixed signer key, for a user with another fixed key, so a client that takes one for the other fails.
It ignores a request it cannot decrypt.
It leaves `onEvent` to the test.
