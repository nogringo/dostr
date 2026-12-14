## 0.1.0

- Initial version: `SembastBlossomCache`, a persistent `BlossomCache` for native and server, with the bytes of each blob in a file and its descriptor in a sembast store. It streams `putStream` and `getStream` from the files, answers `usage` from a running total, evicts the least recently used blobs no holder pins past an optional `maxBytes`, and opens the caches `FileBlossomCache` of blossom_cache 0.5.1 wrote.
