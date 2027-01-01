import 'dart:async';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:dostr_upload_queue/dostr_upload_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

import 'support/fake_accounts.dart';
import 'support/fake_blossom.dart';
import 'support/helpers.dart';

const _a = UrlSet.explicit(['https://a']);

class _FlakyStore extends MemoryUploadQueueStore {
  bool refuseReads = false;

  /// Reads fail after giving that many records.
  int? failReadsAfter;
  bool refuseWrites = false;
  Duration writeDelay = Duration.zero;

  @override
  Stream<MapEntry<String, Map<String, Object?>>> readAll() async* {
    if (refuseReads) throw StateError('read refused');
    var given = 0;
    await for (final entry in super.readAll()) {
      if (given == failReadsAfter) throw StateError('read failed midway');
      given++;
      yield entry;
    }
  }

  @override
  Future<void> put(Map<String, Map<String, Object?>> records) async {
    if (refuseWrites) throw StateError('write refused');
    await Future<void>.delayed(writeDelay);
    return super.put(records);
  }
}

void main() {
  late _FlakyStore store;
  late BlossomCache cache;
  late FakeBlossom fake;

  setUp(() async {
    store = _FlakyStore();
    cache = await openCache();
    fake = FakeBlossom()..ackAll(['https://a']);
  });

  UploadQueue queueWith({
    void Function(Object error, StackTrace stackTrace)? onError,
  }) => newQueue(
    cache: cache,
    store: store,
    httpClient: fake.client,
    onError: onError,
  );

  test('a write the store refuses changes nothing', () async {
    final queue = queueWith();

    store.refuseWrites = true;
    await expectLater(
      queue.upload(sha, serverSet: _a),
      throwsA(isA<StateError>()),
    );
    expect(await queue.get(sha), isNull);
    expect((await cache.head(sha))!.pinned, isFalse);

    store.refuseWrites = false;
    await queue.upload(sha, serverSet: _a);
    await waitFor(queue, sha, (r) => r.status == QueuedUploadStatus.delivered);

    await queue.dispose();
  });

  test('onError gets a write the store refuses in the background', () async {
    final errors = <Object>[];
    final gate = Completer<void>();
    fake.beforeUpload = (_) => gate.future;
    final queue = queueWith(onError: (error, _) => errors.add(error));

    await queue.upload(sha, serverSet: _a);
    while (fake.calls.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }

    store.refuseWrites = true;
    gate.complete();
    for (var i = 0; i < 100 && errors.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(errors.first, isA<StateError>());
    final record = (await queue.get(sha))!;
    expect(record.attempts, 0);
    expect(record.ackedServers, isEmpty);
    expect(await pinsOf(cache, sha), {holder});

    store.refuseWrites = false;
    await queue.dispose();
  });

  test('a read the store refuses is tried again on the next call', () async {
    final writer = queueWith();
    await writer.enqueue(sha, serverSet: _a);
    await writer.dispose();

    final queue = queueWith();
    store.refuseReads = true;
    await expectLater(queue.get(sha), throwsA(isA<StateError>()));
    store.refuseReads = false;
    expect(await queue.get(sha), isNotNull);

    await queue.dispose();
  });

  test('a read that fails midway starts over on the next call', () async {
    final writer = queueWith();
    await writer.enqueue(sha, serverSet: _a, account: alice);
    await writer.enqueue(sha, serverSet: _a, account: bob);
    await writer.dispose();

    final queue = queueWith();
    store.failReadsAfter = 1;
    await expectLater(queue.listAll(), throwsA(isA<StateError>()));
    store.failReadsAfter = null;
    expect((await queue.listAll()).map((r) => r.account), [alice, bob]);

    await queue.dispose();
  });

  test(
    'a stored record the queue cannot read is reported and skipped',
    () async {
      await store.put({
        'broken': {'sha256': 'broken'},
      });
      final errors = <Object>[];
      final queue = queueWith(onError: (error, _) => errors.add(error));
      await queue.enqueue(sha, serverSet: _a);

      expect([for (final r in await queue.listAll()) r.key], [sha]);
      expect(
        errors.single,
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('broken'),
        ),
      );
      expect((await storedMaps(store)).keys, contains('broken'));
      expect((await queue.sync()).delivered, hasLength(1));

      await queue.clearAllLocalData();
      expect(await storedMaps(store), isEmpty);

      await queue.dispose();
    },
  );

  test('clearLocalAccountData removes the unreadable records of it', () async {
    await store.put({
      '$alice|broken': {'sha256': 'broken'},
      '$bob|broken': {'sha256': 'broken'},
    });
    final queue = queueWith(onError: (_, _) {});

    await queue.clearLocalAccountData(account: alice);
    expect((await storedMaps(store)).keys, ['$bob|broken']);

    await queue.dispose();
  });

  test('remove deletes an unreadable record and gives null', () async {
    await store.put({
      'broken': {'sha256': 'broken'},
    });
    final queue = queueWith(onError: (_, _) {});

    expect(await queue.remove('broken'), isNull);
    expect(await storedMaps(store), isEmpty);

    await queue.dispose();
  });

  test('watch and watchPending end once the queue is disposed', () async {
    final queue = queueWith();
    final watched = queue.watch(sha).toList();
    final pending = queue.watchPending().toList();
    await Future<void>.delayed(Duration.zero);

    await queue.dispose();
    expect(await watched, [null]);
    expect(await pending, [isEmpty]);
  });

  test('watch emits the record, then each write of it', () async {
    final queue = queueWith();

    final statuses = expectLater(
      queue.watch(sha).map((r) => r?.status).distinct(),
      emitsInOrder([
        null,
        QueuedUploadStatus.pending,
        QueuedUploadStatus.delivered,
      ]),
    );
    await Future<void>.delayed(Duration.zero);
    await queue.upload(sha, serverSet: _a);
    await statuses;

    await queue.dispose();
  });

  test('watchPending drops a record once delivered', () async {
    final queue = queueWith();

    final pending = expectLater(
      queue.watchPending().map((records) => [for (final r in records) r.key]),
      emitsInOrder([
        isEmpty,
        [sha],
        emitsThrough(isEmpty),
      ]),
    );
    await Future<void>.delayed(Duration.zero);
    await queue.upload(sha, serverSet: _a);
    await pending;

    await queue.dispose();
  });

  test('watchPending covers every account, in the order queued', () async {
    fake.fail('https://a');
    final queue = queueWith();

    await queue.enqueue(sha, serverSet: _a, account: bob);
    await queue.enqueue(sha, serverSet: _a);
    await queue.enqueue(sha, serverSet: _a, account: alice);

    expect((await queue.watchPending().first).map((r) => r.account), [
      bob,
      null,
      alice,
    ]);

    await queue.dispose();
  });

  test('records are listed by creation, whatever the order they were written '
      'in', () async {
    fake.fail('https://b');
    var clock = 2000;
    UploadQueue newClockedQueue() => newQueue(
      cache: cache,
      store: store,
      httpClient: fake.client,
      now: () => clock,
    );
    List<String?> accountsOf(List<QueuedUpload> records) => [
      for (final r in records) r.account,
    ];
    const b = UrlSet.explicit(['https://b']);

    final before = newClockedQueue();
    await before.enqueue(sha, serverSet: b, account: bob);
    clock = 1000;
    await before.upload(sha, serverSet: _a, account: alice);
    await waitFor(
      before,
      sha,
      (r) => r.status == QueuedUploadStatus.delivered,
      account: alice,
    );
    expect(accountsOf(await before.watchPending().first), [bob]);
    await before.enqueue(sha, serverSet: b, account: alice);
    expect(accountsOf(await before.watchPending().first), [alice, bob]);
    await before.dispose();

    final after = newClockedQueue();
    expect(accountsOf(await after.watchPending().first), [alice, bob]);
    expect(accountsOf(await after.listAll()), [alice, bob]);
    await after.dispose();
  });

  test('watchPending gives no list for a push of a settled record', () async {
    final queue = queueWith();
    await queue.upload(sha, serverSet: _a);
    await waitFor(queue, sha, (r) => r.status == QueuedUploadStatus.delivered);

    final pending = queue.watchPending().toList();
    await queue.reupload(sha);
    await waitFor(queue, sha, (r) => r.attempts == 2);
    await queue.dispose();
    expect(await pending, [isEmpty]);
  });

  test('dispose waits for the writes the caller did not await', () async {
    final queue = queueWith();
    await queue.enqueue(sha, serverSet: _a);

    store.writeDelay = const Duration(milliseconds: 20);
    unawaited(queue.reupload(sha, server: 'https://b'));
    await queue.dispose();
    expect((await storedRecord(store, sha))!.servers, [
      'https://a',
      'https://b',
    ]);
  });

  test('records survive a restart, settled ones included', () async {
    fake.fail('https://b');
    final first = queueWith();
    await first.enqueue(sha, serverSet: _a, account: alice);
    await first.enqueue(sha, serverSet: const UrlSet.explicit(['https://b']));
    await first.sync();
    await first.dispose();

    final second = queueWith();
    final all = await second.listAll();
    expect(all.map((r) => r.status), [
      QueuedUploadStatus.delivered,
      QueuedUploadStatus.pending,
    ]);
    expect(all.last.lastErrors.keys, ['https://b']);

    await second.dispose();
  });
}
