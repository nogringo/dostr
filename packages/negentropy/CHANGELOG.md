## 0.1.0

 - Initial release. The Negentropy V1 codec of `dostr_nip77` moved here, so what only needs the codec, such as a relay, does not depend on `dostr_core`: `NegentropyEncoder`, `NegentropyItem` and `prepareNegentropyItems`, which `dostr_nip77` still exports.
 - `checkFrameSizeLimit` is exported: it throws the `ArgumentError` of `NegentropyEncoder.reconcile` and `respond` for a frame size limit they do not take, before a reconciliation starts.
 - **BREAKING** `NegentropyEncoder.reconcile` returns a record with named fields, `response`, `needIds` and `haveIds`. They were positional, and the two lists of ids have the same type, so reading them in the wrong order compiled.
 - **BREAKING** The varint, bound and fingerprint helpers of `NegentropyEncoder`, its mode constants, `idSize`, `fingerprintSize` and `infiniteTimestamp` are no longer public: only the codec used them.
 - `NegentropyEncoder.respond` answers a message of another protocol version with the version byte alone, as the spec asks, for the initiator to retry with this version. It threw a `FormatException`, which it still does for a first byte that is no version.
 - `prepareNegentropyItems` returns a `PreparedNegentropyItems`, which is still a list, so the type tells the lists that are not sorted again from their copies.
 - The tests compare its messages with those of the reference implementation, whose digests `tool/reference_transcripts.js` writes.
