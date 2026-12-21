# blossom_cache_test_suite

A shared test suite for implementations of the `BlossomCache` of [`blossom_cache`](https://pub.dev/packages/blossom_cache). Every backend runs the same cases, so they all keep the rules that `BlossomCache` documents, and keep their blobs once reopened.

`MemoryBlossomCache` and the `SembastBlossomCache` of [`blossom_cache_sembast`](https://pub.dev/packages/blossom_cache_sembast) run it, and so can a backend on the storage of your app, such as SQLite or IndexedDB.

## Usage

Add `blossom_cache_test_suite` as a **dev dependency**:

```yaml
dev_dependencies:
  blossom_cache_test_suite: ^0.1.0
```

Then in your test file:

```dart
import 'dart:io';

import 'package:blossom_cache_test_suite/blossom_cache_test_suite.dart';
import 'package:test/test.dart';

void main() {
  runBlossomCacheTestSuite(
    name: 'MyBlossomCache',
    createCache: () async {
      final dir = await Directory.systemTemp.createTemp();
      addTearDown(() => dir.delete(recursive: true));
      return open(dir);
    },
    reopenCache: (cache) async {
      await (cache as MyBlossomCache).close();
      return open(cache.directory);
    },
  );
}

Future<MyBlossomCache> open(Directory dir) async {
  final cache = await MyBlossomCache.open(dir);
  addTearDown(cache.close);
  return cache;
}
```

`createCache` returns an empty cache for each test. A cache that must be closed registers it with `addTearDown`.

`reopenCache` closes the cache it is given and opens a new one on the same storage. Without it, the tests of the **once reopened** group are skipped.

If your backend evicts, also give `createBoundedCache`. It returns an empty cache that evicts once its blobs take more than `maxBytes`, before the call that went past it completes. Without it, the tests of the **eviction** group are skipped, and nothing checks that your backend keeps pinned blobs. With an `open` that also takes a `maxBytes`:

```dart
createBoundedCache: (maxBytes) async {
  final dir = await Directory.systemTemp.createTemp();
  addTearDown(() => dir.delete(recursive: true));
  return open(dir, maxBytes: maxBytes);
},
```

Which unpinned blobs go first is up to your backend: the suite does not check it.

The suite sets the time with `withClock` of [`package:clock`](https://pub.dev/packages/clock), so the cache reads it with `clock.now()` during each call. The times it sets are whole seconds, so a backend that stores seconds passes.

## What's tested

| Group | What it verifies |
|-------|-----------------|
| **keys** | Every method that takes a key throws an `ArgumentError` for one that is not 64 lowercase hex characters, and changes nothing |
| **put** | Stores the bytes under their sha256, given or not; refuses a `sha256` the bytes do not hash to with a `BlossomCacheHashMismatchException` and stores nothing; returns the descriptor `head` gives, with `storedAt` set to now; stores an empty blob; keeps its own copy of the bytes; putting a blob again keeps its bytes, refreshes `storedAt`, replaces the type only when one is given, and keeps the holders, adding `pinBy` |
| **putStream** | Stores every chunk under the sha256 it computes, with the descriptor `put` would give; accepts the sha256 the bytes hash to and keeps the holders; refuses one they do not hash to; takes a stream that reuses its buffer for each chunk; sets `storedAt` once the stream is done; shows the blob only once the stream is done; leaves the cache as it was when the stream fails; stores an empty stream |
| **get** | Returns `null` for a missing blob; gives bytes whose change does not reach the blob; leaves the descriptor as it was |
| **getStream** | Reads the whole blob or a range, like `List.sublist`; returns `null` for a missing blob; throws a `RangeError` for a range outside the blob; leaves the descriptor as it was; gives every byte, or an error, for a blob removed before its stream is read |
| **head** | Returns `null` for a missing blob |
| **delete** | Removes the blob and tells whether it was there; ignores the pins |
| **deleteUnpinned** | Removes and counts the blobs no holder pins, and keeps the others; does nothing on an empty cache |
| **pins** | `pin` and `unpin` return `true` only when they change something; `pin` throws a `StateError` for a missing blob, and `unpin` returns `false`; a blob stays pinned until every holder releases it; `unpinAll` releases one holder and counts the blobs |
| **list** | Is empty for an empty cache; gives the descriptor of every blob, as `head` does |
| **usage** | Sums the sizes of the blobs, through puts, a refused put, `delete` and `clearAllLocalData` |
| **clearAllLocalData** | Removes every blob, pinned ones included; does nothing on an empty cache; leaves the cache usable |
| **concurrent calls** | Overlapping `pin`, `unpin`, `unpinAll`, `put` and `putStream` lose no holder; overlapping puts of a new blob store it once and count it once in `usage`; `deleteUnpinned` never removes a blob an overlapping `pin` protects; overlapping puts of different blobs all land |
| **once reopened** | Keeps the bytes and descriptors of every blob, from `put`, `putStream` or empty, with their `storedAt` and holders, and their `usage`; keeps what putting a blob again changed; keeps what `delete`, `deleteUnpinned`, `unpin`, `unpinAll` and `clearAllLocalData` removed |
| **eviction** | Removes blobs past `maxBytes` and takes them off `usage`; never removes a pinned blob, whether pinned by `pin`, `put` or `putStream`, or put again without `pinBy`; never sees a blob put with `pinBy` unpinned, even when puts overlap; never removes a blob an overlapping `pin` protects; removes a blob only once `unpin` or `unpinAll` releases its last holder |
