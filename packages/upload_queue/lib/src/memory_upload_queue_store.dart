import 'upload_queue_store.dart';

/// An [UploadQueueStore] that lives as long as the process, for tests and for
/// queues that need not survive a restart.
class MemoryUploadQueueStore implements UploadQueueStore {
  final Map<String, Map<String, Object?>> _records = {};

  @override
  Stream<MapEntry<String, Map<String, Object?>>> readAll() =>
      Stream.fromIterable(_records.entries.toList(growable: false));

  @override
  Future<Map<String, Object?>?> read(String key) async => _records[key];

  @override
  Future<void> put(Map<String, Map<String, Object?>> records) async =>
      _records.addAll(records);

  @override
  Future<void> delete(List<String> keys) async => keys.forEach(_records.remove);
}
