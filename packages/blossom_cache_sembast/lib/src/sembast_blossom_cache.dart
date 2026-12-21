import 'dart:collection';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:clock/clock.dart';
import 'package:path/path.dart' as p;
import 'package:sembast/sembast.dart';

final _keyPattern = RegExp(r'^[0-9a-f]{64}$');
const _partSuffix = '.tmp';

typedef _Use = ({int usedAt, String sha256});

/// A [BlossomCache] that keeps the bytes of each blob in a file named by its
/// sha256, and its descriptor in a sembast store. Native and server only.
///
/// Memory use does not grow with the size of the blobs: `putStream` writes
/// the chunks to a file as they arrive, and `getStream` reads a range from
/// the file. The file opens once the stream is listened to, so a blob removed
/// before then ends the stream with a [PathNotFoundException].
///
/// Each method that writes runs in one sembast transaction, file moves
/// included, so the files and the descriptors stay in step and overlapping
/// calls act as if they ran one after the other.
///
/// With [maxBytes], the cache evicts the least recently used blobs that no
/// holder pins as soon as the size of all its blobs goes past it, files
/// included. `put`, `putStream`, `get` and `getStream` count as a use, `head`
/// does not, and each read then writes its time to the database. A `put`
/// never evicts the blob it stored, so a pinned blob or the last one put can
/// keep the cache above [maxBytes]. The times of use survive a restart.
///
/// Eviction skips a blob whose file the system refuses to delete, such as one
/// being read on Windows, and tries it again the next time.
///
/// Closing the database is up to the caller.
class SembastBlossomCache extends BlossomCache {
  /// The store [open] uses when given no `storeName`, the one
  /// `FileBlossomCache` of blossom_cache 0.5.1 used.
  static const defaultStoreName = 'blossom_meta';

  final Database _db;
  final StoreRef<String, Map<String, Object?>> _store;
  final Directory _directory;
  final _random = Random();

  /// The size in bytes past which the cache evicts, or `null` for no limit.
  final int? maxBytes;

  // What the store holds, read from it again after a failed write.
  var _loaded = false;
  var _size = 0;
  // Least recently used first.
  final _unpinned = SplayTreeSet<_Use>((a, b) {
    final order = a.usedAt.compareTo(b.usedAt);
    return order != 0 ? order : a.sha256.compareTo(b.sha256);
  });

  SembastBlossomCache._(this._db, this._store, this._directory, this.maxBytes);

  /// Opens the cache on the store of [db] named [storeName], with the files
  /// in [directory].
  ///
  /// [directory] belongs to the cache: it is created if needed, and the cache
  /// deletes there every file named like a sha256 it has no descriptor for.
  /// Other files are left alone.
  ///
  /// A file without a descriptor, a descriptor without a file, and a file
  /// whose size is not the one of its descriptor, left behind by a crash or
  /// by the system clearing [directory], are dropped here. A file the system
  /// refuses to delete stays, and the next open tries again.
  ///
  /// The database of a `FileBlossomCache` of blossom_cache 0.5.1, at
  /// `<path>/meta.db`, opens here unchanged with `<path>/blobs` as
  /// [directory]: its blobs keep their type and holders, and are used in the
  /// order they were last read.
  ///
  /// Given a [maxBytes] the blobs already go past, the cache evicts here.
  static Future<SembastBlossomCache> open(
    Database db, {
    required String directory,
    String storeName = defaultStoreName,
    int? maxBytes,
  }) async {
    if (maxBytes != null) RangeError.checkNotNegative(maxBytes, 'maxBytes');
    final cache = SembastBlossomCache._(
      db,
      stringMapStoreFactory.store(storeName),
      Directory(directory),
      maxBytes,
    );
    await cache._directory.create(recursive: true);
    await cache._reconcile();
    return cache;
  }

