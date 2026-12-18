## 0.1.0

 - Initial release. The Negentropy V1 codec of `dostr_nip77` moved here, so what only needs the codec, such as a relay, does not depend on `dostr_core`: `Negentropy` and `NegentropyItem`, which `dostr_nip77` still exports.
 - **BREAKING** `Negentropy` replaces `NegentropyEncoder`, `prepareNegentropyItems` and the list it returned. It is one side of a reconciliation, made with its items, sorted once, and its frame size limit: `initiate`, which was `createInitialMessage`, `reconcile` and `respond` no longer take them. A plain list given in place of a prepared one was sorted again every round, with nothing to tell.
 - **BREAKING** `Negentropy.reconcile` returns a record with named fields, `response`, `needIds` and `haveIds`. They were positional, and the two lists of ids have the same type, so reading them in the wrong order compiled. `response` is null once both sides agree, where it was the version byte alone, for the caller to tell by its length.
 - **BREAKING** A frame size limit a `Negentropy` does not take throws when it is made, where it threw at the first round. `Negentropy.checkFrameSizeLimit` throws the same `ArgumentError`, for a caller that has no items yet.
 - **BREAKING** The varint, bound and fingerprint helpers of `NegentropyEncoder`, its mode constants, `idSize`, `fingerprintSize` and `infiniteTimestamp` are no longer public: only the codec used them.
 - **BREAKING** `NegentropyItem` copies the id it is given, and `id` is read-only, so an item cannot change under the `Negentropy` that sorted it.
 - **BREAKING** `NegentropyItem` is a final class. One implemented outside this package compiled, then threw a `NoSuchMethodError` when a `Negentropy` read its id.
 - `Negentropy.respond` answers a message of another protocol version with the version byte alone, as the spec asks, for the initiator to retry with this version. It threw a `FormatException`, which it still does for a first byte that is no version.
 - `Negentropy.respond` no longer converts the ids of an id list to hex, which only the initiator reads.
 - The tests compare its messages with those of the reference implementation, whose digests `tool/reference_transcripts.js` writes, for reconciliations without a frame size limit. Where a message is cut under one is left to each side, and is not compared.
