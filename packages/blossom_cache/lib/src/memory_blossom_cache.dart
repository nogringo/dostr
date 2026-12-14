import 'dart:typed_data';

import 'package:clock/clock.dart';

import 'blob_descriptor.dart';
import 'blossom_cache.dart';
import 'blossom_cache_hash_mismatch_exception.dart';
import 'sha256_hex.dart';

/// A [BlossomCache] that keeps blobs in memory, for tests and ephemeral
/// caches. Nothing outlives the instance.
///
/// `put` stores a copy of the bytes, and `get` returns them read-only.
class MemoryBlossomCache extends BlossomCache {
  final _entries = <String, _Entry>{};

  @override
  Future<BlobDescriptor> put(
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
    final existing = _entries[key];
    final entry = _Entry(
      existing?.bytes ?? Uint8List.fromList(bytes).asUnmodifiableView(),
      type ?? existing?.type,
      clock.now().toUtc(),
      {...?existing?.pinnedBy, ?pinBy},
    );
    _entries[key] = entry;
    return entry.describe(key);
  }

  @override
  Future<Uint8List?> get(String sha256) async => _find(sha256)?.bytes;

  @override
  Future<BlobDescriptor?> head(String sha256) async =>
      _find(sha256)?.describe(sha256);

  @override
  Future<bool> delete(String sha256) async {
    checkSha256Hex(sha256);
    return _entries.remove(sha256) != null;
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
  }) async => _find(sha256)?.pinnedBy.remove(by) ?? false;

  @override
  Future<int> unpinAll(String by) async {
    var released = 0;
    for (final entry in _entries.values) {
      if (entry.pinnedBy.remove(by)) released++;
    }
    return released;
  }

  @override
  Stream<BlobDescriptor> list() => Stream.fromIterable([
    for (final MapEntry(:key, :value) in _entries.entries) value.describe(key),
  ]);

  @override
  Future<void> clearAllLocalData() async => _entries.clear();

  _Entry? _find(String sha256) {
    checkSha256Hex(sha256);
    return _entries[sha256];
  }
}

class _Entry {
  _Entry(this.bytes, this.type, this.uploadedAt, this.pinnedBy);

  final Uint8List bytes;
  final String? type;
  final DateTime uploadedAt;
  final Set<String> pinnedBy;

  BlobDescriptor describe(String sha256) => BlobDescriptor(
    sha256: sha256,
    size: bytes.length,
    type: type,
    uploadedAt: uploadedAt,
    pinnedBy: pinnedBy,
  );
}
