import 'dart:async';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:dostr_upload_queue/dostr_upload_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

import 'support/fake_accounts.dart';
import 'support/fake_blossom.dart';
import 'support/helpers.dart';

void main() {
  late MemoryUploadQueueStore store;
  late BlossomCache cache;
  late FakeBlossom fake;

  setUp(() async {
    store = MemoryUploadQueueStore();
    cache = await openCache();
    fake = FakeBlossom();
  });

  UploadQueue queueWith(FakeServerLists? lists) => newQueue(
    cache: cache,
    store: store,
    httpClient: fake.client,
    serverListFn: lists?.fn,
    initialBackoff: const Duration(minutes: 5),
  );

  test('a set to look up is stored and pinned without a lookup', () async {
    final lists = FakeServerLists()..gate = Completer<void>();
    fake.ackAll(['https://a']);
    final queue = queueWith(lists);

    final record = await queue.enqueue(sha, serverSet: UrlSet.blossom(alice));
    expect(record.status, QueuedUploadStatus.pending);
    expect(record.servers, isEmpty);
    expect(record.pendingServerSet, isA<BlossomUrls>());
    expect(lists.calls, isEmpty);
    expect(await pinsOf(cache, sha), {holder});

    lists
      ..servers(alice, ['https://A/'])
      ..gate!.complete();
    final report = await queue.sync();
    final delivered = report.delivered.single;
    expect(delivered.servers, ['https://a']);
    expect(delivered.pendingServerSet, isNull);
    expect(fake.calls.single.servers, ['https://a']);
    expect((await cache.head(sha))!.pinned, isFalse);

    await queue.dispose();
  });

  test('an unavailable lookup backs off and is retried', () async {
    final lists = FakeServerLists();
    fake.ackAll(['https://a']);
    final queue = queueWith(lists);

    await queue.enqueue(sha, serverSet: UrlSet.blossom(alice));
    final first = await queue.sync();
    final waiting = first.failed.single;
    expect(waiting.resolutionAttempts, 1);
    expect(waiting.resolutionError, contains('offline'));
    expect(waiting.attempts, 0);
    expect(fake.calls, isEmpty);

    await queue.retryNow();
    await Future.delayed(const Duration(milliseconds: 20));
    expect(lists.calls, hasLength(1), reason: 'the lookup backs off');

    lists.servers(alice, ['https://a']);
    final second = await queue.sync();
    final delivered = second.delivered.single;
    expect(delivered.resolutionAttempts, 0);
    expect(delivered.resolutionError, isNull);

    await queue.dispose();
  });

  test('a lookup that throws is retried like an unavailable one', () async {
    var fail = true;
    final queue = newQueue(
      cache: cache,
      store: store,
      httpClient: (fake..ackAll(['https://a'])).client,
      serverListFn: (pubkey, kind) async {
        if (fail) throw StateError('relay pool closed');
        return const UrlListLookup.found(['https://a']);
      },
    );

    await queue.enqueue(sha, serverSet: UrlSet.blossom(alice));
    final first = await queue.sync();
    expect(first.failed.single.resolutionError, contains('relay pool closed'));

    fail = false;
    expect((await queue.sync()).delivered, hasLength(1));

    await queue.dispose();
  });

  test('falls back to default servers without a server list', () async {
    final lists = FakeServerLists()
      ..set(alice, UrlListKind.blossom, const UrlListLookup.notFound());
    fake.ackAll(['https://default']);
    final queue = queueWith(lists);

    await queue.enqueue(
      sha,
      serverSet: UrlSet.fallback([
        UrlSet.blossom(alice),
        const UrlSet.explicit(['https://default']),
      ]),
    );
    final report = await queue.sync();
    expect(report.delivered.single.servers, ['https://default']);

    await queue.dispose();
  });

  test('a set yielding no server stays pending and is retried', () async {
    final lists = FakeServerLists()
      ..set(alice, UrlListKind.blossom, const UrlListLookup.notFound());
    fake.ackAll(['https://a']);
    final queue = queueWith(lists);

    await queue.enqueue(sha, serverSet: UrlSet.blossom(alice));
    final first = await queue.sync();
    expect(
      first.failed.single.resolutionError,
      'server set resolved to no server',
    );
    expect(first.failed.single.pendingServerSet, isNotNull);
    expect(fake.calls, isEmpty);

    lists.servers(alice, ['https://a']);
    final second = await queue.sync();
    expect(second.delivered.single.servers, ['https://a']);

    await queue.dispose();
  });

  test('a list of urls that are not servers yields no server', () async {
    final lists = FakeServerLists()..servers(alice, ['wss://relay', '']);
    final queue = queueWith(lists);

    await queue.enqueue(sha, serverSet: UrlSet.blossom(alice));
    final report = await queue.sync();
    expect(
      report.failed.single.resolutionError,
      'server set resolved to no server',
    );

    await queue.dispose();
  });

  test('freezes the servers at the first resolution', () async {
    final lists = FakeServerLists()..servers(alice, ['https://a']);
    fake.fail('https://a');
    final queue = queueWith(lists);

    await queue.enqueue(sha, serverSet: UrlSet.blossom(alice));
    await queue.sync();
    lists.servers(alice, ['https://b']);
    final report = await queue.sync();

    expect(report.failed.single.servers, ['https://a']);
    expect(fake.calls.map((c) => c.servers), [
      ['https://a'],
      ['https://a'],
    ]);
    expect(lists.calls, ['blossom|$alice']);

    await queue.dispose();
  });

  test('a union with explicit servers resolves as a whole', () async {
    final lists = FakeServerLists()..servers(alice, ['https://b', 'https://a']);
    fake.ackAll(['https://a', 'https://b']);
    final queue = queueWith(lists);

    final record = await queue.enqueue(
      sha,
      serverSet: UrlSet.union([
        const UrlSet.explicit(['https://a']),
        UrlSet.blossom(alice),
      ]),
    );
    expect(record.servers, isEmpty);

    final report = await queue.sync();
    expect(report.delivered.single.servers, ['https://a', 'https://b']);

    await queue.dispose();
  });

  test('a set without lookup resolves at enqueue time', () async {
    final queue = queueWith(null);

    final record = await queue.enqueue(
      sha,
      serverSet: const UrlSet.fallback([
        UrlSet.explicit([]),
        UrlSet.explicit(['https://b']),
      ]),
    );
    expect(record.servers, ['https://b']);
    expect(record.pendingServerSet, isNull);

    await queue.dispose();
  });

  test('two sets queued before a lookup are resolved together', () async {
    final lists = FakeServerLists()
      ..servers(alice, ['https://a'])
      ..servers(bob, ['https://b']);
    fake.ackAll(['https://a', 'https://b']);
    final queue = queueWith(lists);

    await queue.enqueue(sha, serverSet: UrlSet.blossom(alice));
    final joined = await queue.enqueue(sha, serverSet: UrlSet.blossom(bob));
    await queue.enqueue(sha, serverSet: UrlSet.blossom(bob));
    expect(
      joined.pendingServerSet,
      UrlSet.union([UrlSet.blossom(alice), UrlSet.blossom(bob)]),
    );
    expect(
      (await queue.get(sha))!.pendingServerSet,
      joined.pendingServerSet,
      reason: 'a set is not named twice',
    );

    final report = await queue.sync();
    expect(
      report.delivered.single.servers,
      unorderedEquals(['https://a', 'https://b']),
    );

    await queue.dispose();
  });

  test('a set changed during its lookup is looked up again', () async {
    final lists = FakeServerLists()
      ..servers(alice, ['https://a'])
      ..servers(bob, ['https://b'])
      ..gate = Completer<void>();
    fake.ackAll(['https://a', 'https://b']);
    final queue = queueWith(lists);

    await queue.upload(sha, serverSet: UrlSet.blossom(alice));
    while (lists.calls.isEmpty) {
      await Future.delayed(const Duration(milliseconds: 5));
    }
    await queue.upload(sha, serverSet: UrlSet.blossom(bob));
    while (!lists.calls.contains('blossom|$bob')) {
      await Future.delayed(const Duration(milliseconds: 5));
    }
    lists.gate!.complete();

    final delivered = await waitFor(
      queue,
      sha,
      (r) => r.status == QueuedUploadStatus.delivered,
    );
    expect(delivered.servers, unorderedEquals(['https://a', 'https://b']));
    expect(delivered.resolutionAttempts, 0);

    await queue.dispose();
  });

  group('while the lookup does not conclude', () {
    const known = UrlSet.explicit(['https://known']);
    late FakeServerLists lists;
    late UploadQueue queue;

    List<List<String>> serversOfCalls() => [
      for (final call in fake.calls) call.servers,
    ];

    Future<void> settle() => Future.delayed(const Duration(milliseconds: 30));

    setUp(() {
      lists = FakeServerLists();
      fake.ackAll(['https://known', 'https://found']);
      queue = queueWith(lists);
    });
    tearDown(() => queue.dispose());

    test('servers added after the set get the blob at once', () async {
      lists
        ..gate = Completer<void>()
        ..servers(alice, ['https://known', 'https://found']);
      await queue.upload(sha, serverSet: UrlSet.blossom(alice));
      await queue.upload(sha, serverSet: known);
      final sent = await waitFor(queue, sha, (r) => r.ackedServers.isNotEmpty);
      expect(sent.ackedServers, ['https://known']);
      expect(sent.status, QueuedUploadStatus.pending);
      expect(sent.pendingServerSet, UrlSet.blossom(alice));
      expect(await pinsOf(cache, sha), {holder});

      lists.gate!.complete();
      final delivered = await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
      );
      expect(delivered.servers, ['https://known', 'https://found']);
      expect(serversOfCalls(), [
        ['https://known'],
        ['https://found'],
      ]);
      expect(lists.calls, ['blossom|$alice']);
      expect(await pinsOf(cache, sha), isEmpty);
    });

    test('servers added before the set are tried again at once', () async {
      fake.answer('https://known', 500);
      await queue.upload(sha, serverSet: known);
      await waitFor(queue, sha, (r) => r.attempts == 1);

      fake.ackAll(['https://known']);
      lists.gate = Completer<void>();
      await queue.upload(sha, serverSet: UrlSet.blossom(alice));
      final sent = await waitFor(queue, sha, (r) => r.ackedServers.isNotEmpty);
      expect(sent.pendingServerSet, UrlSet.blossom(alice));
    });

    test('reupload pushes to its server at once', () async {
      lists.gate = Completer<void>();
      await queue.upload(sha, serverSet: UrlSet.blossom(alice));
      await queue.reupload(sha, server: 'https://known');
      final sent = await waitFor(queue, sha, (r) => r.ackedServers.isNotEmpty);
      expect(sent.forcedServers, isNull);
      expect(sent.status, QueuedUploadStatus.pending);
    });

    test('what is sent meanwhile leaves its backoff as is', () async {
      await queue.upload(sha, serverSet: UrlSet.blossom(alice));
      final waiting = await waitFor(
        queue,
        sha,
        (r) => r.resolutionAttempts == 1,
      );

      await queue.upload(sha, serverSet: known);
      final sent = await waitFor(queue, sha, (r) => r.attempts == 1);
      await queue.retryNow();
      await settle();
      expect(sent.nextResolutionAt, waiting.nextResolutionAt);
      expect(sent.onlineFailures, 0);
      expect(sent.failingSince, isNull);
      expect(lists.calls, hasLength(1));
      expect(serversOfCalls(), [
        ['https://known'],
      ]);
    });

    test('an unavailable lookup leaves the backoff of the servers', () async {
      fake.answer('https://known', 500);
      lists.gate = Completer<void>();
      await queue.upload(sha, serverSet: known);
      await queue.upload(sha, serverSet: UrlSet.blossom(alice));
      await settle();
      final failed = (await queue.get(sha))!;
      expect(failed.lastErrors, isNotEmpty);
      final calls = fake.calls.length;

      lists.gate!.complete();
      final record = await waitFor(
        queue,
        sha,
        (r) => r.resolutionAttempts == 1,
      );
      expect(record.nextAttemptAt, failed.nextAttemptAt);
      await queue.retryNow();
      await settle();
      expect(fake.calls, hasLength(calls));
    });

    test('the servers found start over from the first backoff', () async {
      fake
        ..answer('https://known', 500)
        ..answer('https://found', 500);
      lists
        ..gate = Completer<void>()
        ..servers(alice, ['https://found']);
      await queue.upload(sha, serverSet: UrlSet.blossom(alice));
      await queue.upload(sha, serverSet: known);
      final before = await waitFor(queue, sha, (r) => r.onlineFailures == 1);
      await settle();

      lists.gate!.complete();
      final after = await waitFor(queue, sha, (r) => r.attempts == 2);
      expect(after.lastErrors, hasLength(2));
      expect(after.onlineFailures, 1);
      expect(after.failingSince, greaterThan(before.failingSince!));
    });

    test('the servers found get the blob once the upload ends', () async {
      final uploading = Completer<void>();
      fake.beforeUpload = (server) async {
        if (server == 'https://known') await uploading.future;
      };
      lists
        ..gate = Completer<void>()
        ..servers(alice, ['https://known', 'https://found']);
      await queue.upload(sha, serverSet: UrlSet.blossom(alice));
      await queue.upload(sha, serverSet: known);
      while (fake.uploads.isEmpty) {
        await Future.delayed(const Duration(milliseconds: 5));
      }
      lists.gate!.complete();
      await waitFor(queue, sha, (r) => r.servers.length == 2);

      uploading.complete();
      await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
      );
      expect(serversOfCalls(), [
        ['https://known'],
        ['https://found'],
      ]);
    });

    test('a lookup that finds no other server sends nothing more', () async {
      fake.answer('https://known', 500);
      final uploading = Completer<void>();
      fake.beforeUpload = (_) => uploading.future;
      lists
        ..gate = Completer<void>()
        ..servers(alice, ['https://known']);
      await queue.upload(sha, serverSet: UrlSet.blossom(alice));
      await queue.upload(sha, serverSet: known);
      while (fake.uploads.isEmpty) {
        await Future.delayed(const Duration(milliseconds: 5));
      }
      lists.gate!.complete();
      await waitFor(queue, sha, (r) => r.pendingServerSet == null);
      uploading.complete();
      await waitFor(queue, sha, (r) => r.attempts == 1);
      await settle();
      expect(fake.uploads, hasLength(1));
    });

    test('sync sends to the known servers and waits for the others', () async {
      await queue.enqueue(sha, serverSet: UrlSet.blossom(alice));
      await queue.enqueue(sha, serverSet: known);
      final first = (await queue.sync()).failed.single;
      expect(first.ackedServers, ['https://known']);
      expect(first.resolutionAttempts, 1);

      lists
        ..gate = Completer<void>()
        ..servers(alice, ['https://found']);
      final syncing = queue.sync();
      await settle();
      lists.gate!.complete();
      final second = (await syncing).delivered.single;
      expect(second.ackedServers, ['https://known', 'https://found']);
      expect(serversOfCalls(), [
        ['https://known'],
        ['https://found'],
      ]);
    });

    test('sync joins the lookup in flight, which remove ends', () async {
      lists.gate = Completer<void>();
      await queue.upload(sha, serverSet: UrlSet.blossom(alice));
      await settle();
      final pending = await queue.sync(timeout: Duration.zero);
      expect(pending.unfinished, hasLength(1));

      final syncing = queue.sync();
      await settle();
      await queue.remove(sha);
      final report = await syncing.timeout(const Duration(seconds: 1));
      expect(report.failed, isEmpty);
      expect(lists.calls, hasLength(1));
    });

    test('a set removed then queued again is looked up again', () async {
      lists.gate = Completer<void>();
      await queue.upload(sha, serverSet: UrlSet.blossom(alice));
      await settle();
      await queue.remove(sha);

      lists
        ..gate = null
        ..servers(alice, ['https://found']);
      await queue.upload(sha, serverSet: UrlSet.blossom(alice));
      await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
      );
    });
  });

  test('a new set on a delivered record reopens it', () async {
    final lists = FakeServerLists()..servers(alice, ['https://b']);
    fake.ackAll(['https://a', 'https://b']);
    final queue = queueWith(lists);

    await queue.enqueue(sha, serverSet: const UrlSet.explicit(['https://a']));
    await queue.sync();

    final reopened = await queue.enqueue(sha, serverSet: UrlSet.blossom(alice));
    expect(reopened.status, QueuedUploadStatus.pending);
    expect(await pinsOf(cache, sha), {holder});

    final report = await queue.sync();
    final delivered = report.delivered.single;
    expect(delivered.servers, ['https://a', 'https://b']);
    expect(fake.calls.last.servers, ['https://b']);
    expect((await cache.head(sha))!.pinned, isFalse);

    await queue.dispose();
  });

  test('a set already covered by acks delivers without uploading', () async {
    final lists = FakeServerLists()..servers(alice, ['https://a']);
    fake.ackAll(['https://a']);
    final queue = queueWith(lists);

    await queue.enqueue(sha, serverSet: const UrlSet.explicit(['https://a']));
    await queue.sync();
    await queue.enqueue(sha, serverSet: UrlSet.blossom(alice));
    final report = await queue.sync();

    expect(report.delivered.single.status, QueuedUploadStatus.delivered);
    expect(fake.calls, hasLength(1));
    expect((await cache.head(sha))!.pinned, isFalse);

    await queue.dispose();
  });

  test('a set to look up survives a restart', () async {
    fake.ackAll(['https://a']);
    final first = queueWith(FakeServerLists());
    await first.enqueue(sha, serverSet: UrlSet.blossom(alice));
    await first.sync();
    await first.dispose();

    final second = queueWith(FakeServerLists()..servers(alice, ['https://a']));
    final report = await second.sync();
    expect(report.delivered.single.servers, ['https://a']);

    await second.dispose();
  });

  test('dispose abandons a resolution waiting on a lookup', () async {
    final lists = FakeServerLists()..gate = Completer<void>();
    final queue = queueWith(lists);

    await queue.upload(sha, serverSet: UrlSet.blossom(alice));
    while (lists.calls.isEmpty) {
      await Future.delayed(const Duration(milliseconds: 5));
    }
    await queue.dispose().timeout(const Duration(seconds: 1));

    final record = (await storedRecord(store, sha))!;
    expect(record.pendingServerSet, isA<BlossomUrls>());
    expect(record.resolutionAttempts, 0);
    lists.gate!.complete();
  });

  test('a set to look up needs a serverListFn', () async {
    final queue = queueWith(null);

    await expectLater(
      queue.enqueue(sha, serverSet: UrlSet.blossom(alice)),
      throwsStateError,
    );
    expect(await queue.listAll(), isEmpty);

    await queue.dispose();
  });

  test('rejects sets with no server or with relay lists', () async {
    final queue = queueWith(FakeServerLists());

    for (final serverSet in [
      const UrlSet.explicit([]),
      const UrlSet.explicit(['', ' /', 'wss://relay']),
      const UrlSet.fallback([UrlSet.explicit([]), UrlSet.union([])]),
      UrlSet.dm(alice),
      UrlSet.fallback([UrlSet.blossom(alice), UrlSet.outbox(alice)]),
    ]) {
      await expectLater(
        queue.enqueue(sha, serverSet: serverSet),
        throwsArgumentError,
        reason: '$serverSet',
      );
    }
    expect(await queue.listAll(), isEmpty);
    expect((await cache.head(sha))!.pinned, isFalse);

    await queue.dispose();
  });
}
