import 'dart:typed_data';

import 'package:clock/clock.dart';

import 'blossom_cache.dart';
import 'blossom_cache_hash_mismatch_exception.dart';
import 'cached_blob.dart';
import 'sha256_hex.dart';

/// A [BlossomCache] that keeps blobs in memory, for tests and ephemeral
/// caches. Nothing outlives the instance.
///
/// `put` stores a copy of the bytes, and `get` returns them read-only.
///
/// With [maxBytes], the cache evicts the least recently used blobs that no
/// holder pins as soon as the size of all its blobs goes past it. `put`, `get`
/// and `getStream` count as a use, `head` does not. A `put` never evicts the
/// blob it stored, so a pinned blob or the last one put can keep the cache
/// above [maxBytes].
class MemoryBlossomCache extends BlossomCache {
  /// The size in bytes past which the cache evicts, or `null` for no limit.
  final int? maxBytes;

  // Least recently used first.
  final _entries = <String, _Entry>{};
  var _size = 0;

  MemoryBlossomCache({this.maxBytes}) {
    if (maxBytes case final max?) RangeError.checkNotNegative(max, 'maxBytes');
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
    final existing = _entries.remove(key);
    final entry = _Entry(
      existing?.bytes ?? Uint8List.fromList(bytes).asUnmodifiableView(),
      type ?? existing?.type,
      clock.now(),
      {...?existing?.pinnedBy, ?pinBy},
    );
    _entries[key] = entry;
    if (existing == null) _size += entry.bytes.length;
    _evict(keep: key);
    return entry.describe(key);
  }

  @override
  Future<Uint8List?> get(String sha256) async {
    final entry = _find(sha256);
    if (entry == null) return null;
    _entries[sha256] = _entries.remove(sha256)!;
    return entry.bytes;
  }

  @override
  Future<CachedBlob?> head(String sha256) async =>
      _find(sha256)?.describe(sha256);

  @override
  Future<bool> delete(String sha256) async {
    checkSha256Hex(sha256);
    return _remove(sha256);
  }

  @override
  Future<int> deleteUnpinned() async {
    final unpinned = _unpinned();
    unpinned.forEach(_remove);
    return unpinned.length;
  }

  @override
  Future<bool> pin(
    String sha256, {
    String by = BlossomCache.defaultHolder,
  }) async {
    final entry = _find(sha256);
    if (entry == null) throw StateError('blob $sha256 is not in the cache');
    return entry.pinnedBy.add(by);
  }

  @override
  Future<bool> unpin(
    String sha256, {
    String by = BlossomCache.defaultHolder,
  }) async {
    final released = _find(sha256)?.pinnedBy.remove(by) ?? false;
    if (released) _evict();
    return released;
  }

  @override
  Future<int> unpinAll(String by) async {
    var released = 0;
    for (final entry in _entries.values) {
      if (entry.pinnedBy.remove(by)) released++;
    }
    if (released > 0) _evict();
    return released;
  }

  @override
  Stream<CachedBlob> list() => Stream.fromIterable([
    for (final MapEntry(:key, :value) in _entries.entries) value.describe(key),
  ]);

  @override
  Future<int> usage() async => _size;

  @override
  Future<void> clearAllLocalData() async {
    _entries.clear();
    _size = 0;
  }

  _Entry? _find(String sha256) {
    checkSha256Hex(sha256);
    return _entries[sha256];
  }

  void _evict({String? keep}) {
    final max = maxBytes;
    if (max == null || _size <= max) return;
    for (final key in _unpinned()) {
      if (_size <= max) return;
      if (key != keep) _remove(key);
    }
  }

  List<String> _unpinned() => [
    for (final MapEntry(:key, :value) in _entries.entries)
      if (!value.pinned) key,
  ];

  bool _remove(String key) {
    final removed = _entries.remove(key);
    if (removed == null) return false;
    _size -= removed.bytes.length;
    return true;
  }
}

class _Entry {
  _Entry(this.bytes, this.type, this.storedAt, this.pinnedBy);

  final Uint8List bytes;
  final String? type;
  final DateTime storedAt;
  final Set<String> pinnedBy;

  bool get pinned => pinnedBy.isNotEmpty;

  CachedBlob describe(String sha256) => CachedBlob(
    sha256: sha256,
    size: bytes.length,
    type: type,
    storedAt: storedAt,
    pinnedBy: pinnedBy,
  );
}
