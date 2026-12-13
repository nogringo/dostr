# blossom_cache_test_suite

A shared test suite for implementations of the `BlossomCache` of [`blossom_cache`](https://pub.dev/packages/blossom_cache). Every backend runs the same cases, so they all keep the rules that `BlossomCache` documents, and keep their blobs once reopened.

`MemoryBlossomCache` runs it, and so can a backend on the storage of your app, such as SQLite, IndexedDB or plain files.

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

The suite sets the time with `withClock` of [`package:clock`](https://pub.dev/packages/clock), so the cache reads it with `clock.now()` when a method is called. The times it sets are whole seconds, so a backend that stores seconds passes.

## What's tested

| Group | What it verifies |
|-------|-----------------|
| **put** | Stores the bytes under the given sha256 without verifying it, or under the one it computes; returns the descriptor `head` gives, with `uploadedAt` and `lastAccessedAt` set to now; stores an empty blob; replaces the bytes of a key and refreshes `uploadedAt`, keeping its holders and adding `pinBy` |
| **putStream** | Stores every chunk under the sha256 it computes, with the descriptor `put` would give; uses the given sha256 and keeps the holders; stores an empty stream |
| **get** | Returns `null` for a missing blob; updates `lastAccessedAt` and not `uploadedAt` |
| **getStream** | Reads the whole blob or a range, like `List.sublist`; returns `null` for a missing blob; throws a `RangeError` for a range outside the blob; updates `lastAccessedAt` |
| **head** | Returns `null` for a missing blob; `head`, `pin`, `unpin` and `unpinAll` leave `lastAccessedAt` as it was |
| **delete** | Removes the blob and tells whether it was there; ignores the pins |
| **pins** | `pin` and `unpin` return `true` only when they change something, and `false` for a missing blob; a blob stays pinned until every holder releases it; `unpinAll` releases one holder and counts the blobs |
| **list** | Is empty for an empty cache; gives the descriptor of every blob, as `head` does |
| **clearAllLocalData** | Removes every blob, pinned ones included; does nothing on an empty cache; leaves the cache usable |
| **once reopened** | Keeps the bytes and descriptors of every blob, from `put`, `putStream` or empty, with their times and holders; keeps the bytes that replaced others; keeps what `delete`, `unpin`, `unpinAll` and `clearAllLocalData` removed |
