## 0.1.0

 - Initial release. The Negentropy V1 codec of `dostr_nip77` moved here, so what only needs the codec, such as a relay, does not depend on `dostr_core`: `NegentropyEncoder`, `NegentropyItem` and `prepareNegentropyItems`, which `dostr_nip77` still exports.
 - `checkFrameSizeLimit` is exported: it throws the `ArgumentError` of `NegentropyEncoder.reconcile` and `respond` for a frame size limit they do not take, before a reconciliation starts.
