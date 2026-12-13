import 'package:dostr_upload_queue/dostr_upload_queue.dart';
import 'package:sembast/sembast.dart';

/// An [UploadQueueStore] in the sembast store of [db] named `storeName`.
///
/// Records are stored under their keys, as `blossom_upload_queue_shim_for_ndk`
/// stored them: its queues load unchanged with the same database and store
/// name. The other stores of [db] are left untouched.
///
/// Closing [db] is up to the caller, once the queue is disposed.
class SembastUploadQueueStore implements UploadQueueStore {
  final Database _db;
  final StoreRef<String, Map<String, Object?>> _store;

  SembastUploadQueueStore(Database db, {String storeName = 'blob_uploads'})
    : _db = db,
      _store = stringMapStoreFactory.store(storeName);

  @override
  Stream<MapEntry<String, Map<String, Object?>>> readAll() =>
      _store.stream(_db).map((record) => MapEntry(record.key, record.value));

  @override
  Future<Map<String, Object?>?> read(String key) => _store.record(key).get(_db);

  @override
  Future<void> put(Map<String, Map<String, Object?>> records) =>
      _db.transaction((txn) async {
        for (final MapEntry(:key, :value) in records.entries) {
          await _store.record(key).put(txn, value);
        }
      });

  @override
  Future<void> delete(List<String> keys) => _store.records(keys).delete(_db);
}