  @override
  Future<CachedBlob> put(
    Uint8List bytes, {
    String? sha256,
    String? type,
    String? pinBy,
  }) async {
    if (sha256 != null) checkSha256Hex(sha256);
    final key = sha256Hex(bytes);
    if (sha256 != null && sha256 != key) {
      throw BlossomCacheHashMismatchException(expected: sha256, actual: key);
    }
    final part = _newPart();
    try {
      await part.writeAsBytes(bytes, flush: true);
      return await _commit(part, key, bytes.length, type: type, pinBy: pinBy);
    } finally {
      await _deleteIfExists(part);
    }
  }

  @override
  Future<CachedBlob> putStream(
    Stream<List<int>> bytes, {
    String? sha256,
    String? type,
    String? pinBy,
  }) async {
    if (sha256 != null) checkSha256Hex(sha256);
    final part = _newPart();
    try {
      final hash = Sha256HexSink();
      var size = 0;
      final file = await part.open(mode: FileMode.writeOnly);
      try {
        await for (final chunk in bytes) {
          hash.add(chunk);
          size += chunk.length;
          await file.writeFrom(chunk);
        }
        await file.flush();
      } finally {
        await file.close();
      }
      final key = hash.close();
      if (sha256 != null && sha256 != key) {
        throw BlossomCacheHashMismatchException(expected: sha256, actual: key);
      }
      return await _commit(part, key, size, type: type, pinBy: pinBy);
    } finally {
      await _deleteIfExists(part);
    }
  }

  @override
  Future<Uint8List?> get(String sha256) async {
    if (await head(sha256) == null) return null;
    await _use(sha256);
    try {
      return await _file(sha256).readAsBytes();
    } on PathNotFoundException {
      return null;
    }
  }

  @override
  Future<Stream<List<int>>?> getStream(
    String sha256, {
    int start = 0,
    int? end,
  }) async {
    final descriptor = await head(sha256);
    if (descriptor == null) return null;
    final stop = RangeError.checkValidRange(start, end, descriptor.size);
    await _use(sha256);
    return _file(sha256).openRead(start, stop);
  }

  @override
  Future<CachedBlob?> head(String sha256) async {
    checkSha256Hex(sha256);
    return _descriptor(_db, sha256);
  }

  @override
  Future<bool> delete(String sha256) async {
    checkSha256Hex(sha256);
    return _write((txn) async {
      final existed = await _store.record(sha256).exists(txn);
      await _remove(txn, sha256);
      return existed;
    });
  }

  /// Removes every blob no holder pins, and returns how many.
  ///
  /// When the system refuses to delete a file, its blob stays, the others are
  /// removed, and this then throws the [FileSystemException].
  @override
  Future<int> deleteUnpinned() =>
      _removeAll((_) async => [for (final use in _unpinned) use.sha256]);

  @override
  Future<bool> pin(
    String sha256, {
    String by = BlossomCache.defaultHolder,
  }) async {
    checkSha256Hex(sha256);
    return _write((txn) async {
      final descriptor = await _descriptor(txn, sha256);
      if (descriptor == null) {
        throw StateError('blob $sha256 is not in the cache');
      }
      if (descriptor.pinnedBy.contains(by)) return false;
      await _setHolders(txn, sha256, {...descriptor.pinnedBy, by});
      return true;
    });
  }

  @override
  Future<bool> unpin(
    String sha256, {
    String by = BlossomCache.defaultHolder,
  }) async {
    checkSha256Hex(sha256);
    return _write((txn) async {
      final descriptor = await _descriptor(txn, sha256);
      if (descriptor == null || !descriptor.pinnedBy.contains(by)) {
        return false;
      }
      await _setHolders(txn, sha256, descriptor.pinnedBy.difference({by}));
      await _evict(txn);
      return true;
    });
  }

