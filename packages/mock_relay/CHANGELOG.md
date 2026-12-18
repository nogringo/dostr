## 0.1.0

 - Initial version, out of the copies of `test/mocks/mock_relay.dart` in `ndk`, `ndk_core`, `ndk_nip17`, `ndk_nip46`, `ndk_nip82` and `ndk_nip85`, and of the `MockRemoteSigner` of the `ndk_nip46` tests. It is not published.
 - `MockRelay.url` is a `RelayUrl`.
 - `MockRemoteSigner` answers a request it cannot carry out, such as a ciphertext that does not decrypt, with an error, as a bunker does, where it answered nothing.
 - `MockRemoteSigner` answers `logout`, records the methods it receives in `receivedMethods`, and takes `answers`, `authUrl` and `contentsBeforeAnswer`, to see how a client handles an error, an auth challenge or a message it cannot read.
 - `MockRelay` refuses an EVENT or an AUTH whose id is not the hash of its payload or whose signature is not its author's, where it took anything. `verifySignature` replaces the BIP-340 check, for tests that sign with a fake signature.
 - `MockRelay.start` throws when the port of `url` is taken, where it moved to another port and left the url a client already held dead.
 - `MockRemoteSigner` signs for a user whose key is not its own: `publicKey` and `privateKey` become `signerPublicKey`, `signerPrivateKey`, `userPublicKey` and `userPrivateKey`.
 - A NEG-OPEN reconciles against the stored events its filter matches, and a NEG-MSG under an id that is not open gets a NEG-ERR. `negentropyItems` is gone.
 - A NEG-OPEN or a NEG-MSG whose ranges all match gets a NEG-MSG of the version byte alone, where it went unanswered and left a client that was already in sync to time out.
 - `MockRemoteSigner` listens through `MockRelay.addEventListener`, and leaves `onEvent` to the test.
 - A message the relay cannot read, such as a REQ without an id, an EVENT that is not an event, an unknown verb or a binary frame, gets a NOTICE, where it threw or went unanswered. `received` leaves it out.
 - An EVENT that loses to a newer stored version of it gets an OK false and does not reach `onEvent`, where it got an OK true and did.
 - A kind 5 deletes by `a` tag too, and leaves the other kind 5s alone. While it is stored, what it deleted is refused when sent again, where it came back. The rules are those of `dostr_event_store`.
 - An AUTH whose `created_at` is more than ten minutes from now is refused.
 - `MockRelay.stop` during a handshake that `delayConnection` holds refuses the socket, where it threw.
 - `MockRemoteSigner` ignores a request it cannot decrypt, where it threw.
 - Removed `challengeOnRefusal`, `unansweredAuths`, `rejectFirstEvents`, `maxEventsPerRequest`, `onConnect`, `totalRequestedSubscriptionCount`, `connectionsThatRequested`, `subscriptionsAuthenticatedAs`, `subscriptionsRequestedOutside`, `eventsAuthenticatedAs`, `eventsNotAuthenticatedAs`, `MockRelayClient.requestedIds`, `MockRelayClient.sendRaw` and the `get_relays` answer of `MockRemoteSigner`, which nothing used.
