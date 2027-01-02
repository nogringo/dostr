import 'dart:async';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:dostr_upload_queue/dostr_upload_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

import 'support/fake_blossom.dart';
import 'support/helpers.dart';

const _fast = 'https://fast';
const _slow = 'https://slow';
const _dead = 'https://dead';
const _both = UrlSet.explicit([_slow, _fast]);

void main() {
  late BlossomCache cache;
  late FakeBlossom fake;
  late UploadQueue queue;
  late Completer<void> slow;
  late int clock;

  UploadQueue queueWith({
    int maxConcurrentUploads = 1,
    int? mirrorMinSize,
    Stream<bool>? onlineSignal,
    UploadQueueStore? store,
    Duration initialBackoff = const Duration(seconds: 30),
  }) => newQueue(
    cache: cache,
    store: store ?? MemoryUploadQueueStore(),
    httpClient: fake.client,
    maxConcurrentUploads: maxConcurrentUploads,
    mirrorMinSize: mirrorMinSize,
    onlineSignal: onlineSignal,
    initialBackoff: initialBackoff,
    now: () => clock,
  );

  Future<void> holdSlow(String server) async {
    if (server == _slow) await slow.future;
  }

  setUp(() async {
    clock = 1700000000000;
    cache = await openCache();
    slow = Completer();
    fake = FakeBlossom()
      ..ackAll([_fast, _slow])
      ..beforeUpload = holdSlow;
    queue = queueWith();
  });

  tearDown(() => queue.dispose());

  List<String?> sentTo(String server) => [
    for (final upload in fake.uploads)
      if (upload.url.origin == server) upload.headers['x-sha-256'],
  ];

  Future<void> uploadAll(List<String> hashes, {UrlSet to = _both}) async {
    for (final hash in hashes) {
      await queue.enqueue(hash, serverSet: to);
    }
    await queue.retryNow();
  }

  Future<void> settle() => Future.delayed(const Duration(milliseconds: 30));

  Future<void> allDelivered(List<String> hashes) async {
    for (final hash in hashes) {
      await waitFor(
        queue,
        hash,
        (r) => r.status == QueuedUploadStatus.delivered,
      );
    }
  }

  test('holds back no other, nor gets more blobs at once', () async {
    queue = queueWith(maxConcurrentUploads: 2);
    final hashes = await putBlobs(cache, 8);
    await uploadAll(hashes);

    await waitFor(queue, hashes.last, (r) => r.ackedServers.isNotEmpty);
    await settle();
    expect(sentTo(_fast), hashes);
    expect(sentTo(_slow), hashes.take(2));

    slow.complete();
    await allDelivered(hashes);
    expect(sentTo(_slow), hashes);
    expect(sentTo(_fast), hashes, reason: 'none is sent twice');
    expect((await queue.get(hashes.last))!.attempts, 1);
  });

  test('holds back no retry to another', () async {
    fake.answer(_fast, 500);
    final [first, second] = await putBlobs(cache, 2);
    await uploadAll([first, second]);

    final failed = await waitFor(queue, second, (r) => r.attempts == 1);
    expect(failed.lastErrors, {_fast: 'HTTP 500'});
    expect(failed.nextAttemptAt, failed.deniedUntil[_fast]);

    await queue.retryNow();
    await settle();
    expect(sentTo(_fast), [first, second], reason: 'it waits its backoff');

    fake.ackAll([_fast]);
    clock = failed.nextAttemptAt;
    await queue.retryNow();
    final sent = await waitFor(queue, second, (r) => r.ackedServers.isNotEmpty);
    expect(sent.ackedServers, [_fast]);
    expect(sent.status, QueuedUploadStatus.pending);
    expect(sentTo(_slow), [first]);

    slow.complete();
    await allDelivered([second]);
    expect(sentTo(_slow), [first, second]);
  });

  test('does not put off another whose wait is over when it fails', () async {
    fake.answer(_fast, 503);
    final [first, second] = await putBlobs(cache, 2);
    await uploadAll([first], to: const UrlSet.explicit([_slow]));
    await uploadAll([second]);
    final failed = await waitFor(queue, second, (r) => r.attempts == 1);

    clock = failed.nextAttemptAt;
    fake
      ..answer(_slow, 503)
      ..ackAll([_fast]);
    slow.complete();
    final both = await waitFor(queue, second, (r) => r.lastErrors.length == 2);
    expect(both.nextAttemptAt, greaterThan(clock));

    await queue.retryNow();
    await waitFor(queue, second, (r) => r.ackedServers.contains(_fast));
  });

  test('a call for the other retries it at once', () async {
    fake.answer(_fast, 500);
    final [first, second] = await putBlobs(cache, 2);
    await uploadAll([first, second]);
    await waitFor(queue, second, (r) => r.attempts == 1);

    fake.ackAll([_fast]);
    await queue.upload(second, serverSet: const UrlSet.explicit([_fast]));
    await waitFor(queue, second, (r) => r.ackedServers.isNotEmpty);
    expect(sentTo(_slow), [first]);
  });

  test('holds back no record of a dead one', () async {
    fake.answer(_dead, 503, headers: {'retry-after': '600'});
    final hashes = await putBlobs(cache, 3);
    await uploadAll(hashes, to: const UrlSet.explicit([_slow, _dead]));

    final skipped = await waitFor(
      queue,
      hashes.last,
      (r) => r.lastErrors.isNotEmpty,
    );
    expect(sentTo(_dead), hashes.take(1));
    expect(skipped.lastErrors, {_dead: 'HTTP 503'});
    expect(skipped.attempts, 0);
    expect(skipped.failingAttempts, 1);
    expect(skipped.nextAttemptAt, clock + 600000);

    fake.ackAll([_dead]);
    clock = skipped.nextAttemptAt;
    await queue.retryNow();
    await waitFor(queue, hashes.last, (r) => r.ackedServers.isNotEmpty);
    expect(sentTo(_slow), hashes.take(1));
  });

  test('a server that failed before the wait is retried too', () async {
    fake.answer(_dead, 503);
    final [first, second, third] = await putBlobs(cache, 3);
    await uploadAll([first], to: const UrlSet.explicit([_dead]));
    await waitFor(queue, first, (r) => r.attempts == 1);
    await uploadAll([second, third], to: const UrlSet.explicit([_slow, _dead]));

    final skipped = await waitFor(queue, third, (r) => r.lastErrors.isNotEmpty);
    expect(skipped.nextAttemptAt, greaterThan(clock));
    expect(sentTo(_slow), [second]);
  });

  test('an answer before the wait does not tell it ran online', () async {
    final [first, second] = await putBlobs(cache, 2);
    await uploadAll([first, second]);
    await waitFor(queue, second, (r) => r.ackedServers.isNotEmpty);
    await settle();

    var answers = 0;
    fake.responders[_slow] = () => answers++ == 0
        ? http.Response('{}', 201)
        : throw http.ClientException('connection refused');
    slow.complete();
    final failed = await waitFor(queue, second, (r) => r.attempts == 1);
    expect(failed.lastErrors, {_slow: 'ClientException: connection refused'});
    expect(failed.failingSince, isNull);
  });

  test('going offline before the wait spares what is sent after', () async {
    final online = StreamController<bool>();
    queue = queueWith(onlineSignal: online.stream)..start();
    online.add(true);
    final [first, next, last] = await putBlobs(cache, 3);
    fake.beforeUpload = (_) => Completer<void>().future;
    await queue.upload(first, serverSet: const UrlSet.explicit([_slow]));
    await queue.upload(next, serverSet: const UrlSet.explicit([_slow]));
    await queue.upload(last, serverSet: _both);
    while (fake.uploads.length < 2) {
      await Future.delayed(const Duration(milliseconds: 5));
    }

    fake
      ..beforeUpload = ((_) => slow.future)
      ..answer(_slow, 500);
    online.add(false);
    final aborted = await waitFor(queue, last, (r) => r.attempts == 1);
    expect(aborted.lastErrors, {_fast: 'aborted: the device went offline'});
    expect(aborted.onlineFailures, 0);

    online.add(true);
    slow.complete();
    final failed = await waitFor(queue, last, (r) => r.onlineFailures == 1);
    expect(failed.lastErrors, containsPair(_slow, 'HTTP 500'));
    await online.close();
  });

  test('progress holds it at 0 until its turn', () async {
    final [first, second] = await putBlobs(cache, 2);
    final seen = <UploadProgress?>[];
    final watching = queue.watchProgress(second).listen(seen.add);
    await uploadAll([first, second]);
    await waitFor(queue, second, (r) => r.ackedServers.isNotEmpty);
    await settle();
    expect(seen.last!.sent, {_slow: 0, _fast: 1});

    slow.complete();
    await allDelivered([second]);
    await settle();
    expect(seen.last, isNull);
    expect(seen.skip(1).take(seen.length - 2), everyElement(isNotNull));
    await watching.cancel();
  });

  test('remove leaves its turn to the next', () async {
    final hashes = await putBlobs(cache, 3);
    await uploadAll(hashes);
    await waitFor(queue, hashes.last, (r) => r.ackedServers.isNotEmpty);

    await queue.remove(hashes[1]);
    slow.complete();
    await allDelivered([hashes.first, hashes.last]);
    expect(sentTo(_slow), [hashes.first, hashes.last]);
  });

  group('while it is being sent the blob', () {
    setUp(() {
      queue = queueWith(initialBackoff: const Duration(milliseconds: 50));
    });

    test('holds back no retry to another', () async {
      fake.answer(_fast, 503);
      await uploadAll([sha]);
      final failed = await waitFor(queue, sha, (r) => r.attempts == 1);
      expect(failed.lastErrors, {_fast: 'HTTP 503'});
      expect(failed.nextAttemptAt, greaterThan(clock));

      await queue.retryNow();
      await settle();
      expect(sentTo(_fast), [sha], reason: 'it waits its backoff');

      fake.ackAll([_fast]);
      clock = failed.nextAttemptAt;
      await queue.retryNow();
      final sent = await waitFor(queue, sha, (r) => r.ackedServers.isNotEmpty);
      expect(sent.ackedServers, [_fast]);
      expect(sent.status, QueuedUploadStatus.pending);

      slow.complete();
      await allDelivered([sha]);
      expect(sentTo(_slow), [sha]);
      expect(sentTo(_fast), [sha, sha]);
    });

    test('the others that fail count as one attempt', () async {
      fake
        ..answer(_fast, 500)
        ..answer(_dead, 503);
      await uploadAll([sha], to: const UrlSet.explicit([_slow, _fast, _dead]));
      final failed = await waitFor(queue, sha, (r) => r.attempts == 1);
      await settle();
      expect(await queue.get(sha), failed);
      expect(failed.lastErrors, {_fast: 'HTTP 500', _dead: 'HTTP 503'});
      expect(failed.onlineFailures, 1);
      expect(failed.failingAttempts, 1);
      expect(failed.denials, {_fast: 1});
    });

    test('it keeps its own answer', () async {
      fake
        ..answer(_fast, 503)
        ..answer(_slow, 500);
      await uploadAll([sha]);
      await waitFor(queue, sha, (r) => r.attempts == 1);

      slow.complete();
      final both = await waitFor(queue, sha, (r) => r.attempts == 2);
      expect(both.lastErrors, {_fast: 'HTTP 503', _slow: 'HTTP 500'});
      expect(both.denials, {_slow: 1});
    });

    test('a call for both retries each as soon as it failed', () async {
      fake
        ..answer(_fast, 401)
        ..answer(_slow, 401);
      await uploadAll([sha]);
      await waitFor(queue, sha, (r) => r.lastErrors.isNotEmpty);
      await queue.upload(sha, serverSet: _both);
      await waitFor(queue, sha, (_) => sentTo(_fast).length == 2);
      expect(sentTo(_slow), [sha]);

      slow.complete();
      await waitFor(queue, sha, (_) => sentTo(_slow).length == 2);
    });
  });

  test('dispose does not wait to record what failed meanwhile', () async {
    fake.answer(_fast, 503);
    await uploadAll([sha]);
    await waitFor(queue, sha, (r) => r.lastErrors.isNotEmpty);
    await settle();
    await queue.dispose().timeout(const Duration(seconds: 1));
  });

  group('after a restart before its turn came', () {
    late UploadQueueStore store;

    setUp(() {
      store = MemoryUploadQueueStore();
      queue = queueWith(store: store);
    });

    Future<void> restart() async {
      await queue.dispose();
      slow.complete();
      queue = queueWith(store: store)..start();
    }

    test('gets the blob at once, and no other before its backoff', () async {
      fake.answer(_fast, 503);
      final [first, second] = await putBlobs(cache, 2);
      await uploadAll([first], to: const UrlSet.explicit([_slow]));
      await uploadAll([second]);
      final failed = await waitFor(queue, second, (r) => r.attempts == 1);
      expect(failed.nextAttemptAt, greaterThan(clock));

      await restart();
      final sent = await waitFor(
        queue,
        second,
        (r) => r.ackedServers.isNotEmpty && r.attempts == 2,
      );
      expect(sent.ackedServers, [_slow]);
      expect(sent.onlineFailures, 1);
      expect(sent.nextAttemptAt, failed.nextAttemptAt);
      expect(sentTo(_fast), [second]);
    });

    test('gets the blob at once even if it failed in an earlier '
        'round', () async {
      fake
        ..beforeUpload = null
        ..answer(_fast, 503)
        ..answer(_slow, 503);
      final [first, second] = await putBlobs(cache, 2);
      await uploadAll([second]);
      final both = await waitFor(queue, second, (r) => r.attempts == 1);
      expect(both.lastErrors, hasLength(2));

      clock = both.nextAttemptAt;
      fake
        ..beforeUpload = holdSlow
        ..ackAll([_slow]);
      await queue.upload(first, serverSet: const UrlSet.explicit([_slow]));
      await settle();
      await queue.retryNow();
      final failed = await waitFor(queue, second, (r) => r.attempts == 2);
      expect(failed.nextAttemptAt, greaterThan(clock));

      await restart();
      final sent = await waitFor(
        queue,
        second,
        (r) => r.ackedServers.isNotEmpty && r.attempts == 3,
      );
      expect(sent.ackedServers, [_slow]);
      expect(sent.nextAttemptAt, failed.nextAttemptAt);
      expect(sentTo(_fast), [second, second]);
    });

    test('gets the push of a reupload at once', () async {
      final [first, second] = await putBlobs(cache, 2);
      fake.beforeUpload = null;
      await uploadAll([second]);
      await allDelivered([second]);

      fake
        ..beforeUpload = holdSlow
        ..answer(_fast, 503);
      await uploadAll([first], to: const UrlSet.explicit([_slow]));
      await queue.reupload(second);
      await waitFor(queue, second, (r) => r.attempts == 2);

      await restart();
      final pushed = await waitFor(
        queue,
        second,
        (r) => r.forcedServers?.length == 1,
      );
      expect(pushed.forcedServers, [_fast]);
      expect(sentTo(_slow).where((hash) => hash == second), hasLength(2));
    });
  });

  group('with mirrorMinSize', () {
    setUp(() {
      fake.mirrorAll([_fast, _slow]);
      queue = queueWith(mirrorMinSize: 0);
    });

    test('waiting to mirror from it holds back no other blob', () async {
      final hashes = await putBlobs(cache, 3);
      await uploadAll(hashes);
      await waitFor(queue, hashes.last, (r) => r.ackedServers.isNotEmpty);
      await settle();
      expect(sentTo(_slow), [hashes.first]);
      expect(sentTo(_fast), hashes.skip(1));
      expect(fake.mirrors, isEmpty);

      slow.complete();
      await allDelivered(hashes);
      expect(fake.uploads, hasLength(3), reason: 'each leaves the device once');
      expect(fake.mirrors.map((m) => '${m.url}'), [
        '$_fast/${hashes[0]}',
        '$_slow/${hashes[1]}',
        '$_slow/${hashes[2]}',
      ]);
    });

    test('holds back no retry to another', () async {
      fake.answer(_fast, 500);
      final [first, second] = await putBlobs(cache, 2);
      await uploadAll([first, second]);
      final failed = await waitFor(queue, second, (r) => r.attempts == 1);

      fake.ackAll([_fast]);
      clock = failed.nextAttemptAt;
      await queue.retryNow();
      await waitFor(queue, second, (r) => r.ackedServers.isNotEmpty);
      expect(sentTo(_fast), [second, second]);

      slow.complete();
      await allDelivered([second]);
      expect(sentTo(_slow), [first], reason: 'it mirrors the other');
    });
  });
}
