/// Where an `UploadQueue` keeps its records, so that they survive a restart.
///
/// A record is a map of JSON-compatible values under a string key. The queue
/// alone reads and writes the maps: a store keeps them as they are given. The
/// blobs themselves stay in the queue's `BlossomCache`.
///
/// The queue reads every record once, on its first use. It keeps in memory
/// the records it still sends and a summary of the others, which it reads
/// again with [read] when it needs them. So a store serves one queue at a
/// time: what is written to it from elsewhere, such as a queue in a
/// background isolate, is only seen by the next queue that reads it.
abstract interface class UploadQueueStore {
  /// Every stored record under its key, one at a time, so that a store on
  /// disk need not hold them all in memory at once.
  Stream<MapEntry<String, Map<String, Object?>>> readAll();

  /// The record stored under [key], or null if there is none.
  Future<Map<String, Object?>?> read(String key);

  /// Stores [records] in one atomic write, each in place of the record with
  /// the same key. Completes once they are durable.
  Future<void> put(Map<String, Map<String, Object?>> records);

  /// Deletes the records with these [keys], those that exist. Completes once
  /// the deletion is durable.
  Future<void> delete(List<String> keys);
}
