import 'dart:async';
import 'dart:math';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:dostr_upload_queue/dostr_upload_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:http/http.dart';
import 'package:test/test.dart';

import 'support/fake_accounts.dart';
import 'support/fake_blossom.dart';
import 'support/helpers.dart';

const _slow = UrlSet.explicit(['https://slow']);
const _other = UrlSet.explicit(['https://other']);

void main() {
  late MemoryUploadQueueStore store;
  late BlossomCache cache;
  late FakeBlossom fake;
  late FakeAccounts accounts;
  late Completer<void> slow;
  late UploadQueue queue;

  UploadQueue queueWith({
    int? mirrorMinSize,
    int maxConcurrentUploads = 4,
    Stream<bool>? onlineSignal,
    UrlListFn? serverListFn,
    Duration? giveUpAfter = const Duration(days: 7),
    int Function()? now,
  }) => newQueue(
    cache: cache,
    store: store,
    httpClient: fake.client,
    accounts: accounts,
    initialBackoff: const Duration(minutes: 5),
    mirrorMinSize: mirrorMinSize,
    maxConcurrentUploads: maxConcurrentUploads,
    onlineSignal: onlineSignal,
    serverListFn: serverListFn,
    giveUpAfter: giveUpAfter,
    now: now,
  );

  setUp(() async {
    store = MemoryUploadQueueStore();
    cache = await openCache();
    accounts = FakeAccounts();
    slow = Completer<void>();
    fake = FakeBlossom()
      ..ackAll(['https://slow', 'https://other'])
      ..beforeUpload = (server) async {
        if (server == 'https://slow') await slow.future;
      };
    queue = queueWith();
  });

  tearDown(() => queue.dispose());

  List<String> uploadedTo() => [for (final u in fake.uploads) u.url.origin];

  Future<void> settle() => Future.delayed(const Duration(milliseconds: 30));

  Future<QueuedUpload> delivered() =>
      waitFor(queue, sha, (r) => r.status == QueuedUploadStatus.delivered);

  /// Uploads to https://slow, which does not answer until [slow] completes.
  Future<void> uploadSlowly() async {
    await queue.upload(sha, serverSet: _slow);
    while (fake.uploads.isEmpty) {
      await Future.delayed(const Duration(milliseconds: 5));
    }
  }

  test('a server upload adds gets the blob at once', () async {
    await uploadSlowly();

    await queue.upload(sha, serverSet: _other);
    final sent = await waitFor(queue, sha, (r) => r.ackedServers.isNotEmpty);
    expect(sent.ackedServers, ['https://other']);
    expect(sent.status, QueuedUploadStatus.pending);
    final recorded = await waitFor(queue, sha, (r) => r.attempts == 1);
    expect(recorded.onlineFailures, 0);
    expect(recorded.failingSince, isNull);
    expect(await pinsOf(cache, sha), {holder});

    slow.complete();
    await delivered();
    await settle();
    expect(uploadedTo(), ['https://slow', 'https://other']);
    expect((await queue.get(sha))!.attempts, 2);
    expect(await pinsOf(cache, sha), isEmpty);
  });

  test('a server reupload adds gets the blob at once', () async {
    await uploadSlowly();

    await queue.reupload(sha, server: 'https://other');
    final sent = await waitFor(queue, sha, (r) => r.ackedServers.isNotEmpty);
    expect(sent.ackedServers, ['https://other']);
    expect(sent.forcedServers, isNull);

    slow.complete();
    await delivered();
    await settle();
    expect(uploadedTo(), ['https://slow', 'https://other']);
  });

  test('a server its set gives gets the blob at once', () async {
    final lists = FakeServerLists()
      ..gate = Completer<void>()
      ..servers(alice, ['https://slow', 'https://other']);
    queue = queueWith(serverListFn: lists.fn);
    await queue.upload(sha, serverSet: UrlSet.blossom(alice));
    await uploadSlowly();

    lists.gate!.complete();
    final sent = await waitFor(queue, sha, (r) => r.ackedServers.isNotEmpty);
    expect(sent.ackedServers, ['https://other']);

    slow.complete();
    await delivered();
    await settle();
    expect(uploadedTo(), ['https://slow', 'https://other']);
  });

  test('a server that fails is retried when due, not the slow one', () async {
    var clock = DateTime.now().millisecondsSinceEpoch;
    queue = queueWith(now: () => clock);
    await uploadSlowly();
    fake.answer('https://other', 500);
    await queue.upload(sha, serverSet: _other);
    final failed = await waitFor(queue, sha, (r) => r.attempts == 1);
    expect(failed.lastErrors, {'https://other': 'HTTP 500'});
    expect(failed.nextAttemptAt, greaterThan(clock));

    await queue.retryNow();
    await settle();
    expect(uploadedTo(), ['https://slow', 'https://other']);

    fake.ackAll(['https://other']);
    clock = failed.nextAttemptAt;
    await queue.retryNow();
    await waitFor(queue, sha, (r) => r.ackedServers.isNotEmpty);
    expect(uploadedTo(), ['https://slow', 'https://other', 'https://other']);
  });

  test('a server asked again gets the blob again if it failed', () async {
    fake.answer('https://slow', 500);
    await uploadSlowly();
    await queue.upload(sha, serverSet: _slow);
    await queue.upload(sha, serverSet: _slow);
    await settle();
    expect(uploadedTo(), ['https://slow']);

    slow.complete();
    await waitFor(queue, sha, (r) => r.attempts == 2);
    await settle();
    expect(uploadedTo(), ['https://slow', 'https://slow']);
  });

  test('sync waits for the attempt in flight and sends the rest', () async {
    await uploadSlowly();
    await queue.enqueue(sha, serverSet: _other);

    final syncing = queue.sync();
    await waitFor(queue, sha, (r) => r.ackedServers.isNotEmpty);
    slow.complete();
    final report = await syncing;
    expect(
      report.delivered.single.ackedServers,
      unorderedEquals(['https://slow', 'https://other']),
    );
    expect(uploadedTo(), ['https://slow', 'https://other']);
  });

  test('each attempt takes an upload slot of its servers', () async {
    queue = queueWith(maxConcurrentUploads: 1);
    final [another] = await putBlobs(cache, 1);
    await uploadSlowly();
    await queue.upload(another, serverSet: _slow);
    await queue.upload(sha, serverSet: _other);
    await waitFor(queue, sha, (r) => r.ackedServers.isNotEmpty);
    await settle();
    expect(uploadedTo(), ['https://slow', 'https://other']);

    slow.complete();
    await waitFor(
      queue,
      another,
      (r) => r.status == QueuedUploadStatus.delivered,
    );
    expect(uploadedTo(), ['https://slow', 'https://other', 'https://slow']);
  });

  test('remove aborts them all', () async {
    fake.beforeUpload = (_) => slow.future;
    await uploadSlowly();
    await queue.upload(sha, serverSet: _other);
    while (fake.uploads.length < 2) {
      await Future.delayed(const Duration(milliseconds: 5));
    }

    await queue.remove(sha);
    await settle();
    expect(fake.aborted, hasLength(2));
    expect(await queue.get(sha), isNull);
  });

  test('going offline aborts them all', () async {
    final online = StreamController<bool>();
    queue = queueWith(onlineSignal: online.stream)..start();
    online.add(true);
    fake.beforeUpload = (_) => slow.future;
    await uploadSlowly();
    await queue.upload(sha, serverSet: _other);
    while (fake.uploads.length < 2) {
      await Future.delayed(const Duration(milliseconds: 5));
    }

    online.add(false);
    final record = await waitFor(queue, sha, (r) => r.attempts == 2);
    expect(fake.aborted, hasLength(2));
    expect(record.lastErrors.keys, ['https://slow', 'https://other']);
    await online.close();
  });

  test('a signer that refuses one leaves the other', () async {
    final signer = accounts.signers[alice]!;
    await queue.upload(sha, serverSet: _slow, account: alice);
    while (fake.uploads.isEmpty) {
      await Future.delayed(const Duration(milliseconds: 5));
    }

    signer.error = SignerRequestRejectedException();
    await queue.upload(sha, serverSet: _other, account: alice);
    final refused = await waitFor(
      queue,
      sha,
      (r) => r.rejectedServers.isNotEmpty,
      account: alice,
    );
    expect(refused.rejectionCauses, {'https://other': RejectionCause.signer});
    expect(refused.status, QueuedUploadStatus.pending);

    slow.complete();
    final settled = await waitFor(
      queue,
      sha,
      (r) => r.status == QueuedUploadStatus.rejected,
      account: alice,
    );
    expect(settled.ackedServers, ['https://slow']);
    expect(await pinsOf(cache, sha), isEmpty);
  });

  test('a refusal spares the server another attempt sends to', () async {
    var clock = DateTime.now().millisecondsSinceEpoch;
    queue = queueWith(now: () => clock, onlineSignal: Stream.value(true))
      ..start();
    await settle();
    final [another] = await putBlobs(cache, 1);
    fake.beforeUpload = (_) => throw ClientException('unreachable');
    await queue.upload(another, serverSet: _slow);
    final failed = await waitFor(queue, another, (r) => r.attempts == 1);
    fake.beforeUpload = (_) => slow.future;
    final before = fake.uploads.length;

    final signer = accounts.signers[alice]!;
    final asked = Completer<void>();
    signer.gate = asked.future;
    await queue.upload(
      sha,
      serverSet: const UrlSet.explicit(['https://slow', 'https://other']),
      account: alice,
    );
    await settle();
    signer.gate = null;
    clock = failed.nextAttemptAt;
    await queue.retryNow();
    while (fake.uploads.length == before) {
      await Future.delayed(const Duration(milliseconds: 5));
    }

    signer.error = SignerRequestRejectedException();
    asked.complete();
    final refused = await waitFor(
      queue,
      sha,
      (r) => r.rejectedServers.isNotEmpty,
      account: alice,
    );
    expect(refused.rejectionCauses, {'https://other': RejectionCause.signer});
    expect(refused.status, QueuedUploadStatus.pending);
    expect(await pinsOf(cache, sha), isNotEmpty);
  });

  test('giving up on one leaves the other', () async {
    var clock = DateTime.now().millisecondsSinceEpoch;
    queue = queueWith(
      giveUpAfter: Duration.zero,
      onlineSignal: Stream.value(true),
      now: () => clock,
    )..start();
    await settle();
    await uploadSlowly();
    fake.answer('https://other', 500);
    await queue.upload(sha, serverSet: _other);
    for (var failures = 1; failures < 12; failures++) {
      final failed = await waitFor(
        queue,
        sha,
        (r) => r.failingAttempts == failures,
      );
      clock = [failed.nextAttemptAt, ...failed.deniedUntil.values].reduce(max);
      await queue.retryNow();
    }
    final gaveUp = await waitFor(
      queue,
      sha,
      (r) => r.rejectedServers.isNotEmpty,
    );
    expect(gaveUp.rejectionCauses, {'https://other': RejectionCause.gaveUp});
    expect(gaveUp.status, QueuedUploadStatus.pending);

    slow.complete();
    await waitFor(queue, sha, (r) => r.status == QueuedUploadStatus.rejected);
  });

  test('one that ends leaves when the record started failing', () async {
    queue = queueWith(onlineSignal: Stream.value(true))..start();
    await settle();
    await uploadSlowly();
    await settle();
    fake.answer('https://other', 500);
    await queue.upload(sha, serverSet: _other);
    final failing = await waitFor(queue, sha, (r) => r.failingSince != null);

    slow.complete();
    final after = await waitFor(queue, sha, (r) => r.ackedServers.isNotEmpty);
    await settle();
    expect(after.failingSince, failing.failingSince);
    expect((await queue.get(sha))!.failingSince, failing.failingSince);
  });

  test('the one recorded last leaves the dates in order', () async {
    const start = 1700000000000;
    const later = start + 3600000;
    var clock = start;
    queue = queueWith(now: () => clock);
    await uploadSlowly();
    clock = later;
    await queue.upload(sha, serverSet: _other);
    final first = await waitFor(queue, sha, (r) => r.attempts == 1);
    expect(first.firstAttemptAt, later);
    expect(first.lastAttemptAt, later);

    slow.complete();
    final both = await waitFor(queue, sha, (r) => r.attempts == 2);
    expect(both.firstAttemptAt, start);
    expect(both.lastAttemptAt, later);
  });

  test('a clock set back does not hold the date of the last one', () async {
    const start = 1700000000000;
    const earlier = start - 3600000;
    var clock = start;
    queue = queueWith(now: () => clock);
    await queue.upload(sha, serverSet: _other);
    await waitFor(queue, sha, (r) => r.attempts == 1);

    clock = earlier;
    await queue.reupload(sha, server: 'https://other');
    final again = await waitFor(queue, sha, (r) => r.attempts == 2);
    expect(again.firstAttemptAt, earlier);
    expect(again.lastAttemptAt, earlier);
  });

  test('the progress holds the servers of them all', () async {
    final seen = <UploadProgress?>[];
    final watching = queue.watchProgress(sha).listen(seen.add);
    await uploadSlowly();
    await queue.upload(sha, serverSet: _other);
    await waitFor(queue, sha, (r) => r.attempts == 1);
    await settle();
    expect(seen.last!.sent, {'https://slow': 8, 'https://other': 8});

    slow.complete();
    await delivered();
    await settle();
    expect(seen.last, isNull);
    await watching.cancel();
  });

  group('with mirrorMinSize', () {
    setUp(() {
      fake.mirrorAll(['https://other']);
      queue = queueWith(mirrorMinSize: 0);
    });

    test('the server added mirrors the one being sent the blob', () async {
      await uploadSlowly();
      await queue.upload(sha, serverSet: _other);
      await settle();
      expect(fake.mirrors, isEmpty);

      slow.complete();
      await delivered();
      expect(uploadedTo(), ['https://slow']);
      expect(fake.mirrors.single.url.origin, 'https://other');
      expect(fake.mirrors.single.body, 'https://slow/$sha');
    });

    test('the server added gets the upload once that one fails', () async {
      fake.answer('https://slow', 500);
      await uploadSlowly();
      await queue.enqueue(sha, serverSet: _other);
      await queue.retryNow();
      await settle();
      expect(uploadedTo(), ['https://slow']);

      slow.complete();
      await waitFor(queue, sha, (r) => r.ackedServers.isNotEmpty);
      expect(uploadedTo(), ['https://slow', 'https://other']);
      expect(fake.mirrors, isEmpty);
    });

    test('a signer still asked for the first holds nothing back', () async {
      final signer = accounts.signers[alice]!;
      final asked = Completer<void>();
      signer.gate = asked.future;
      fake.mirrorAll(['https://slow']);
      await queue.upload(sha, serverSet: _slow, account: alice);
      await settle();

      signer.gate = null;
      await queue.upload(sha, serverSet: _other, account: alice);
      await waitFor(
        queue,
        sha,
        (r) => r.ackedServers.isNotEmpty,
        account: alice,
      );
      expect(uploadedTo(), ['https://other']);

      asked.complete();
      await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
        account: alice,
      );
      expect(uploadedTo(), ['https://other']);
      expect(fake.mirrors.single.url.origin, 'https://slow');
    });

    test('remove ends the wait', () async {
      await uploadSlowly();
      await queue.upload(sha, serverSet: _other);
      await settle();
      await queue.remove(sha);
      await settle();
      expect(uploadedTo(), ['https://slow']);
      expect(fake.mirrors, isEmpty);
    });

    test('the wait takes no upload slot', () async {
      final [another] = await putBlobs(cache, 1);
      queue = queueWith(mirrorMinSize: 0, maxConcurrentUploads: 2);
      await uploadSlowly();
      await queue.upload(sha, serverSet: _other);
      await settle();
      await queue.upload(another, serverSet: _other);
      await waitFor(
        queue,
        another,
        (r) => r.status == QueuedUploadStatus.delivered,
      );
    });
  });
}
