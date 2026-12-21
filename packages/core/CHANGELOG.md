## 0.1.3

 - A REQ that strfry closes with `ERROR: auth-required: ...` is sent again on a connection bound to the account that its `AuthPolicy` allows. strfry writes `ERROR: ` before the reason of every CLOSED ([hoytech/strfry#270](https://github.com/hoytech/strfry/issues/270)), and the REQ ended there. `RelayRequestOutcome.message` and `RelayProtocolHandler.onClosed` get the reason without it.

## 0.1.2

 - In a browser, at most 8 sockets are opening at once, and the others wait their turn: Chrome holds back each socket a page opens, up to 5 seconds before its handshake, once about 16 are opening. `maxOpeningSockets` of `RelayManager` sets that limit, and `defaultMaxOpeningSockets` is its default. Null, the default elsewhere, opens every socket at once. Waiting for a turn does not count toward the connect timeout.
 - In a browser, a socket may take 8 seconds to open, rather than 4, a refused socket is not tried again within that time, and `reconnectMaximumDelay` is 30 seconds, rather than 4: each failure makes Chrome hold back the next sockets of the page.
 - The wait before a refused socket is tried again ends when the connection is closed or suspended, or the `RelayManager` disposed. It left a timer behind, which failed a widget test.

## 0.1.1

 - `RelayProtocolHandler.onDisconnected` tells a protocol handler when a socket drops, or is closed or suspended: the relay forgot what it held for that socket, even once a new one replaces it.

## 0.1.0

 - Initial release, moved out of the `ndk` package. What moved and what changed is in [Coming from `ndk`](https://github.com/nogringo/dostr/blob/master/doc/coming-from-ndk.md).
