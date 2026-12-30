# Setup

## Install

```bash
dart pub add dostr_core dostr_bip340
# outbox model
dart pub add dostr_fetchers dostr_url_set
```

`dostr_core` has no signing or verification code: it takes any `EventVerifier`, and `dostr_bip340` gives a pure Dart one (`Bip340EventVerifier`). `RustEventVerifier` from `dostr_rust_verifier` is faster on native platforms but needs the Rust toolchain. On the web, `WebEventVerifier` from `dostr_noble` is faster.

## Minimum init

```dart
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_core/dostr_core.dart';

final relays = RelayManager(
  nostrTransportFactory: webSocketTransportFactory(),
);
final reqs = RelayReqs(relayManager: relays, eventVerifier: Bip340EventVerifier());
final publishes = RelayPublishes(relayManager: relays);
```

Keep one `RelayManager` per app: it owns the connections.

## RelayManager options

| Parameter | Default | Purpose |
|-----------|---------|---------|
| `nostrTransportFactory` | required | Opens the sockets. `webSocketTransportFactory(compressionEnabled: false)` saves memory on native |
| `accounts` | null | `AuthAccounts` of the app, see [accounts.md](accounts.md). A connection bound to one of its pubkeys signs its AUTH with that account |
| `authHandler` | null | Asked before a pubkey is revealed to a relay (NIP-42). Without it, `AuthPolicy.allow` and `require` authenticate wherever a relay asks |
| `allowReconnect` | true | Reconnect dropped connections with backoff |
| `reconnectMaximumDelay` | 4 s | Caps the doubling reconnect wait |
| `reconnectGiveUpAfter` | 1 h | Ends the requests of a connection that did not come back; null keeps trying |
| `unreachableRelayRetryAfter` | 1 min | How long a REQ leaves alone a relay it could not reach; `Duration.zero` tries every time |
| `anonymousIdleTimeout` | 1 min | Close an unused anonymous connection; null keeps it |
| `authenticatedIdleTimeout` | 5 min | Same for a connection bound to an identity |
| `subscriptionLimit` | null | `(url) => int?`, REQs per socket, e.g. NIP-11 `max_subscriptions`; 20 when unknown |
| `messageLengthLimit` | null | `(url) => int?`, max bytes per message, e.g. NIP-11 `max_message_length` |
| `onMessageLengthLearned` | null | Called when a relay closes with 1009; store it and answer `messageLengthLimit` after a restart |

NIP-11 documents come from `dostr_nip11` (`HttpRelayInfoRepository`, `CachedRelayInfoRepository`).

## Lifecycle

```dart
relays.relayConnectivityChanges.listen(print); // Stream<List<RelayConnectivity>>, snapshots
await relays.reconnectClosedConnections();     // network back, app resumed
await relays.closeIdleConnections();           // app backgrounded
await relays.dispose();                        // shutdown, unusable afterwards
```