  @override
  Future<int> unpinAll(String by) => _write((txn) async {
    final held = await _store.find(
      txn,
      finder: Finder(filter: Filter.equals('pinnedBy', by, anyInList: true)),
    );
    for (final record in held) {
      final descriptor = CachedBlob.fromMap(record.value);
      await _setHolders(txn, record.key, descriptor.pinnedBy.difference({by}));
    }
    await _evict(txn);
    return held.length;
  });

  @override
  Stream<CachedBlob> list() =>
      _store.stream(_db).map((record) => CachedBlob.fromMap(record.value));

  @override
  Future<int> usage() => _write((_) async => _size);

  /// Removes every blob and its metadata, pinned ones included.
  ///
  /// When the system refuses to delete a file, its blob stays, the others are
  /// removed, and this then throws the [FileSystemException].
  @override
  Future<void> clearAllLocalData() => _removeAll(
    (txn) async => {
      ...await _store.findKeys(txn),
      // The parts of puts still running stay: their blobs land afterwards.
      await for (final entity in _directory.list(followLinks: false))
        if (entity is File && _keyPattern.hasMatch(p.basename(entity.path)))
          p.basename(entity.path),
    },
  );

  Future<CachedBlob> _commit(
    File part,
    String key,
    int size, {
    String? type,
    String? pinBy,
  }) {
    final now = clock.now();
    return _write((txn) async {
      final previous = await _descriptor(txn, key);
      final file = _file(key);
      if (previous == null || !await file.exists()) {
        await part.rename(file.path);
      }
      final descriptor = CachedBlob(
        sha256: key,
        size: size,
        type: type ?? previous?.type,
        storedAt: now,
        pinnedBy: {...?previous?.pinnedBy, ?pinBy},
      );
      await _set(txn, key, _record(descriptor, usedAt: now));
      await _evict(txn, keep: key);
      return descriptor;
    });
  }

  Future<void> _reconcile() => _db.transaction((txn) async {
    final records = {
      for (final record in await _store.find(txn)) record.key: record.value,
    };
    final kept = <String>{};
    await for (final entity in _directory.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      final size = records[name]?['size'];
      if (size != null && await entity.length() == size) {
        kept.add(name);
      } else if (_keyPattern.hasMatch(name) || name.endsWith(_partSuffix)) {
        // Without a descriptor it is never served: the next open tries again.
        try {
          await entity.delete();
        } on FileSystemException catch (_) {}
      }
    }
    for (final MapEntry(:key, :value) in records.entries) {
      if (!kept.contains(key)) {
        await _store.record(key).delete(txn);
      } else if (!value.containsKey('storedAt')) {
        await _store.record(key).put(txn, _fromFileBlossomCache(key, value));
      }
    }
    await _load(txn);
    await _evict(txn);
  });

  Future<T> _write<T>(Future<T> Function(Transaction txn) action) async {
    try {
      return await _db.transaction((txn) async {
        if (!_loaded) await _load(txn);
        // The next transaction may start before the catch below runs.
        _loaded = false;
        final result = await action(txn);
        _loaded = true;
        return result;
      });
    } catch (_) {
      _loaded = false;
      rethrow;
    }
  }

  Future<void> _load(Transaction txn) async {
    _size = 0;
    _unpinned.clear();
    for (final record in await _store.find(txn)) {
      _track(record.key, record.value);
    }
    _loaded = true;
  }

  void _track(String key, Map<String, Object?> value) {
    _size += value['size'] as int;
    if (!_isPinned(value)) _unpinned.add(_useOf(key, value));
  }

  void _untrack(String key, Map<String, Object?> value) {
    _size -= value['size'] as int;
    _unpinned.remove(_useOf(key, value));
  }

  // Every write of a record goes through here, so _size and _unpinned follow.
  Future<void> _set(
    Transaction txn,
    String key,
    Map<String, Object?>? value,
  ) async {
    final record = _store.record(key);
    final previous = await record.get(txn);
    if (previous != null) _untrack(key, previous);
    if (value == null) {
      await record.delete(txn);
    } else {
      await record.put(txn, value);
      _track(key, value);
    }
  }

