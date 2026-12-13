import 'dart:typed_data';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_upload_queue/dostr_upload_queue.dart';
import 'package:dostr_upload_queue_sembast/dostr_upload_queue_sembast.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:idb_shim/idb_client_memory.dart' show newIdbFactoryMemory;
import 'package:sembast/sembast_memory.dart';
import 'package:test/test.dart';

final String _sha = 'a' * 64;
final String _account = 'b' * 64;

/// A record as the queue stores it, under its key.
MapEntry<String, Map<String, Object?>> _record(
  String sha256, {
  String? account,
}) => MapEntry(QueuedUpload.keyFor(sha256: sha256, account: account), {
  'sha256': sha256,
  'pubkey': account,
  'contentType': 'image/png',
  'servers': ['https://a', 'https://b'],
  'ackedServers': ['https://a'],
  'lastErrors': {'https://b': 'HTTP 500'},
  'rejectedServers': <String, String>{},
  'attempts': 2,
  'firstAttemptAt': 1,
  'lastAttemptAt': 2,
  'nextAttemptAt': 3,
  'deliveredAt': null,
  'createdAt': 0,
  'forcedServers': null,
  'pendingServerSet': UrlSet.blossom(_account).toMap(),
  'resolutionAttempts': 1,
  'resolutionError': 'offline',
});

/// Accepts every upload once [online], unreachable before.
class _Servers {
  bool online = false;

  late final http.Client client = MockClient((request) async {
    if (!online) throw http.ClientException('offline');
    return http.Response('{}', 201);
  });
}

void main() {
  late DatabaseFactory factory;
  late Database db;
  late BlossomCache cache;

  setUp(() async {
    factory = newDatabaseFactoryMemory();
    db = await factory.openDatabase('queue.db');
    cache = await IdbBlossomCache.open(factory: newIdbFactoryMemory());
    await cache.put(
      Uint8List.fromList([1, 2, 3]),
      sha256: _sha,
      type: 'image/png',
    );
  });

  tearDown(() => db.close());

  UploadQueue newQueue(_Servers servers, {String? pinHolder}) => UploadQueue(
    cache: cache,
    store: SembastUploadQueueStore(db),
    signerFactory: const Bip340SignerFactory(),
    httpClient: servers.client,
    pinHolder: pinHolder ?? defaultPinHolder,
    initialBackoff: Duration.zero,
    maxBackoff: Duration.zero,
  );

  Future<QueuedUpload> delivered(UploadQueue queue, {String? account}) async {
    await queue.retryNow();
    while (true) {
      final record = await queue.get(_sha, account: account);
      if (record?.status == QueuedUploadStatus.delivered) return record!;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  test('stores records and reads them back', () async {
    final store = SembastUploadQueueStore(db);
    final records = Map.fromEntries([
      _record(_sha),
      _record('c' * 64, account: _account),
    ]);
    await store.put(records);

    expect(Map.fromEntries(await store.readAll().toList()), records);
    expect(await store.read(_sha), records[_sha]);
    expect(await store.read('absent'), isNull);
  });

  test('put replaces the record with the same key', () async {
    final store = SembastUploadQueueStore(db);
    final record = _record(_sha);
    await store.put(Map.fromEntries([record]));
    await store.put({
      record.key: {...record.value, 'attempts': 3},
    });

    expect((await store.read(record.key))!['attempts'], 3);
  });

  test('delete leaves the other records and stores untouched', () async {
    final store = SembastUploadQueueStore(db);
    final other = stringMapStoreFactory.store('other');
    await other.record('keep').put(db, {'v': 1});
    final kept = _record(_sha);
    final dropped = _record(_sha, account: _account);
    await store.put(Map.fromEntries([kept, dropped]));

    await store.delete([dropped.key, 'absent']);

    expect(
      (Map.fromEntries(await store.readAll().toList())).keys.single,
      kept.key,
    );
    expect(await other.record('keep').get(db), {'v': 1});
  });

  test('a queue loads what blossom_upload_queue_shim_for_ndk stored', () async {
    const shimHolder = 'blossom_upload_queue_shim:blob_uploads';
    await cache.pin(_sha, by: shimHolder);
    // A record without an account is keyed by the bare sha256, as the shim did.
    await stringMapStoreFactory.store('blob_uploads').record(_sha).put(db, {
      'sha256': _sha,
      'pubkey': null,
      'contentType': 'image/png',
      'servers': ['https://a'],
      'ackedServers': <String>[],
      'lastErrors': {'https://a': 'connection refused'},
      'rejectedServers': <String, String>{},
      'attempts': 1,
      'firstAttemptAt': 0,
      'lastAttemptAt': 0,
      'nextAttemptAt': 0,
      'deliveredAt': null,
      'createdAt': 0,
      'forcedServers': null,
      'pendingServerSet': null,
      'resolutionAttempts': 0,
      'resolutionError': null,
    });

    final queue = newQueue(_Servers()..online = true, pinHolder: shimHolder);
    final record = await delivered(queue);
    expect(record.attempts, 2);
    expect(
      (await cache.head(_sha))!.pinned,
      isFalse,
      reason: 'the pin the shim took is released',
    );

    await queue.dispose();
  });

  test('a queue survives a restart', () async {
    final servers = _Servers();
    final first = newQueue(servers);
    await first.upload(
      sha256: _sha,
      serverSet: const UrlSet.explicit(['https://a']),
    );
    await first.dispose();
    await db.close();

    db = await factory.openDatabase('queue.db');
    servers.online = true;
    final second = newQueue(servers);
    final record = await delivered(second);
    expect(record.ackedServers, ['https://a']);
    expect((await cache.head(_sha))!.pinned, isFalse);

    await second.dispose();
  });
}
