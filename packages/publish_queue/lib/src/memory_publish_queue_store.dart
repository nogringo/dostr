import 'publish_queue_store.dart';

/// A [PublishQueueStore] that lives as long as the process, for tests and for
/// queues that need not survive a restart.
class MemoryPublishQueueStore implements PublishQueueStore {
  final Map<String, Map<String, Object?>> _records = {};

  @override
  Future<Map<String, Map<String, Object?>>> readAll() async => {..._records};

  @override
  Future<void> put(Map<String, Map<String, Object?>> records) async =>
      _records.addAll(records);

  @override
  Future<void> delete(List<String> keys) async => keys.forEach(_records.remove);
}
