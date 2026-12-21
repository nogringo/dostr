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

  UploadQueue queueWith({
    Duration initialBackoff = const Duration(milliseconds: 1),
    FakeAccounts? accounts,
  }) => newQueue(
    cache: cache,
    store: store,
    httpClient: fake.client,
    accounts: accounts,
    initialBackoff: initialBackoff,
  );

  test('upload persists at once and delivers once every server acks', () async {
    fake.ackAll(['https://a', 'https://b']);
    final queue = queueWith();

    final record = await queue.upload(
      sha,
      serverSet: const UrlSet.explicit(['https://a', 'https://b']),
    );
    expect(record.status, QueuedUploadStatus.pending);

    final delivered = await waitFor(
      queue,
      sha,
      (r) => r.status == QueuedUploadStatus.delivered,
    );
    expect(delivered.ackedServers, unorderedEquals(['https://a', 'https://b']));
    expect(delivered.lastErrors, isEmpty);
    expect(fake.calls.length, 1);
    expect(fake.calls.single.contentType, 'image/png');

    await queue.dispose();
  });

  test('partial success leaves the remaining servers pending', () async {
    fake
      ..ackAll(['https://a'])
      ..fail('https://b', error: 'quota exceeded');
    final queue = queueWith();

    await queue.upload(
      sha,
      serverSet: const UrlSet.explicit(['https://a', 'https://b']),
    );

    final pending = await waitFor(queue, sha, (r) => r.attempts >= 1);
    expect(pending.status, QueuedUploadStatus.pending);
    expect(pending.ackedServers, ['https://a']);
    expect(pending.remainingServers, ['https://b']);
    expect(pending.lastErrors['https://b'], contains('quota exceeded'));

    await queue.dispose();
  });

  test('retryNow only targets the remaining servers', () async {
    fake
      ..ackAll(['https://a'])
      ..fail('https://b');
    final queue = queueWith();

    await queue.upload(
      sha,
      serverSet: const UrlSet.explicit(['https://a', 'https://b']),
    );
    await waitFor(queue, sha, (r) => r.attempts >= 1);

    fake.ackAll(['https://b']);
    await Future.delayed(const Duration(milliseconds: 10));
    await queue.retryNow();
    final delivered = await waitFor(
      queue,
      sha,
      (r) => r.status == QueuedUploadStatus.delivered,
    );

    expect(delivered.ackedServers, unorderedEquals(['https://a', 'https://b']));
    expect(fake.calls.last.servers, ['https://b']);

    await queue.dispose();
  });

  test('reupload pushes to every server until each answers', () async {
    fake.ackAll(['https://a', 'https://b']);
    final queue = queueWith();

    await queue.upload(
      sha,
      serverSet: const UrlSet.explicit(['https://a', 'https://b']),
    );
    final delivered = await waitFor(
      queue,
      sha,
      (r) => r.status == QueuedUploadStatus.delivered,
    );

    fake.responders.clear();
    fake
      ..ackAll(['https://a'])
      ..fail('https://b', error: 'temporary glitch');
    await queue.reupload(sha);

    final after = await waitFor(
      queue,
      sha,
      (r) => r.attempts > delivered.attempts,
    );
    expect(
      after.ackedServers,
      unorderedEquals(['https://a', 'https://b']),
      reason: 'past acks are monotonic',
    );
    expect(after.status, QueuedUploadStatus.delivered);
    expect(after.deliveredAt, delivered.deliveredAt);
    expect(after.lastErrors, {
      'https://b': 'ClientException: temporary glitch',
    });
    expect(after.forcedServers, ['https://b']);
    expect(
      fake.calls.last.servers,
      unorderedEquals(['https://a', 'https://b']),
    );
    expect(await pinsOf(cache, sha), {holder});
    expect((await queue.sync()).failed.single.forcedServers, ['https://b']);

    fake.ackAll(['https://b']);
    final report = await queue.sync();
    expect(report.delivered.single.forcedServers, isNull);
    expect(report.delivered.single.lastErrors, isEmpty);
    expect(fake.calls.last.servers, ['https://b']);
    expect(await pinsOf(cache, sha), isEmpty);

    await queue.dispose();
  });

  test('reupload(sha, server:) adds a new server and pushes to it', () async {
    fake.ackAll(['https://a']);
    final queue = queueWith();

    await queue.upload(sha, serverSet: const UrlSet.explicit(['https://a']));
    await waitFor(queue, sha, (r) => r.status == QueuedUploadStatus.delivered);

    fake.fail('https://c');
    await queue.reupload(sha, server: 'https://C/');

    final withC = await waitFor(
      queue,
      sha,
      (r) => r.servers.contains('https://c') && r.attempts >= 2,
    );
    expect(withC.servers, ['https://a', 'https://c']);
    expect(
      withC.status,
      QueuedUploadStatus.pending,
      reason: 'a new server owed the blob reopens the record',
    );
    expect(withC.ackedServers, ['https://a']);
    expect(withC.remainingServers, ['https://c']);
    expect(fake.calls.last.servers, ['https://c']);
    expect(await pinsOf(cache, sha), {holder});

    await queue.dispose();
  });

  test('a reupload to another server leaves the one being sent', () async {
    fake.ackAll(['https://a', 'https://b']);
    final queue = queueWith();
    await queue.upload(
      sha,
      serverSet: const UrlSet.explicit(['https://a', 'https://b']),
    );
    await waitFor(queue, sha, (r) => r.status == QueuedUploadStatus.delivered);
    final before = fake.uploads.length;

    final uploading = Completer<void>();
    fake.beforeUpload = (server) async {
      if (server == 'https://a') await uploading.future;
    };
    await queue.reupload(sha, server: 'https://a');
    while (fake.uploads.length == before) {
      await Future.delayed(const Duration(milliseconds: 5));
    }
    await queue.reupload(sha, server: 'https://b');
    uploading.complete();
    await waitFor(queue, sha, (r) => r.forcedServers == null);
    expect(
      [for (final upload in fake.uploads.skip(before)) upload.url.origin],
      ['https://a', 'https://b'],
    );

    await queue.dispose();
  });

  test('reupload(sha, server:) of an acked server keeps the ack', () async {
    fake.ackAll(['https://a']);
    final queue = queueWith();

    await queue.upload(sha, serverSet: const UrlSet.explicit(['https://a']));
    final delivered = await waitFor(
      queue,
      sha,
      (r) => r.status == QueuedUploadStatus.delivered,
    );

    fake.responders.clear();
    fake.fail('https://a');
    await queue.reupload(sha, server: 'https://a');

    final after = await waitFor(
      queue,
      sha,
      (r) => r.attempts > delivered.attempts,
    );
    expect(after.ackedServers, ['https://a']);
    expect(after.status, QueuedUploadStatus.delivered);
    expect(after.deliveredAt, delivered.deliveredAt);
    expect(after.lastErrors, {
      'https://a': 'ClientException: connection refused',
    });
    expect(after.forcedServers, ['https://a']);
    expect(fake.calls.last.servers, ['https://a']);

    await queue.dispose();
  });

  test('reupload(sha, server:) keeps the push an earlier one owes', () async {
    fake.ackAll(['https://a', 'https://b']);
    final queue = queueWith(initialBackoff: const Duration(minutes: 5));

    await queue.enqueue(
      sha,
      serverSet: const UrlSet.explicit(['https://a', 'https://b']),
    );
    await queue.sync();

    fake.fail('https://b');
    await queue.reupload(sha);
    final owed = await waitFor(queue, sha, (r) => r.attempts == 2);
    expect(owed.forcedServers, ['https://b']);

    final pushed = await queue.reupload(sha, server: 'https://a');
    expect(pushed!.forcedServers, ['https://b', 'https://a']);
    await waitFor(queue, sha, (r) => r.attempts == 3);

    fake.ackAll(['https://b']);
    final report = await queue.sync();

    expect(report.delivered.single.forcedServers, isNull);
    expect(fake.calls.last.servers, ['https://b']);

    await queue.dispose();
  });

  test('reupload of a pending record retries what it owes too', () async {
    fake
      ..ackAll(['https://a'])
      ..answer('https://b', 500);
    final queue = queueWith(initialBackoff: const Duration(minutes: 5));

    await queue.upload(
      sha,
      serverSet: const UrlSet.explicit(['https://a', 'https://b']),
    );
    await waitFor(queue, sha, (r) => r.attempts == 1);

    fake.ackAll(['https://b', 'https://c']);
    await queue.reupload(sha, server: 'https://c');

    final delivered = await waitFor(
      queue,
      sha,
      (r) => r.status == QueuedUploadStatus.delivered,
    );
    expect(
      delivered.ackedServers,
      unorderedEquals(['https://a', 'https://b', 'https://c']),
    );
    expect(
      fake.calls.last.servers,
      unorderedEquals(['https://c', 'https://b']),
    );

    await queue.dispose();
  });

  test('reupload of a missing record gives null', () async {
    final queue = queueWith();

    expect(await queue.reupload(sha), isNull);
    expect(await queue.listAll(), isEmpty);

    await queue.dispose();
  });

  test('reupload rejects a server that is not a Blossom server url', () async {
    final queue = queueWith();
    await queue.enqueue(sha, serverSet: const UrlSet.explicit(['https://a']));

    expect(() => queue.reupload(sha, server: 'wss://a'), throwsArgumentError);

    await queue.dispose();
  });

  test('enqueue checks its arguments before storing anything', () async {
    final queue = queueWith();

    for (final (hash, servers) in [
      ('A' * 64, const UrlSet.explicit(['https://a'])),
      ('a' * 63, const UrlSet.explicit(['https://a'])),
      (sha, const UrlSet.explicit([])),
      (sha, const UrlSet.explicit(['wss://a', 'not a url'])),
    ]) {
      await expectLater(
        queue.enqueue(hash, serverSet: servers),
        throwsArgumentError,
      );
    }
    expect(await queue.listAll(), isEmpty);
    expect(await pinsOf(cache, sha), isEmpty);

    await queue.dispose();
  });

  test('enqueue throws when the blob is not in the cache', () async {
    final queue = queueWith();

    await expectLater(
      queue.enqueue('b' * 64, serverSet: const UrlSet.explicit(['https://a'])),
      throwsStateError,
    );

    await queue.dispose();
  });

  test('a second upload merges its servers and rearms the record', () async {
    fake
      ..ackAll(['https://a'])
      ..fail('https://b');
    final queue = queueWith();

    await queue.upload(sha, serverSet: const UrlSet.explicit(['https://a']));
    await waitFor(queue, sha, (r) => r.status == QueuedUploadStatus.delivered);
    expect(await pinsOf(cache, sha), isEmpty);

    final merged = await queue.upload(
      sha,
      serverSet: const UrlSet.explicit(['https://b']),
    );
    expect(merged.servers, ['https://a', 'https://b']);
    expect(merged.status, QueuedUploadStatus.pending);
    expect(await pinsOf(cache, sha), {holder});

    await queue.dispose();
  });

  test('a second upload keeps the content type of the first', () async {
    final queue = queueWith();

    await queue.enqueue(
      sha,
      serverSet: const UrlSet.explicit(['https://a']),
      contentType: 'image/webp',
    );
    final merged = await queue.enqueue(
      sha,
      serverSet: const UrlSet.explicit(['https://b']),
      contentType: 'text/plain',
    );
    expect(merged.contentType, 'image/webp');

    await queue.dispose();
  });

  test('server urls are normalized and deduplicated', () async {
    fake.ackAll(['https://blob.example']);
    final queue = queueWith();

    final record = await queue.upload(
      sha,
      serverSet: const UrlSet.explicit([
        'HTTPS://Blob.Example/',
        'https://blob.example',
        'wss://relay.example',
      ]),
    );
    expect(record.servers, ['https://blob.example']);
    await waitFor(queue, sha, (r) => r.status == QueuedUploadStatus.delivered);

    await queue.dispose();
  });

  test('a signing failure is recorded on the servers owed', () async {
    fake.ackAll(['https://a']);
    final accounts = FakeAccounts();
    accounts.signers[alice]!.error = StateError('no signer');
    final queue = queueWith(accounts: accounts);

    await queue.upload(
      sha,
      serverSet: const UrlSet.explicit(['https://a']),
      account: alice,
    );
    final r = await waitFor(queue, sha, (r) => r.attempts >= 1, account: alice);
    expect(r.status, QueuedUploadStatus.pending);
    expect(r.lastErrors['https://a'], contains('no signer'));
    expect(fake.calls, isEmpty);

    await queue.dispose();
  });

  test('dispose blocks further calls', () async {
    final queue = queueWith();
    await queue.dispose();

    expect(
      () => queue.upload(sha, serverSet: const UrlSet.explicit(['https://a'])),
      throwsStateError,
    );
    expect(() => queue.reupload(sha), throwsStateError);
    expect(() => queue.remove(sha), throwsStateError);
    expect(() => queue.sync(), throwsStateError);
    expect(() => queue.retryNow(), throwsStateError);
    expect(() => queue.clearLocalAccountData(account: alice), throwsStateError);
    expect(() => queue.clearAllLocalData(), throwsStateError);
    expect(() => queue.start(), throwsStateError);
  });

  test(
    'a blob gone from the cache fails the attempt without a request',
    () async {
      fake.ackAll(['https://a']);
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: const UrlSet.explicit(['https://a']));
      await cache.delete(sha);
      final report = await queue.sync();

      expect(report.failed.single.lastErrors, {
        'https://a': 'blob bytes missing from cache',
      });
      expect(fake.calls, isEmpty, reason: 'no request without the bytes');

      await queue.dispose();
    },
  );

  test('reupload throws once the blob left the cache', () async {
    fake.ackAll(['https://a']);
    final queue = queueWith();

    await queue.enqueue(sha, serverSet: const UrlSet.explicit(['https://a']));
    await queue.sync();
    await cache.delete(sha);

    await expectLater(queue.reupload(sha), throwsStateError);
    expect((await queue.get(sha))!.forcedServers, isNull);

    await queue.dispose();
  });

  test(
    'reupload leaves the record as it was if the blob goes meanwhile',
    () async {
      fake.ackAll(['https://a']);
      final evicting = _EvictedBeforePin();
      await evicting.put(blobBytes(), type: 'image/png');
      cache = evicting;
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: const UrlSet.explicit(['https://a']));
      await queue.sync();
      evicting.evict = true;

      await expectLater(queue.reupload(sha), throwsStateError);
      expect((await queue.get(sha))!.forcedServers, isNull);

      await queue.dispose();
    },
  );

  group('pins', () {
    test('pins on upload and unpins once delivered', () async {
      fake.ackAll(['https://a']);
      final queue = queueWith();
      expect(await pinsOf(cache, sha), isEmpty);

      await queue.upload(sha, serverSet: const UrlSet.explicit(['https://a']));
      expect(await pinsOf(cache, sha), {holder});

      await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
      );
      // The unpin follows the delivered write: dispose waits for it.
      await queue.dispose();
      expect(await pinsOf(cache, sha), isEmpty);
    });

    test('never touches a pin the caller holds', () async {
      await cache.pin(sha);
      fake.ackAll(['https://a']);
      final queue = queueWith();

      await queue.upload(sha, serverSet: const UrlSet.explicit(['https://a']));
      await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
      );
      await queue.dispose();

      expect(await pinsOf(cache, sha), {BlossomCache.defaultHolder});
    });

    test('a caller pin applied after upload survives delivery', () async {
      fake.fail('https://a');
      final queue = queueWith();

      await queue.upload(sha, serverSet: const UrlSet.explicit(['https://a']));
      await waitFor(queue, sha, (r) => r.attempts == 1);
      await cache.pin(sha);
      fake.ackAll(['https://a']);
      await queue.sync();
      await queue.dispose();

      expect(await pinsOf(cache, sha), {BlossomCache.defaultHolder});
    });

    test('pins under the holder the queue is given', () async {
      final queue = UploadQueue(
        cache: cache,
        store: store,
        httpClient: fake.client,
        accounts: FakeAccounts(),
        pinHolder: 'blossom_upload_queue_shim:blob_uploads',
      );

      await queue.enqueue(
        sha,
        serverSet: const UrlSet.explicit(['https://a']),
        account: alice,
      );
      expect(await pinsOf(cache, sha), {
        'blossom_upload_queue_shim:blob_uploads:$alice',
      });

      await queue.dispose();
    });

    test('a write the store refuses gives the new pin back', () async {
      final queue = UploadQueue(
        cache: cache,
        store: _RefusingStore(),
        httpClient: fake.client,
        accounts: FakeAccounts(),
      );

      await expectLater(
        queue.enqueue(
          sha,
          serverSet: const UrlSet.explicit(['https://a']),
          account: alice,
        ),
        throwsStateError,
      );
      expect(await pinsOf(cache, sha), isEmpty);

      await queue.dispose();
    });
  });

  group('signing setup', () {
    test('an account needs accounts', () async {
      final queue = UploadQueue(
        cache: cache,
        store: store,
        httpClient: fake.client,
      );

      await expectLater(
        queue.enqueue(
          sha,
          serverSet: const UrlSet.explicit(['https://a']),
          account: alice,
        ),
        throwsStateError,
      );
      expect(await queue.listAll(), isEmpty);

      await queue.dispose();
    });

    test('no account needs a signerFactory', () async {
      final queue = newQueue(
        cache: cache,
        store: store,
        httpClient: fake.client,
        throwawayKeys: false,
      );

      await expectLater(
        queue.enqueue(sha, serverSet: const UrlSet.explicit(['https://a'])),
        throwsStateError,
      );
      expect(await queue.listAll(), isEmpty);

      await queue.dispose();
    });

    test('rejects maxConcurrentUploads below 1', () {
      expect(
        () => UploadQueue(cache: cache, store: store, maxConcurrentUploads: 0),
        throwsArgumentError,
      );
    });
  });
}

class _RefusingStore extends MemoryUploadQueueStore {
  @override
  Future<void> put(Map<String, Map<String, Object?>> records) async =>
      throw StateError('write refused');
}

/// Removes a blob right before pinning it, as an eviction between a check
/// and the pin would.
class _EvictedBeforePin extends MemoryBlossomCache {
  var evict = false;

  @override
  Future<bool> pin(
    String sha256, {
    String by = BlossomCache.defaultHolder,
  }) async {
    if (evict) await delete(sha256);
    return super.pin(sha256, by: by);
  }
}
