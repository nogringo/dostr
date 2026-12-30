# blossom_cache

The cache interface for [Blossom](https://github.com/hzrd149/blossom) blobs in Dart, with an in-memory implementation. Pure Dart: it runs on web, native, and server.

This package stores nothing on disk. Persistent storage depends on the platform and on the app (SQLite, IndexedDB, plain files, ...), so you extend `BlossomCache` on top of the storage your app already uses (see [Custom backends](#custom-backends)). A library can then accept a `BlossomCache` without pulling a database into its users' apps.

On native and server, [`blossom_cache_sembast`](https://github.com/nogringo/dostr/tree/master/packages/blossom_cache_sembast) is a persistent backend ready to use: each blob in a file, its descriptor in a sembast database, and an optional size limit. It is not on pub.dev, so add it from GitHub:

```yaml
dependencies:
  blossom_cache_sembast:
    git:
      url: https://github.com/nogringo/dostr.git
      path: packages/blossom_cache_sembast
```

A blob's key is the lowercase hex sha256 of its bytes, which the cache computes, so it only ever holds bytes under their own hash. A caller that expects a hash, such as the one it asked a server for, passes it as `sha256:`: the cache checks the bytes against it and throws a `BlossomCacheHashMismatchException` when they do not match. Every method that takes a key throws an `ArgumentError` when it is not 64 lowercase hex characters.

## Usage

```dart
import 'dart:typed_data';
import 'package:blossom_cache/blossom_cache.dart';

final BlossomCache cache = MemoryBlossomCache(); // or your own backend
```

Then:

```dart
// Hash computed by the cache:
final descriptor = await cache.put(bytes, type: 'image/png');
final sha = descriptor.sha256;

// Or, checked against the hash you expect:
await cache.put(bytes, sha256: sha, type: 'image/png');

final read = await cache.get(sha);    // Uint8List?
final meta = await cache.head(sha);   // CachedBlob?, metadata only
final all  = cache.list();            // Stream<CachedBlob>
final used = await cache.usage();     // int, bytes of all the blobs

await cache.pin(sha);                 // protect from future auto-eviction
await cache.unpin(sha);
await cache.pin(sha, by: 'chat');     // pin on behalf of a holder
await cache.unpinAll('chat');         // release every pin that holder has

await cache.delete(sha);              // bool, manual delete, pins ignored
await cache.deleteUnpinned();         // int, removes every blob no holder pins
await cache.clearAllLocalData();      // wipe everything, pinned included
```

`deleteUnpinned` fits a "clear cache" button: it keeps what a holder still needs, such as the blobs an upload queue has yet to send. `clearAllLocalData` removes those too, for a logout flow that leaves nothing behind. Both leave the cache open and usable:

```dart
Future<void> logout() async {
  // ... first stop your downloads, and wait for the puts still running
  await cache.clearAllLocalData();
  // ... then the rest of your session cleanup
}
```

A `put` or `putStream` still running when the cache is cleared may store its blob afterwards, pinned if it has a `pinBy`. Nothing in the cache stops it, so stop it yourself: a `putStream` whose stream emits an error stores nothing. Then wait for the futures of all the puts before you clear.

`MemoryBlossomCache` keeps everything in memory and loses it with the instance. It suits tests and short-lived caches.

Give it a `maxBytes` and it evicts the least recently used blobs no holder pins as soon as the size of all its blobs goes past it. `put`, `get` and `getStream` count as a use, `head` does not. A `put` never evicts the blob it stored, so a pinned blob or the last one put can keep the cache above `maxBytes`:

```dart
final cache = MemoryBlossomCache(maxBytes: 50 * 1024 * 1024);
```

## Large blobs

`putStream` and `getStream` move bytes as a stream, so a backend that supports them never holds a whole video in memory. `getStream` also reads a byte range, which is what a player seeking through a video needs:

```dart
// response is a package:http StreamedResponse.
await cache.putStream(response.stream, sha256: sha, type: 'video/mp4');

// Bytes 1000 to 1999, or null if the blob is absent.
final range = await cache.getStream(sha, start: 1000, end: 2000);
```

The blob appears once the stream is done and its hash checked. If the stream fails, the cache is left as it was and `putStream` throws the stream's error.

`put` hashes its bytes in one go, on the isolate that calls it: 50 MB take about 200 ms on a recent Mac, during which a Flutter app draws no frame. `putStream` on a backend that overrides it hashes each chunk as it arrives, and lets the app run in between.

`start` and `end` work like in `List.sublist`: `end` is exclusive and defaults to the blob's size, and a range outside the blob throws a `RangeError`.

A blob removed before its stream is done, by `delete`, `clearAllLocalData` or an eviction, may end the stream with an error. Pin a blob to keep it from eviction while you read it.

`MemoryBlossomCache` uses the default implementations, which go through `put` and `get` and hold the whole blob in memory. A persistent backend overrides them to stream from its storage, as `blossom_cache_sembast` does.

## Pinning

A blob can be pinned by several holders. A backend that evicts on its own will not evict a blob while at least one holder pins it. Manual `delete` ignores pins and always removes the blob.

A holder is any string you choose: a feature name, an account pubkey, etc. `pin` and `unpin` use `BlossomCache.defaultHolder` when none is given, which is enough for a single consumer.

`pin` throws a `StateError` for a blob that is not in the cache. `put` with `pinBy` stores and pins a blob in one step, so a backend that evicts never sees it unpinned.

```dart
// Avatar, evictable
await cache.put(avatarBytes, type: 'image/png');

// Important file, never auto-evicted while 'chat' holds it
await cache.put(fileBytes, type: 'application/pdf', pinBy: 'chat');

// Another feature needs it too
await cache.pin(fileSha, by: 'drafts');

// 'chat' lets go, the blob stays pinned by 'drafts'
await cache.unpin(fileSha, by: 'chat');
```

Holders make per-account logout possible without touching other accounts:

```dart
Future<void> logout(String pubkey) async {
  // ... first stop the downloads of pubkey, and wait for its puts still running
  await cache.unpinAll(pubkey); // blobs no one else pins become evictable
}
```

As with `clearAllLocalData`, a put still running with `pinBy: pubkey` may land after `unpinAll`, and its blob then stays pinned.

Re-putting a blob keeps its existing holders. `CachedBlob.pinnedBy` lists them and `CachedBlob.pinned` is `true` when that set is not empty.

## Custom backends

Extend `BlossomCache` and implement its ten abstract methods against the storage of your choice: `put`, `get`, `head`, `delete`, `deleteUnpinned`, `pin`, `unpin`, `unpinAll`, `list`, `clearAllLocalData`. `putStream` and `getStream` have defaults built on `put` and `get`: override them when your storage can stream. `usage` has a default built on `list`: override it when your storage keeps a total.

Extend rather than implement: methods added in later versions come with a default, so a backend that extends keeps compiling.

The interface has no size limit and records no read. A backend that needs a limit evicts inside its own storage, and one that evicts the least recently used blobs records their reads there, where an index finds them cheaply.

Every implementation must follow these rules:

- Every method that takes a key throws an `ArgumentError` when it is not 64 lowercase hex characters. `checkSha256Hex` makes that check.
- Each method is atomic: calls that overlap act as if they ran one after the other, so none of them loses what another one wrote, such as the holder a concurrent `pin` added. A backend that reads a record, changes it and writes it back does so in one transaction.
- `put` and `putStream` store the bytes under the key `sha256Hex(bytes)` gives. When a `sha256` is given and the bytes hash to something else, they throw a `BlossomCacheHashMismatchException` and store nothing. A backend may hash however it likes, such as with `crypto.subtle.digest` on web, as long as it gets the same key. A backend that writes the chunks of `putStream` as they arrive hashes them with `Sha256HexSink`.
- Putting a blob already stored keeps its bytes, refreshes `storedAt`, replaces the type only when one is given, and keeps the existing holders, plus `pinBy` if set.
- `putStream` shows the blob only once the stream is done and its hash checked. If the stream fails, the cache is left as it was and the future completes with the stream's error. The stream may reuse the list of a chunk for the next one.
- Changing the bytes given to `put` never changes the stored blob, and neither does changing the bytes `get` returns, which may be read-only.
- `getStream` takes `start` and `end` like `List.sublist`, and its future throws a `RangeError` for a range outside the blob. Its stream gives every byte of the range. If the blob is removed before the stream is done, the stream may end with an error instead, never with fewer bytes.
- `delete` ignores pins. Eviction, if the backend does any, skips pinned blobs.
- `deleteUnpinned` removes every blob no holder pins, and returns how many it removed.
- `pin` and `unpin` return `true` only when they changed something. `pin` throws a `StateError` for a missing blob, and `unpin` returns `false`. `unpinAll` returns the number of blobs that lost a pin.
- `list` streams the descriptor of every blob, in any order, as `head` gives it.
- `usage` gives the sum of the sizes of the blobs.
- `clearAllLocalData` removes everything, pinned blobs included, and leaves the cache usable.
- The current time is `clock.now()` of [`package:clock`](https://pub.dev/packages/clock), read during each call, so a test sets it with `withClock`. `putStream` reads it once the stream is done.

To persist descriptors, `CachedBlob.toMap` and `CachedBlob.fromMap` round-trip them through JSON, holders and microseconds included.

`MemoryBlossomCache` is a short reference implementation, and `blossom_cache_sembast` a persistent one that streams. [`blossom_cache_test_suite`](https://github.com/nogringo/dostr/tree/master/packages/blossom_cache_test_suite) checks every rule above, and what your backend keeps once reopened: run its `runBlossomCacheTestSuite` against your backend. If your backend evicts, give it `createBoundedCache`: the eviction rule is only checked with it. It is not on pub.dev, so add it from GitHub:

```yaml
dev_dependencies:
  blossom_cache_test_suite:
    git:
      url: https://github.com/nogringo/dostr.git
      path: packages/blossom_cache_test_suite
```
