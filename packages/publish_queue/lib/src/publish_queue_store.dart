/// Where a `PublishQueue` keeps its records, so that they survive a restart.
///
/// A record is a map of JSON-compatible values under a string key. The queue
/// alone reads and writes the maps: a store keeps them as they are given.
///
/// The queue reads every record once, on its first use, then keeps them in
/// memory and only writes. So a store serves one queue at a time: what is
/// written to it from elsewhere is only seen by the next queue that reads it.
abstract interface class PublishQueueStore {
  /// Every stored record, by key.
  Future<Map<String, Map<String, Object?>>> readAll();

  /// Stores [records] in one atomic write, each in place of the record with
  /// the same key. Completes once they are durable.
  Future<void> put(Map<String, Map<String, Object?>> records);

  /// Deletes the records with these [keys], those that exist. Completes once
  /// the deletion is durable.
  Future<void> delete(List<String> keys);
}