  Future<void> _evict(Transaction txn, {String? keep}) async {
    final max = maxBytes;
    if (max == null) return;
    final skipped = <_Use>[];
    while (_size > max && _unpinned.isNotEmpty) {
      final use = _unpinned.first;
      if (use.sha256 != keep) {
        try {
          await _remove(txn, use.sha256);
          continue;
        } on FileSystemException catch (_) {}
      }
      _unpinned.remove(use);
      skipped.add(use);
    }
    _unpinned.addAll(skipped);
  }

  Future<int> _removeAll(
    Future<Iterable<String>> Function(Transaction txn) find,
  ) async {
    (FileSystemException, StackTrace)? failure;
    final removed = await _write((txn) async {
      var removed = 0;
      for (final key in await find(txn)) {
        try {
          await _remove(txn, key);
          removed++;
        } on FileSystemException catch (error, stackTrace) {
          failure ??= (error, stackTrace);
        }
      }
      return removed;
    });
    // Out of the transaction, which would otherwise roll back.
    if (failure case (final error, final stackTrace)) {
      Error.throwWithStackTrace(error, stackTrace);
    }
    return removed;
  }

  // The file first: when it cannot be deleted, the blob stays whole.
  Future<void> _remove(Transaction txn, String key) async {
    await _deleteIfExists(_file(key));
    await _set(txn, key, null);
  }

  // A cache without maxBytes never evicts, so its reads write nothing.
  Future<void> _use(String key) async {
    if (maxBytes == null) return;
    final now = clock.now();
    await _write((txn) async {
      final value = await _store.record(key).get(txn);
      if (value == null) return;
      await _set(txn, key, {...value, 'usedAt': now.microsecondsSinceEpoch});
    });
  }

  Future<CachedBlob?> _descriptor(DatabaseClient client, String key) async {
    final value = await _store.record(key).get(client);
    return value == null ? null : CachedBlob.fromMap(value);
  }

  Future<void> _setHolders(
    Transaction txn,
    String key,
    Set<String> holders,
  ) async {
    final value = (await _store.record(key).get(txn))!;
    await _set(txn, key, {...value, 'pinnedBy': holders.toList()});
  }

  File _file(String key) => File(p.join(_directory.path, key));

  File _newPart() {
    final name = [
      for (var i = 0; i < 4; i++)
        _random.nextInt(1 << 16).toRadixString(16).padLeft(4, '0'),
    ].join();
    return File(p.join(_directory.path, '$name$_partSuffix'));
  }

  static Future<void> _deleteIfExists(File file) async {
    try {
      await file.delete();
    } on PathNotFoundException catch (_) {}
  }
}

bool _isPinned(Map<String, Object?> value) =>
    (value['pinnedBy'] as List?)?.isNotEmpty ?? false;

_Use _useOf(String key, Map<String, Object?> value) =>
    (usedAt: value['usedAt'] as int, sha256: key);

Map<String, Object?> _record(
  CachedBlob descriptor, {
  required DateTime usedAt,
}) => {...descriptor.toMap(), 'usedAt': usedAt.microsecondsSinceEpoch};

// FileBlossomCache wrote its times in milliseconds, under `uploadedAt` and
// `lastAccessedAt`.
Map<String, Object?> _fromFileBlossomCache(
  String key,
  Map<String, Object?> value,
) {
  DateTime time(Object? milliseconds) =>
      DateTime.fromMillisecondsSinceEpoch(milliseconds as int, isUtc: true);
  final storedAt = time(value['uploadedAt']);
  return _record(
    CachedBlob(
      sha256: key,
      size: value['size'] as int,
      type: value['type'] as String?,
      storedAt: storedAt,
      pinnedBy: {...?(value['pinnedBy'] as List?)?.cast<String>()},
    ),
    usedAt: value['lastAccessedAt'] is int
        ? time(value['lastAccessedAt'])
        : storedAt,
  );
}
