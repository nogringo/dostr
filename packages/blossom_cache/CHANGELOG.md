## 0.6.0

- Move the package into the [dostr](https://github.com/nogringo/dostr) monorepo, under `packages/blossom_cache`. It keeps the name `blossom_cache`.
- **Breaking:** the package now ships the `BlossomCache` interface and no persistent backend. Persistent storage is left to the app, which knows its platform and already has a database. `IdbBlossomCache`, `FileBlossomCache` and the `package:blossom_cache/blossom_cache_io.dart` library are removed, and so are the `idb_shim`, `sembast` and `path` dependencies. Migration: extend `BlossomCache` on top of your own storage, or use the new [`blossom_cache_sembast`](https://github.com/nogringo/dostr/tree/master/packages/blossom_cache_sembast) on native and server, which opens the caches of `FileBlossomCache` unchanged. In tests, replace `IdbBlossomCache.open(factory: newIdbFactoryMemory())` with `MemoryBlossomCache()`.
- **Breaking:** `BoundedBlossomCache` and `BlossomCacheOverflowException` are removed. Each `put` listed every blob to compute the usage, while a backend can evict cheaply inside its own storage. Migration: evict in your backend, and skip pinned blobs. In memory, `MemoryBlossomCache` takes a `maxBytes`.
- **Breaking:** `BlobDescriptor` is renamed `CachedBlob`. `dostr_blossom` exports a `BlobDescriptor` too, the BUD-02 one a server answers with, and an app that imported both packages could name neither. Migration: rename it.
- **Breaking:** `BlobDescriptor.lastAccessedAt` is removed. Nothing read it once `BoundedBlossomCache` was gone, and it made every `get` and `getStream` write to the storage, in backends that never evict too. Migration: a backend that evicts the least recently used blobs records their reads in its own storage.
- **Breaking:** `BlobDescriptor.uploadedAt` is renamed `CachedBlob.storedAt`. It is when the blob was last put in the cache, where the `uploaded` of a BUD-02 descriptor is when a server received it. Migration: read `storedAt`.
- `CachedBlob.storedAt` is always in UTC, so two descriptors of the same instant are equal whatever the time zone they were built in. `CachedBlob.toString` shows it.
- **Breaking:** the cache checks the `sha256` given to `put` and `putStream`. Bytes that hash to something else throw the new `BlossomCacheHashMismatchException` and are not stored, where they used to be stored under the given key. A blob's key is now always the sha256 of its bytes, so putting a blob again keeps its bytes. Migration: pass `sha256:` only with the hash you expect for the bytes, or drop it. A backend that wants a faster digest, such as `crypto.subtle.digest` on web, computes it inside its own `put`.
- **Breaking:** every method that takes a key throws an `ArgumentError` when it is not 64 lowercase hex characters, where `get`, `head` and the others used to miss. Backends make that check with the new `checkSha256Hex`.
- **Breaking:** `list` returns a `Stream<CachedBlob>` instead of a `Future<List<BlobDescriptor>>`, so a backend can read the descriptors one at a time instead of all at once. Migration: `await cache.list()` becomes `await cache.list().toList()`, or read them with `await for`.
- **Breaking:** `pin` throws a `StateError` for a blob that is not in the cache, where it returned `false`, as for a holder that already held a pin. `unpin` still returns `false` for a missing blob. Migration: put the blob with `pinBy` to store and pin it in one step, or catch the `StateError`.
- **Breaking:** `BlobDescriptor.toJson` is removed. It had no `url`, which a BUD-02 descriptor has, added a `pinned` field BUD-02 does not have, and nothing called it. Migration: persist a descriptor with `toMap`, or build the map you need from its fields.
- Putting a blob again without a `type` keeps the type it had, instead of clearing it.
- `putStream` shows a blob only once the stream is done and its hash checked, and leaves the cache as it was when the stream fails. Changing the bytes given to `put`, or those `get` returns, never changes the stored blob, and the latter may be read-only. The doc of `BlossomCache` says so, and `blossom_cache_test_suite` checks it.
- A blob removed before its `getStream` stream is done may end the stream with an error, and never with fewer bytes than asked. The doc of `getStream` says so, and `blossom_cache_test_suite` checks it.
- Each method of `BlossomCache` is atomic: calls that overlap act as if they ran one after the other, so none of them loses what another one wrote, such as the holder a concurrent `pin` added. The doc of `BlossomCache` says so, and `blossom_cache_test_suite` checks it.
- **Breaking (implementers only):** backends should now extend `BlossomCache` instead of implementing it, and inherit the defaults of `putStream` and `getStream`. Methods added in later versions will come with a default, so a backend that extends keeps compiling. A backend that keeps `implements BlossomCache` must add `putStream` and `getStream`.
- Add `MemoryBlossomCache`, for tests and ephemeral caches. With a `maxBytes`, it evicts the least recently used blobs no holder pins, from a running total of their sizes.
- Export `sha256Hex`, so custom backends derive the same key as `put`, and add `Sha256HexSink`, which gives the same key from chunks, for a backend whose `putStream` stores them as they arrive.
- Add `CachedBlob.toMap` and `CachedBlob.fromMap`, a lossless JSON-encodable round-trip for backends that persist descriptors, every holder and microsecond precision included.
- Add `BlossomCache.putStream` and `BlossomCache.getStream`, to write a blob from a stream and to read it, or a byte range of it, as a stream. Large blobs such as videos no longer have to fit in memory when the backend overrides them. Both default to `put` and `get`. The stream given to `putStream` may reuse the list of a chunk for the next one, and `storedAt` is when that stream was done.
- Add `BlossomCache.deleteUnpinned`, which removes every blob no holder pins, for a "clear cache" button. `clearAllLocalData` also removes the pinned ones, such as the blobs an upload queue has yet to send.
- Add `BlossomCache.usage`, the size in bytes of all the blobs, for a settings screen that offers to clear the cache. It defaults to the sum of the sizes `list` gives, and `MemoryBlossomCache` answers from its running total.
- Read the time with `clock.now()` of `package:clock`, a new dependency, so a test sets it with `withClock`. Backends should do the same.
- Move the tests every backend must pass to the new [`blossom_cache_test_suite`](https://github.com/nogringo/dostr/tree/master/packages/blossom_cache_test_suite) package, as `runBlossomCacheTestSuite`. It replaces `test/blossom_cache_contract.dart`, which backends had to copy, and also checks what a backend keeps once reopened.
- Lower the minimum Dart SDK from 3.11.5 to 3.8.0.

## 0.5.1

- Add `FileBlossomCache`, a disk-backed cache for native and server, in the new `package:blossom_cache/blossom_cache_io.dart` library. Each blob is its own file named by its sha256, and only the metadata lives in a sembast database, so caches of several GB no longer have to fit in memory.
- `FileBlossomCache.put` rejects a `sha256` that is not 64 lowercase hex characters, since it becomes a file name.
- Add `path: ^1.9.0` and `sembast: ^3.9.0` dependencies. Both were already pulled in through `idb_shim`.

## 0.5.0

- Pins are now held per holder. `pin(sha256, by: holder)` and `unpin(sha256, by: holder)` add or release one holder's pin, and a blob stays protected from eviction until every holder has released it. `by` defaults to `BlossomCache.defaultHolder`, so `pin(sha)` and `unpin(sha)` keep working for single-consumer apps.
- Add `BlossomCache.unpinAll(holder)` to release every pin a holder has, e.g. on per-account logout. Returns the number of blobs that lost a pin.
- Add `BlobDescriptor.pinnedBy`. `BlobDescriptor.pinned` is now a getter, `true` when `pinnedBy` is not empty.
- Re-putting an existing blob now keeps its pins instead of resetting them.
- **Breaking:** `put(pinned: true)` is replaced by `put(pinBy: holder)`. Migration: `put(bytes, pinned: true)` → `put(bytes, pinBy: BlossomCache.defaultHolder)`.
- **Breaking:** the `BlobDescriptor` constructor takes `pinnedBy:` instead of `pinned:`.
- **Breaking (implementers only):** custom `BlossomCache` implementations must accept `by` in `pin`/`unpin` and provide `unpinAll`.
- Blobs pinned by earlier versions are read as pinned by `BlossomCache.defaultHolder`. No schema change, nothing is dropped.

## 0.4.0

- Add `BlossomCache.clearAllLocalData()`, which wipes every blob and its metadata (pinned ones included) and leaves the cache usable. On `IdbBlossomCache` it clears both object stores in a single transaction, so it also reclaims any orphaned chunk.
- **Breaking (implementers only):** custom `BlossomCache` implementations must now provide `clearAllLocalData`. Callers of the built-in caches are unaffected.

## 0.3.0

- Fix Android `CursorWindow` ~2 MB row limit when `idb_shim` is backed by sqflite: `IdbBlossomCache` now stores blobs as fixed-size chunks instead of a single row, so blobs larger than ~2 MB round-trip correctly on Android.
- Add `chunkSize` parameter to `IdbBlossomCache.open()` (default 1 MB). Raise it on web for fewer round-trips, lower it for constrained devices.
- **Breaking (on-disk):** database schema bumped to version 2. Caches written by 0.2.0 and earlier are dropped on first open with this version; the API is unchanged.

## 0.2.0

- **Breaking:** `BlossomCache.put` now takes `bytes` as the only positional argument; the hash moves to an optional `sha256:` named parameter. When omitted, the cache computes the sha256 from the bytes via `package:crypto`. Migration: `cache.put(sha, bytes)` → `cache.put(bytes, sha256: sha)`, or drop the `sha256:` argument entirely to let the cache hash it.
- Add `crypto: ^3.0.7` dependency.

## 0.1.0

- Initial version.
