## 0.1.0

 - Initial release: `MockRelay`, a relay on a local port for the tests of Nostr clients. It stores events by the NIP-01, NIP-09, NIP-40 and NIP-59 rules of `dostr_event_store`, checks the id and the signature of what a client sends, authenticates sockets (NIP-42), reconciles against its stored events (NIP-77) and serves a NIP-11 document.
 - Its flags make it refuse or leave unanswered what a real relay may, and `received`, `clients` and its counters tell a test what reached it.
 - `MockRemoteSigner`, a NIP-46 remote signer that answers the requests its relays receive. `answers`, `authUrl` and `contentsBeforeAnswer` let a test see how a client handles an error, an auth challenge or a message it cannot read.
