import 'dart:typed_data';

import 'blossom_cache_hash_mismatch_exception.dart';
import 'cached_blob.dart';
import 'sha256_hex.dart';

/// A local, network-free Blossom blob store.
///
/// A blob's key is the lowercase hex sha256 of its bytes, as [sha256Hex]
/// gives it: the cache holds bytes under their own hash only. Every method
/// that takes a key throws an [ArgumentError] when it is not 64 lowercase hex
/// characters.
///
/// Implementations may be backed by memory, disk, IndexedDB, or anything else.
/// All operations are asynchronous so the same interface fits sync and async
/// backends uniformly.
///
/// Each method is atomic: calls that overlap act as if they ran one after the
/// other, so none of them loses what another one wrote, such as the holder a
/// concurrent [pin] added. A backend that reads a record, changes it and
/// writes it back does so in one transaction.
///
/// The current time is `clock.now()` of package:clock, read during each call,
/// so a test sets it with `withClock`. [putStream] reads it once the stream is
/// done.
///
/// Backends should extend this class rather than implement it: methods added
/// in later versions come with a default built on the existing ones, so a
/// backend that extends keeps compiling.
abstract class BlossomCache {
  /// Holder used by [pin] and [unpin] when the caller does not name one.
  static const defaultHolder = 'default';

  /// Stores [bytes] under their sha256 and returns the descriptor.
  ///
  /// When [sha256] is given, the bytes must hash to it: otherwise this throws
  /// a [BlossomCacheHashMismatchException] and stores nothing.
  ///
  /// Putting a blob already stored keeps its bytes and its pins, refreshes its
  /// [CachedBlob.storedAt], and replaces its type only when [type] is given.
  ///
  /// When [pinBy] is set, the blob is pinned on behalf of that holder, as if
  /// [pin] had been called with it.
  ///
  /// Changing [bytes] once this completes does not change the stored blob.
  Future<CachedBlob> put(
    Uint8List bytes, {
    String? sha256,
    String? type,
    String? pinBy,
  });

  /// Stores the bytes of [bytes] as they arrive, with the same rules as
  /// [put].
  ///
  /// The blob appears once the stream is done and its hash checked: until the
  /// returned future completes, [head], [get] and [list] see the cache as it
  /// was. If [bytes] emits an error, the cache is left as it was and the
  /// returned future completes with that error.
  ///
  /// [bytes] may reuse the list of a chunk for the next one.
  ///
  /// The default collects the stream in memory and calls [put]. Override it
  /// when the storage can write chunks as they arrive.
  Future<CachedBlob> putStream(
    Stream<List<int>> bytes, {
    String? sha256,
    String? type,
    String? pinBy,
  }) async {
    if (sha256 != null) checkSha256Hex(sha256);
    final builder = BytesBuilder();
    await for (final chunk in bytes) {
      builder.add(chunk);
    }
    return put(builder.takeBytes(), sha256: sha256, type: type, pinBy: pinBy);
  }

  /// Returns the bytes for [sha256], or `null` if absent.
  ///
  /// The bytes may be read-only, and changing them never changes the stored
  /// blob.
  Future<Uint8List?> get(String sha256);

  /// Streams the bytes of [sha256] from [start] to [end], or returns `null`
  /// if absent. [end] is exclusive and defaults to the blob's size.
  ///
  /// The range follows the rules of [List.sublist]: the returned future
  /// throws a [RangeError] when it falls outside the blob.
  ///
  /// The stream gives every byte of the range. If the blob is removed before
  /// the stream is done, the stream may end with an error instead.
  ///
  /// The default loads the whole blob through [get]. Override it when the
  /// storage can read a range on its own.
  Future<Stream<List<int>>?> getStream(
    String sha256, {
    int start = 0,
    int? end,
  }) async {
    final bytes = await get(sha256);
    if (bytes == null) return null;
    final stop = RangeError.checkValidRange(start, end, bytes.length);
    return Stream.value(Uint8List.sublistView(bytes, start, stop));
  }

  /// Returns the descriptor for [sha256] without loading the bytes, or `null`
  /// if absent. Equivalent to a Blossom HEAD request.
  Future<CachedBlob?> head(String sha256);

  /// Removes the blob with [sha256]. Returns `true` if it existed. Manual
  /// deletion ignores pins, whoever holds them.
  Future<bool> delete(String sha256);

  /// Removes every blob no holder pins, such as for a "clear cache" button.
  /// Returns the number of blobs removed.
  Future<int> deleteUnpinned();

  /// Pins the blob on behalf of [by]. A backend that evicts on its own skips
  /// a blob while at least one holder pins it. Returns `true` if [by] was
  /// added, `false` if it already held a pin.
  ///
  /// Throws a [StateError] when the blob is not in the cache. [put] with
  /// `pinBy` stores and pins a blob in one step.
  Future<bool> pin(String sha256, {String by = defaultHolder});

  /// Releases the pin held by [by]. The blob stays pinned if other holders
  /// remain. Returns `true` if [by] was removed, `false` if it held no pin or
  /// the blob does not exist.
  Future<bool> unpin(String sha256, {String by = defaultHolder});

  /// Releases every pin held by [by], e.g. when an account logs out. Returns
  /// the number of blobs that lost a pin.
  ///
  /// A [put] or [putStream] still running may store its blob afterwards,
  /// pinned by its `pinBy`: at logout, stop or await those of [by] first.
  Future<int> unpinAll(String by);

  /// Streams the descriptor of every blob held by the cache, in no particular
  /// order, so a backend can read them one at a time. A blob put or removed
  /// while the stream runs may or may not appear.
  Stream<CachedBlob> list();

  /// Returns the size in bytes of all the blobs, such as for a settings
  /// screen that offers to clear the cache.
  ///
  /// The default sums the sizes [list] gives, so a blob put or removed
  /// meanwhile may or may not count. Override it when the storage keeps a
  /// total.
  Future<int> usage() =>
      list().fold(0, (total, descriptor) => total + descriptor.size);

  /// Removes every blob and its metadata, pinned ones included.
  /// [deleteUnpinned] keeps those.
  ///
  /// A [put] or [putStream] still running may store its blob afterwards: to
  /// leave nothing behind, such as at logout, stop or await them first. A
  /// [putStream] whose stream emits an error stores nothing.
  ///
  /// The cache stays usable afterwards. Idempotent: clearing an empty cache
  /// is a no-op.
  Future<void> clearAllLocalData();
}
