# blossom_cache_sembast

A persistent `BlossomCache` of [`blossom_cache`](https://pub.dev/packages/blossom_cache) for native and server. The bytes of each blob live in a file named by its sha256, and its descriptor in a [sembast](https://pub.dev/packages/sembast) database, so memory use does not grow with the size of the blobs.

## Install

```yaml
dependencies:
  blossom_cache: ^0.6.0
  blossom_cache_sembast: ^0.1.0
```

## Usage

Open a sembast database, then the cache on it with a directory for the files:

```dart
import 'package:blossom_cache/blossom_cache.dart';
import 'package:blossom_cache_sembast/blossom_cache_sembast.dart';
import 'package:path/path.dart' as p;
import 'package:sembast/sembast_io.dart';

// In a Flutter app, getApplicationSupportDirectory() of path_provider.
final db = await databaseFactoryIo.openDatabase(p.join(root, 'app.db'));
final BlossomCache cache = await SembastBlossomCache.open(
  db,
  directory: p.join(root, 'blobs'),
);

...

await db.close();
```

The cache follows every rule of `BlossomCache`, and runs the whole [`blossom_cache_test_suite`](https://pub.dev/packages/blossom_cache_test_suite), reopening and eviction included. The full example is in [example/blossom_cache_sembast_example.dart](example/blossom_cache_sembast_example.dart).

## Size limit

Give `open` a `maxBytes` and the cache evicts the least recently used blobs no holder pins as soon as the size of all its blobs goes past it, deleting their files:

```dart
final cache = await SembastBlossomCache.open(
  db,
  directory: p.join(root, 'blobs'),
  maxBytes: 500 * 1024 * 1024,
);
```

- `put`, `putStream`, `get` and `getStream` count as a use, `head` does not. The time of each use is kept in the database, so the order survives a restart.
- With a `maxBytes`, each read writes its time to the database. Without one, reads write nothing.
- A pinned blob is never evicted, and neither is the blob a `put` just stored, so both can keep the cache above `maxBytes`. The cache evicts again on the next `put`, `unpin` or `unpinAll`.
- Opened with a `maxBytes` its blobs already go past, the cache evicts on open.
- A blob whose file the system refuses to delete, such as one being read on Windows, is skipped and stays whole. The next least recently used blobs go instead, and the cache tries it again on its next eviction.

## Semantics

- The descriptors go in the store named `storeName`, `blossom_meta` by default. The other stores of the database are left untouched, so the cache can share the app's database.
- The directory belongs to the cache. On open, the cache deletes there every file named like a sha256 it has no descriptor for, and every leftover `.tmp` file. Other files are left alone. A file the system refuses to delete stays, unused, and the next open tries again.
- Also on open, the cache drops a descriptor whose file is missing or does not have its size, as after a crash or after the system cleared the directory.
- `putStream` writes the chunks to a `.tmp` file as they arrive and hashes them on the way, then moves the file in once the hash is checked. `getStream` reads a range straight from the file, which opens once the stream is listened to: a blob deleted or evicted before then ends the stream with a `PathNotFoundException`.
- When the system refuses to delete a file, its blob stays whole and `delete` throws the `FileSystemException`. `deleteUnpinned` and `clearAllLocalData` remove all the other blobs first, then throw it.
- `usage` answers from a running total, without reading the descriptors.
- Each method that writes runs in one sembast transaction, file moves included, so overlapping calls act as if they ran one after the other.
- A store and a directory serve one cache at a time. Open the cache in a background isolate only while the app's is closed.
- Without a `maxBytes`, the cache never evicts: `delete` the blobs you no longer need, or call `deleteUnpinned` or `clearAllLocalData`.
- Closing the database is up to you.

## Coming from `FileBlossomCache`

`FileBlossomCache` of blossom_cache 0.5.1 kept the same layout, in a directory given to `open`. Its blobs load unchanged, with their type and holders, and are evicted in the order they were last read: open `<path>/meta.db` with `databaseFactoryIo`, and pass `<path>/blobs` as `directory`.

```dart
final db = await databaseFactoryIo.openDatabase(p.join(path, 'meta.db'));
final cache = await SembastBlossomCache.open(
  db,
  directory: p.join(path, 'blobs'),
);
```
