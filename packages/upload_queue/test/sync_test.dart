import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:dostr_upload_queue/dostr_upload_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

import 'support/fake_accounts.dart';
import 'support/fake_blossom.dart';
import 'support/helpers.dart';

const _a = UrlSet.explicit(['https://a']);
const _ab = UrlSet.explicit(['https://a', 'https://b']);
const _b = UrlSet.explicit(['https://b']);

void main() {
  late MemoryUploadQueueStore store;
  late BlossomCache cache;
  late FakeBlossom fake;
  late FakeAccounts accounts;

  setUp(() async {
    store = MemoryUploadQueueStore();
    cache = await openCache();
    fake = FakeBlossom();
    accounts = FakeAccounts();
  });

  UploadQueue queueWith({
    Duration initialBackoff = const Duration(seconds: 30),
    Duration tickInterval = const Duration(seconds: 30),
    int maxConcurrentUploads = 4,
    Stream<bool>? onlineSignal,
    Duration? giveUpAfter = const Duration(days: 7),
    Duration? removeSettledAfter = const Duration(days: 30),
    void Function(Object error, StackTrace stackTrace)? onError,
    Random? random,
    int Function()? now,
  }) => newQueue(
    cache: cache,
    store: store,
    httpClient: fake.client,
    accounts: accounts,
    initialBackoff: initialBackoff,
    tickInterval: tickInterval,
    maxConcurrentUploads: maxConcurrentUploads,
    onlineSignal: onlineSignal,
    giveUpAfter: giveUpAfter,
    removeSettledAfter: removeSettledAfter,
    onError: onError,
    random: random,
    now: now,
  );

  group('enqueue and sync', () {
    test('enqueue touches no network', () async {
      fake.ackAll(['https://a']);
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: _a);
      await Future.delayed(const Duration(milliseconds: 20));

      expect(fake.calls, isEmpty);
      expect((await queue.get(sha))!.attempts, 0);

      await queue.dispose();
    });

    test('sync attempts and reports each record', () async {
      fake
        ..ackAll(['https://a'])
        ..fail('https://b')
        ..answer('https://c', 413);
      final [delivered, failed, rejected] = await putBlobs(cache, 3);
      final queue = queueWith();

      await queue.enqueue(delivered, serverSet: _a);
      await queue.enqueue(
        failed,
        serverSet: const UrlSet.explicit(['https://b']),
      );
      await queue.enqueue(
        rejected,
        serverSet: const UrlSet.explicit(['https://c']),
      );

      final report = await queue.sync();
      expect(report.delivered.map((r) => r.sha256), [delivered]);
      expect(report.failed.map((r) => r.sha256), [failed]);
      expect(report.rejected.map((r) => r.sha256), [rejected]);
      expect(report.skipped, isEmpty);
      expect(report.failed.single.lastErrors.keys, ['https://b']);

      await queue.dispose();
    });

    test('sync ignores the backoff', () async {
      fake.fail('https://a');
      final queue = queueWith(initialBackoff: const Duration(hours: 1));

      await queue.enqueue(sha, serverSet: _a);
      await queue.sync();
      await queue.retryNow();
      expect(
        (await queue.get(sha))!.attempts,
        1,
        reason: 'retryNow respects the backoff',
      );

      fake.ackAll(['https://a']);
      final report = await queue.sync();
      expect(report.delivered.single.attempts, 2);

      await queue.dispose();
    });

    test('sync skips the records whose account cannot sign', () async {
      fake.ackAll(['https://a']);
      accounts.signers[bob]!.signable = false;
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: _a, account: alice);
      await queue.enqueue(sha, serverSet: _a, account: bob);

      final report = await queue.sync();
      expect(report.delivered.single.account, alice);
      expect(report.skipped.single.account, bob);
      expect(report.skipped.single.attempts, 0);
      expect(fake.calls.map((c) => c.pubkey), [alice]);

      await queue.dispose();
    });

    test('sync(account:) only attempts the records of that account', () async {
      fake.ackAll(['https://a']);
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: _a, account: alice);
      await queue.enqueue(sha, serverSet: _a, account: bob);
      await queue.enqueue(sha, serverSet: _a);

      final report = await queue.sync(account: bob);
      expect(report.delivered.map((r) => r.account), [bob]);
      expect(fake.calls.map((c) => c.pubkey), [bob]);
      expect(
        (await queue.get(sha, account: alice))!.status,
        QueuedUploadStatus.pending,
      );
      expect((await queue.get(sha))!.status, QueuedUploadStatus.pending);

      await queue.dispose();
    });

    test('sync leaves settled records alone', () async {
      fake.ackAll(['https://a']);
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: _a);
      await queue.sync();
      final report = await queue.sync();

      expect(report.delivered, isEmpty);
      expect(fake.calls, hasLength(1));

      await queue.dispose();
    });

    test('sync includes a delivered record awaiting a reupload', () async {
      fake.ackAll(['https://a']);
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: _a);
      await queue.sync();
      final gate = Completer<void>();
      fake.beforeUpload = (_) => gate.future;
      await queue.reupload(sha);
      await Future.delayed(const Duration(milliseconds: 20));
      gate.complete();
      fake.beforeUpload = null;

      final report = await queue.sync();
      expect(report.delivered.single.forcedServers, isNull);
      expect(fake.calls, hasLength(2));

      await queue.dispose();
    });

    test('sync joins the attempt in flight instead of starting one', () async {
      final gate = Completer<void>();
      fake
        ..ackAll(['https://a'])
        ..beforeUpload = (_) => gate.future;
      final queue = queueWith();

      await queue.upload(sha, serverSet: _a);
      await Future.delayed(const Duration(milliseconds: 20));
      final syncing = queue.sync();
      gate.complete();
      final report = await syncing;

      expect(report.delivered.single.attempts, 1);
      expect(fake.calls, hasLength(1));

      await queue.dispose();
    });

    test('sync returns at its timeout, with the attempts unfinished', () async {
      fake.ackAll(['https://a']);
      accounts.signers[alice]!.gate = Completer<void>().future;
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: _a, account: alice);
      await queue.enqueue(sha, serverSet: _a, account: bob);
      final report = await queue.sync(
        timeout: const Duration(milliseconds: 50),
      );

      expect(report.delivered.single.account, bob);
      expect(report.unfinished.single.account, alice);
      expect(report.failed, isEmpty);

      await queue.dispose();
    });

    test('attempts never exceed maxConcurrentUploads', () async {
      var running = 0;
      var peak = 0;
      fake
        ..ackAll(['https://a'])
        ..beforeUpload = (_) async {
          running++;
          if (running > peak) peak = running;
          await Future.delayed(const Duration(milliseconds: 10));
          running--;
        };
      final hashes = await putBlobs(cache, 6);
      final queue = queueWith(maxConcurrentUploads: 2);

      for (final hash in hashes) {
        await queue.enqueue(hash, serverSet: _a);
      }
      final report = await queue.sync();

      expect(report.delivered, hasLength(6));
      expect(peak, 2);

      await queue.dispose();
    });

    test('a signer that does not answer holds no upload slot', () async {
      fake.ackAll(['https://a']);
      accounts.signers[alice]!.gate = Completer<void>().future;
      final queue = queueWith(maxConcurrentUploads: 1);

      await queue.upload(sha, serverSet: _a, account: alice);
      await Future.delayed(const Duration(milliseconds: 20));
      await queue.upload(sha, serverSet: _a, account: bob);

      await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
        account: bob,
      );
      final waiting = await queue.get(sha, account: alice);
      expect(waiting!.status, QueuedUploadStatus.pending);

      await queue.dispose();
    });

    for (final (name, count, slots) in [
      ('one authorization', 8, 1),
      ('one authorization, 4 at once,', 8, 4),
      ('two authorizations', 40, 1),
    ]) {
      test('blobs sharing $name go in the order queued', () async {
        fake.ackAll(['https://a']);
        final hashes = await putBlobs(cache, count);
        final queue = queueWith(maxConcurrentUploads: slots);

        for (final hash in hashes) {
          await queue.enqueue(hash, serverSet: _a, account: alice);
        }
        await queue.sync();

        expect(fake.uploads.map((r) => r.headers['x-sha-256']), hashes);
        expect(accounts.signers[alice]!.signatures, (count / 32).ceil());

        await queue.dispose();
      });
    }

    test('sync reports in the order records were queued', () async {
      fake.ackAll(['https://a']);
      final hashes = await putBlobs(cache, 3);
      final queue = queueWith(maxConcurrentUploads: 1);

      for (final hash in hashes.reversed) {
        await queue.enqueue(hash, serverSet: _a);
      }
      final report = await queue.sync();

      expect(report.delivered.map((r) => r.sha256), hashes.reversed);
      expect(fake.calls.map((c) => c.sha256), hashes.reversed);

      await queue.dispose();
    });
  });

  group('scheduling', () {
    test('retryNow sends what is due and leaves what waits', () async {
      fake.fail('https://a');
      final queue = queueWith(initialBackoff: const Duration(hours: 1));

      await queue.enqueue(sha, serverSet: _a);
      await queue.retryNow();
      await waitFor(queue, sha, (r) => r.attempts == 1);
      await queue.retryNow();
      await Future.delayed(const Duration(milliseconds: 20));

      expect((await queue.get(sha))!.attempts, 1);
      expect(fake.calls, hasLength(1));

      await queue.dispose();
    });

    test('backs off after a failure', () async {
      var clock = 1700000000000;
      fake.fail('https://a');
      final queue = queueWith(
        initialBackoff: const Duration(seconds: 10),
        now: () => clock,
      );

      await queue.upload(sha, serverSet: _a);
      final failed = await waitFor(queue, sha, (r) => r.attempts == 1);
      final wait = failed.nextAttemptAt - clock;
      expect(wait, inInclusiveRange(10000, 12500));

      clock += wait - 1;
      await queue.retryNow();
      await Future.delayed(const Duration(milliseconds: 20));
      expect((await queue.get(sha))!.attempts, 1);

      clock += 1;
      await queue.retryNow();
      await waitFor(queue, sha, (r) => r.attempts == 2);

      await queue.dispose();
    });

    test('a clock set back ends the wait', () async {
      var clock = 1700000000000;
      fake.fail('https://a');
      final queue = queueWith(
        initialBackoff: const Duration(seconds: 10),
        now: () => clock,
      );

      await queue.upload(sha, serverSet: _a);
      await waitFor(queue, sha, (r) => r.attempts == 1);

      clock -= const Duration(days: 1).inMilliseconds;
      await queue.retryNow();
      await waitFor(queue, sha, (r) => r.attempts == 2);

      await queue.dispose();
    });

    test('start replays what is due, then ticks', () async {
      fake.ackAll(['https://a']);
      final queue = queueWith(tickInterval: const Duration(milliseconds: 20));

      await queue.enqueue(sha, serverSet: _a);
      queue
        ..start()
        ..start();
      await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
      );

      final [later] = await putBlobs(cache, 1);
      await queue.enqueue(later, serverSet: _a);
      await waitFor(
        queue,
        later,
        (r) => r.status == QueuedUploadStatus.delivered,
      );
      expect(fake.calls, hasLength(2));

      await queue.dispose();
    });

    test('ticks wait while offline, and coming online retries', () async {
      fake.ackAll(['https://a']);
      final online = StreamController<bool>();
      final queue = queueWith(
        tickInterval: const Duration(milliseconds: 10),
        onlineSignal: online.stream,
      );

      queue.start();
      online.add(false);
      await Future.delayed(const Duration(milliseconds: 10));
      await queue.enqueue(sha, serverSet: _a);
      await Future.delayed(const Duration(milliseconds: 50));
      expect(fake.calls, isEmpty);

      online.add(true);
      await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
      );

      await queue.dispose();
      await online.close();
    });

    test('going offline aborts the uploads in flight', () async {
      fake
        ..ackAll(['https://a'])
        ..beforeUpload = (_) => Completer<void>().future;
      final online = StreamController<bool>();
      final queue = queueWith(
        initialBackoff: const Duration(milliseconds: 10),
        tickInterval: const Duration(milliseconds: 10),
        onlineSignal: online.stream,
      );

      queue.start();
      online.add(true);
      await queue.upload(sha, serverSet: _a);
      while (fake.calls.isEmpty) {
        await Future.delayed(const Duration(milliseconds: 5));
      }
      online.add(false);
      final aborted = await waitFor(queue, sha, (r) => r.attempts == 1);

      expect(fake.aborted.single.method, 'PUT');
      expect(aborted.status, QueuedUploadStatus.pending);
      expect(aborted.lastErrors, {
        'https://a': 'aborted: the device went offline',
      });
      expect(aborted.onlineFailures, 0, reason: 'offline costs no backoff');

      fake.beforeUpload = null;
      online.add(true);
      await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
      );

      await queue.dispose();
      await online.close();
    });

    test('going offline spares the requests sent afterwards', () async {
      final [other] = await putBlobs(cache, 1);
      fake
        ..ackAll(['https://a'])
        ..beforeUpload = (_) => Completer<void>().future;
      final online = StreamController<bool>();
      final queue = queueWith(
        maxConcurrentUploads: 1,
        onlineSignal: online.stream,
      );

      queue.start();
      online.add(true);
      await queue.upload(sha, serverSet: _a);
      while (fake.calls.isEmpty) {
        await Future.delayed(const Duration(milliseconds: 5));
      }
      await queue.upload(other, serverSet: _a);
      fake.beforeUpload = null;
      online.add(false);

      final delivered = await waitFor(
        queue,
        other,
        (r) => r.status == QueuedUploadStatus.delivered,
      );
      expect(delivered.lastErrors, isEmpty);
      expect((await queue.get(sha))!.lastErrors, {
        'https://a': 'aborted: the device went offline',
      });

      await queue.dispose();
      await online.close();
    });

    test('an attempt made offline does not grow the backoff', () async {
      var clock = 1700000000000;
      fake.fail('https://a');
      final queue = queueWith(
        initialBackoff: const Duration(seconds: 10),
        onlineSignal: Stream.value(false),
        now: () => clock,
      );

      queue.start();
      await Future.delayed(const Duration(milliseconds: 10));
      await queue.enqueue(sha, serverSet: _a);
      await queue.sync();
      await queue.sync();

      final failed = (await queue.get(sha))!;
      expect(failed.attempts, 2);
      expect(failed.onlineFailures, 0);
      expect(failed.nextAttemptAt - clock, 10000);

      await queue.dispose();
    });

    test('the online signal does not hold back retryNow or sync', () async {
      fake.ackAll(['https://a']);
      final queue = queueWith(onlineSignal: Stream.value(false));

      queue.start();
      await Future.delayed(const Duration(milliseconds: 10));
      final [other] = await putBlobs(cache, 1);
      await queue.enqueue(sha, serverSet: _a);
      await queue.enqueue(other, serverSet: _a);

      await queue.retryNow();
      await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
      );
      expect((await queue.sync()).delivered, isEmpty);

      await queue.dispose();
    });

    test('onError gets an error of the online signal, which is still '
        'followed', () async {
      final online = StreamController<bool>();
      final errors = <Object>[];
      final queue = queueWith(
        onlineSignal: online.stream,
        onError: (error, _) => errors.add(error),
      );

      queue.start();
      online.add(false);
      online.addError(StateError('no connectivity service'));
      await Future.delayed(const Duration(milliseconds: 10));
      expect(errors.single, isA<StateError>());

      fake.fail('https://a');
      await queue.enqueue(sha, serverSet: _a);
      await queue.sync();
      expect((await queue.get(sha))!.onlineFailures, 0);
      online.add(true);
      await Future.delayed(const Duration(milliseconds: 10));
      await queue.sync();
      expect((await queue.get(sha))!.onlineFailures, 1);

      await queue.dispose();
      await online.close();
    });

    test('an upload during an attempt is not put off by it', () async {
      final gate = Completer<void>();
      fake
        ..fail('https://a')
        ..beforeUpload = (_) => gate.future;
      final queue = queueWith(initialBackoff: const Duration(hours: 1));

      await queue.upload(sha, serverSet: _a);
      await Future.delayed(const Duration(milliseconds: 20));
      await queue.upload(sha, serverSet: const UrlSet.explicit(['https://b']));
      fake
        ..beforeUpload = null
        ..ackAll(['https://a', 'https://b']);
      gate.complete();

      final delivered = await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
      );
      expect(delivered.attempts, 2);
      expect(
        delivered.ackedServers,
        unorderedEquals(['https://a', 'https://b']),
      );

      await queue.dispose();
    });

    test('a reupload during an attempt is not consumed by it', () async {
      final gate = Completer<void>();
      fake
        ..ackAll(['https://a'])
        ..beforeUpload = (_) => gate.future;
      final queue = queueWith();

      await queue.upload(sha, serverSet: _a);
      await Future.delayed(const Duration(milliseconds: 20));
      await queue.reupload(sha);
      expect((await queue.get(sha))!.forcedServers, ['https://a']);
      fake.beforeUpload = null;
      gate.complete();

      await waitFor(
        queue,
        sha,
        (r) => r.attempts == 2 && r.forcedServers == null,
      );
      expect(fake.calls, hasLength(2));

      await queue.dispose();
    });

    test('a write refused in the background reaches onError', () async {
      fake.ackAll(['https://a']);
      final errors = <Object>[];
      final queue = UploadQueue(
        cache: cache,
        store: _RefusingStore(store),
        httpClient: fake.client,
        accounts: accounts,
        onError: (error, _) => errors.add(error),
      );

      await queue.upload(sha, serverSet: _a, account: alice);
      await Future.delayed(const Duration(milliseconds: 50));

      expect(errors, isNotEmpty);
      expect(errors, everyElement(isA<StateError>()));
      final record = (await storedRecord(
        store,
        QueuedUpload.keyFor(sha256: sha, account: alice),
      ))!;
      expect(record.attempts, 0, reason: 'the record stays as last stored');
      expect(record.status, QueuedUploadStatus.pending);

      await queue.dispose();
    });
  });

  group('unreachable servers', () {
    final unreachable = <String, void Function(FakeBlossom)>{
      'no answer': (fake) => fake.fail('https://b'),
      'a 503': (fake) => fake.answer('https://b', 503),
    };
    for (final MapEntry(key: name, value: breakB) in unreachable.entries) {
      test(
        'a server with $name while online is skipped by the others',
        () async {
          fake.ackAll(['https://a']);
          breakB(fake);
          final queue = queueWith();
          final [other] = await putBlobs(cache, 1);

          await queue.upload(sha, serverSet: _ab);
          await waitFor(queue, sha, (r) => r.attempts == 1);
          await queue.upload(other, serverSet: _ab);
          final skipped = await waitFor(queue, other, (r) => r.attempts == 1);

          expect(fake.calls.last.servers, ['https://a']);
          expect(
            fake.calls.where((c) => c.servers.contains('https://b')),
            hasLength(1),
          );
          expect(skipped.lastErrors['https://b'], isNotEmpty);

          fake.ackAll(['https://b']);
          final report = await queue.sync();
          expect(report.delivered, hasLength(2), reason: 'sync tries it again');

          await queue.dispose();
        },
      );
    }

    test('the records waiting for a slot skip it too', () async {
      fake
        ..ackAll(['https://a'])
        ..answer('https://b', 503);
      final queue = queueWith(maxConcurrentUploads: 1);
      final hashes = await putBlobs(cache, 3);

      for (final hash in hashes) {
        await queue.enqueue(hash, serverSet: _ab);
      }
      await queue.retryNow();
      for (final hash in hashes) {
        await waitFor(queue, hash, (r) => r.attempts == 1);
      }

      expect(
        fake.calls.where((c) => c.servers.contains('https://b')),
        hasLength(1),
      );
      final last = (await queue.get(hashes.last))!;
      expect(last.ackedServers, ['https://a']);
      expect(last.lastErrors, {'https://b': 'HTTP 503'});

      await queue.dispose();
    });

    final retryAfters = <String, (String, Duration)>{
      'for its Retry-After': ('120', const Duration(minutes: 2)),
      'for maxBackoff at most': ('86400', const Duration(minutes: 30)),
    };
    for (final MapEntry(key: name, value: (retryAfter, wait))
        in retryAfters.entries) {
      test('a server answering 429 waits $name', () async {
        const now = 1700000000000;
        fake
          ..ackAll(['https://a'])
          ..answer('https://b', 429, headers: {'retry-after': retryAfter});
        final queue = queueWith(now: () => now);
        final [other] = await putBlobs(cache, 1);

        await queue.upload(sha, serverSet: _ab);
        await waitFor(queue, sha, (r) => r.attempts == 1);
        await queue.upload(other, serverSet: _b);
        final skipped = await waitFor(
          queue,
          other,
          (r) => r.lastErrors.isNotEmpty,
        );

        expect(
          fake.calls.where((c) => c.servers.contains('https://b')),
          hasLength(1),
        );
        expect(skipped.attempts, 0);
        expect(skipped.lastErrors, {'https://b': 'HTTP 429'});
        expect(skipped.nextAttemptAt, now + wait.inMilliseconds);

        await queue.dispose();
      });
    }

    final readFailures = <(String, _GetStream, String)>[
      (
        'whose stream fails',
        (_) async => Stream.error(StateError('bad disk')),
        'Bad state: bad disk',
      ),
      (
        'whose stream fails midway',
        (bytes) async => () async* {
          yield bytes.sublist(0, 4);
          throw StateError('bad disk');
        }(),
        'Bad state: bad disk',
      ),
      (
        'that gives no stream',
        (_) async => throw StateError('bad disk'),
        'Bad state: bad disk',
      ),
      (
        'the cache gives truncated',
        (bytes) async => Stream.value(bytes.sublist(0, 3)),
        '3 bytes instead of 8',
      ),
      (
        'the cache gives empty',
        (_) async => const Stream.empty(),
        '0 bytes instead of 8',
      ),
      (
        'the cache gives too long',
        (bytes) async => Stream.fromIterable([
          bytes,
          [0],
        ]),
        'more than the 8 bytes expected',
      ),
    ];
    for (final (name, getStream, error) in readFailures) {
      test('a blob $name is not blamed on the server', () async {
        fake.ackAll(['https://a']);
        cache = _FaultyCache({sha: getStream});
        await cache.put(blobBytes());
        final [other] = await putBlobs(cache, 1);
        final online = StreamController<bool>();
        final queue = queueWith(
          maxConcurrentUploads: 1,
          onlineSignal: online.stream,
        );

        queue.start();
        online.add(true);
        await queue.enqueue(sha, serverSet: _a);
        await queue.enqueue(other, serverSet: _a);
        final report = await queue.sync();

        expect(report.delivered.single.sha256, other);
        final failed = report.failed.single;
        expect(failed.lastErrors, {
          'https://a': 'blob bytes unreadable in cache: $error',
        });
        expect(failed.attempts, 1);

        await queue.dispose();
        await online.close();
      });
    }

    test('a blob unreadable for one server still goes to the others', () async {
      fake.ackAll(['https://a', 'https://b']);
      var reads = 0;
      cache = _FaultyCache({
        sha: (bytes) async => reads++ == 0
            ? Stream.error(StateError('bad disk'))
            : Stream.value(bytes),
      });
      await cache.put(blobBytes());
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: _ab);
      final failed = (await queue.sync()).failed.single;
      expect(failed.ackedServers, hasLength(1));
      expect(failed.lastErrors.keys, failed.remainingServers);

      expect((await queue.sync()).delivered, hasLength(1));

      await queue.dispose();
    });

    test('without a sign of being online, each record tries it', () async {
      fake.fail('https://a');
      final queue = queueWith();
      final [other] = await putBlobs(cache, 1);

      await queue.upload(sha, serverSet: _a);
      await waitFor(queue, sha, (r) => r.attempts == 1);
      await queue.upload(other, serverSet: _a);
      await waitFor(queue, other, (r) => r.attempts == 1);

      expect(fake.calls, hasLength(2));

      await queue.dispose();
    });

    test('coming back online tries them again', () async {
      fake
        ..ackAll(['https://a'])
        ..fail('https://b');
      final online = StreamController<bool>();
      final queue = queueWith(onlineSignal: online.stream);
      final [other] = await putBlobs(cache, 1);

      queue.start();
      online.add(true);
      await queue.upload(sha, serverSet: _ab);
      await waitFor(queue, sha, (r) => r.attempts == 1);
      online
        ..add(false)
        ..add(true);
      await Future.delayed(const Duration(milliseconds: 10));
      await queue.upload(other, serverSet: _ab);
      await waitFor(queue, other, (r) => r.attempts == 1);

      expect(
        fake.calls.last.servers,
        unorderedEquals(['https://a', 'https://b']),
      );

      await queue.dispose();
      await online.close();
    });
  });

  group('backoff', () {
    test('enqueue and reupload reset it', () async {
      var clock = 1700000000000;
      fake.answer('https://a', 500);
      final queue = queueWith(
        initialBackoff: const Duration(seconds: 10),
        now: () => clock,
      );

      await queue.enqueue(sha, serverSet: _a);
      await queue.sync();
      await queue.sync();
      expect((await queue.get(sha))!.onlineFailures, 2);

      await queue.enqueue(sha, serverSet: _a);
      expect((await queue.get(sha))!.onlineFailures, 0);

      await queue.sync();
      await queue.sync();
      await queue.sync();
      expect((await queue.get(sha))!.onlineFailures, 3);

      await queue.reupload(sha);
      final retried = await waitFor(queue, sha, (r) => r.attempts == 6);
      expect(retried.onlineFailures, 1);
      expect(retried.nextAttemptAt - clock, 10000);

      await queue.dispose();
    });
  });

  group('a server that denied the blob sent whole', () {
    const maxBackoff = Duration(minutes: 30);
    const maxDeniedBackoff = Duration(hours: 12);
    late int clock;
    late UploadQueue queue;

    setUp(() {
      clock = 1700000000000;
      fake
        ..answer('https://a', 403)
        ..answerCheck('https://a', 404);
      queue = queueWith(random: _LongestWaits(), now: () => clock);
    });

    tearDown(() => queue.dispose());

    /// Syncs [sha] until its backoffs are as long as they get.
    Future<QueuedUpload> failLong() async {
      for (var i = 0; i < 20; i++) {
        await queue.sync();
      }
      return (await queue.get(sha))!;
    }

    Future<void> retryAfter(Duration wait) async {
      clock += wait.inMilliseconds;
      await queue.retryNow();
      await Future.delayed(const Duration(milliseconds: 20));
    }

    int sentTo(String server) =>
        fake.uploads.where((upload) => upload.url.origin == server).length;

    for (final status in [400, 401, 402, 403, 404, 500, 507]) {
      test('with a $status waits up to maxDeniedBackoff', () async {
        fake.answer('https://a', status);
        await queue.enqueue(sha, serverSet: _a);
        await queue.sync();
        final first = (await queue.get(sha))!;
        expect(first.nextAttemptAt - clock, 30000, reason: 'initialBackoff');

        final denied = await failLong();
        final end = clock + maxDeniedBackoff.inMilliseconds;
        expect(denied.deniedUntil, {'https://a': end});
        expect(denied.nextAttemptAt, end);
        expect(fake.uploads, hasLength(21));

        await retryAfter(maxDeniedBackoff - const Duration(milliseconds: 1));
        expect(fake.uploads, hasLength(21));

        fake.ackAll(['https://a']);
        await retryAfter(const Duration(milliseconds: 1));
        final delivered = (await queue.get(sha))!;
        expect(delivered.status, QueuedUploadStatus.delivered);
        expect(delivered.deniedUntil, isEmpty);
        expect(delivered.denials, isEmpty);
      });
    }

    test('is not put off for its failures before that', () async {
      fake.fail('https://a');
      await queue.enqueue(sha, serverSet: _a);
      expect((await failLong()).denials, isEmpty);

      fake.answer('https://a', 500);
      await queue.sync();
      final denied = (await queue.get(sha))!;
      expect(denied.onlineFailures, greaterThan(1));
      expect(denied.denials, {'https://a': 1});
      expect(denied.nextAttemptAt - clock, 30000, reason: 'initialBackoff');
    });

    test('holds back no other server', () async {
      fake.answer('https://b', 503);
      await queue.enqueue(sha, serverSet: _ab);
      final failed = await failLong();
      final end = clock + maxDeniedBackoff.inMilliseconds;
      expect(failed.deniedUntil, {'https://a': end});
      expect(failed.nextAttemptAt - clock, maxBackoff.inMilliseconds);

      await retryAfter(maxBackoff);
      expect((sentTo('https://a'), sentTo('https://b')), (20, 21));

      fake.ackAll(['https://b']);
      await retryAfter(maxBackoff);
      expect((sentTo('https://a'), sentTo('https://b')), (20, 22));
      final left = (await queue.get(sha))!;
      expect(left.lastErrors, {'https://a': 'HTTP 403'});
      expect(left.nextAttemptAt, end, reason: 'only the denial is left');
    });

    test('keeps to maxBackoff once the check says so', () async {
      fake.answerCheck('https://a', 403);
      await queue.enqueue(sha, serverSet: _a);
      final denied = await failLong();

      expect(fake.uploads, hasLength(1));
      expect(denied.deniedUntil, isEmpty);
      expect(denied.nextAttemptAt - clock, maxBackoff.inMilliseconds);
    });

    test('waits for a push too', () async {
      fake.ackAll(['https://a']);
      await queue.enqueue(sha, serverSet: _a);
      await queue.sync();
      fake.answer('https://a', 403);
      await queue.reupload(sha);
      await waitFor(queue, sha, (r) => r.attempts == 2);
      final denied = await failLong();
      expect(denied.forcedServers, ['https://a']);
      expect(denied.nextAttemptAt, denied.deniedUntil['https://a']);

      await retryAfter(maxBackoff);
      expect(fake.uploads, hasLength(22));
      await retryAfter(maxDeniedBackoff - maxBackoff);
      expect(fake.uploads, hasLength(23));
    });

    test('is sent it at once by sync, enqueue and reupload', () async {
      await queue.enqueue(sha, serverSet: _a);
      await failLong();
      expect(fake.uploads, hasLength(20), reason: 'sync');

      final queued = await queue.enqueue(sha, serverSet: _a);
      expect(queued.deniedUntil, isEmpty);
      expect(queued.denials, isEmpty);
      await retryAfter(Duration.zero);
      expect(fake.uploads, hasLength(21));

      await failLong();
      await queue.reupload(sha);
      await waitFor(queue, sha, (r) => r.attempts == 42);
      expect(fake.uploads, hasLength(42));
    });

    test('waits across a restart, but not a clock set back', () async {
      await queue.enqueue(sha, serverSet: _a);
      await failLong();
      await queue.dispose();

      queue = queueWith(now: () => clock);
      await retryAfter(maxBackoff);
      expect(fake.uploads, hasLength(20));

      await retryAfter(-maxBackoff * 2);
      expect(fake.uploads, hasLength(21));
    });
  });

  group('giving up', () {
    const week = Duration(days: 7);

    /// Has every pending record fail [times] more.
    Future<void> failMore(UploadQueue queue, int times) async {
      for (var i = 0; i < times; i++) {
        expect((await queue.sync()).failed, hasLength(1));
      }
    }

    test('a server failing online for giveUpAfter is cut off', () async {
      var clock = 1700000000000;
      fake
        ..ackAll(['https://a'])
        ..answer('https://b', 402, reason: 'pay first');
      final queue = queueWith(now: () => clock);

      await queue.enqueue(sha, serverSet: _ab);
      await queue.sync();
      expect((await queue.get(sha))!.failingSince, clock);

      clock += week.inMilliseconds - 1;
      await failMore(queue, 11);

      clock += 1;
      final report = await queue.sync();
      final cut = report.rejected.single;
      expect(cut.status, QueuedUploadStatus.rejected);
      expect(cut.ackedServers, ['https://a']);
      expect(cut.rejectedServers, {
        'https://b': 'gave-up: HTTP 402: pay first',
      });
      expect(cut.rejectionCauses, {'https://b': RejectionCause.gaveUp});
      expect(cut.lastErrors, isEmpty);
      expect(cut.deliveredAt, clock);
      expect((await cache.head(sha))!.pinned, isFalse);

      await queue.dispose();
    });

    test('a server that failed fewer than 12 times is kept', () async {
      var clock = 1700000000000;
      fake.answer('https://a', 503);
      var queue = queueWith(now: () => clock);

      await queue.enqueue(sha, serverSet: _a);
      await queue.sync();
      await queue.dispose();

      clock += const Duration(days: 30).inMilliseconds;
      queue = queueWith(now: () => clock);
      await failMore(queue, 10);
      expect((await queue.get(sha))!.failingAttempts, 11);
      expect(await pinsOf(cache, sha), {holder});

      expect((await queue.sync()).rejected, hasLength(1));

      await queue.dispose();
    });

    /// Queues [sha] and [other] for a server answering [status], then has
    /// [sha] try it and [other] skip it [rounds] times, over a week.
    Future<UploadQueue> skipFor(int rounds, String other, int status) async {
      var clock = 1700000000000;
      fake.answer('https://b', status);
      final queue = queueWith(maxConcurrentUploads: 1, now: () => clock);
      await queue.enqueue(sha, serverSet: _b);
      await queue.enqueue(other, serverSet: _b);
      for (var i = 1; i <= rounds; i++) {
        if (i == rounds) clock += week.inMilliseconds;
        await queue.retryNow();
        await waitFor(queue, sha, (r) => r.attempts == i);
        await waitFor(queue, other, (r) => r.nextAttemptAt > clock);
        clock += const Duration(minutes: 30).inMilliseconds;
      }
      return queue;
    }

    test('a record skipping a dead server gives up on it too', () async {
      final [other] = await putBlobs(cache, 1);
      final queue = await skipFor(12, other, 503);

      expect(fake.uploads, hasLength(12));
      final cut = (await queue.get(other))!;
      expect(cut.attempts, 0);
      expect(cut.failingAttempts, 12);
      expect(cut.rejectedServers, {'https://b': 'gave-up: HTTP 503'});
      expect((await cache.head(other))!.pinned, isFalse);

      await queue.dispose();
    });

    test('a record skipping a server answering 429 does not', () async {
      final [other] = await putBlobs(cache, 1);
      final queue = await skipFor(12, other, 429);

      expect((await queue.get(sha))!.status, QueuedUploadStatus.rejected);
      final kept = (await queue.get(other))!;
      expect(kept.status, QueuedUploadStatus.pending);
      expect(kept.failingSince, isNull);
      expect(kept.failingAttempts, 0);

      await queue.dispose();
    });

    test('a push failing online for giveUpAfter keeps its ack', () async {
      var clock = 1700000000000;
      fake.ackAll(['https://a']);
      final queue = queueWith(now: () => clock);

      await queue.enqueue(sha, serverSet: _a);
      await queue.sync();
      fake.answer('https://a', 402);
      await queue.reupload(sha);
      await failMore(queue, 11);

      clock += week.inMilliseconds;
      await queue.sync();
      final cut = (await queue.get(sha))!;
      expect(cut.status, QueuedUploadStatus.rejected);
      expect(cut.ackedServers, ['https://a']);
      expect(cut.rejectedServers, {'https://a': 'gave-up: HTTP 402'});
      expect(cut.forcedServers, isNull);
      expect((await cache.head(sha))!.pinned, isFalse);

      await queue.dispose();
    });

    test('a blob gone from the cache counts, whatever the network', () async {
      var clock = 1700000000000;
      fake.ackAll(['https://a']);
      final queue = queueWith(now: () => clock);

      await queue.enqueue(sha, serverSet: _a);
      await cache.delete(sha);
      await failMore(queue, 11);
      expect((await queue.get(sha))!.failingSince, clock);

      clock += week.inMilliseconds;
      final cut = (await queue.sync()).rejected.single;
      expect(cut.rejectedServers, {
        'https://a': 'gave-up: blob bytes missing from cache',
      });
      expect(fake.calls, isEmpty);

      await queue.dispose();
    });

    test('a blob the cache fails to read counts too', () async {
      var clock = 1700000000000;
      cache = _FaultyCache({
        sha: (_) async => Stream.error(StateError('bad disk')),
      });
      await cache.put(blobBytes());
      final queue = queueWith(now: () => clock);

      await queue.enqueue(sha, serverSet: _a);
      await failMore(queue, 11);
      clock += week.inMilliseconds;
      final cut = (await queue.sync()).rejected.single;
      expect(cut.rejectedServers, {
        'https://a':
            'gave-up: blob bytes unreadable in cache: Bad state: bad disk',
      });

      await queue.dispose();
    });

    test('attempts not known to run online never count', () async {
      var clock = 1700000000000;
      fake.fail('https://a');
      final queue = queueWith(now: () => clock);

      await queue.enqueue(sha, serverSet: _a);
      await failMore(queue, 12);
      clock += const Duration(days: 30).inMilliseconds;
      await failMore(queue, 1);

      final record = (await queue.get(sha))!;
      expect(record.status, QueuedUploadStatus.pending);
      expect(record.failingSince, isNull);
      expect(record.failingAttempts, 0);

      await queue.dispose();
    });

    test('upload tries a server the queue gave up on again', () async {
      var clock = 1700000000000;
      fake
        ..ackAll(['https://a'])
        ..answer('https://b', 402);
      final queue = queueWith(now: () => clock);

      await queue.enqueue(sha, serverSet: _ab);
      await failMore(queue, 11);
      clock += week.inMilliseconds;
      expect((await queue.sync()).rejected, hasLength(1));

      fake.ackAll(['https://b']);
      final reopened = await queue.enqueue(sha, serverSet: _ab);
      expect(reopened.status, QueuedUploadStatus.pending);
      expect(reopened.rejectedServers, isEmpty);
      expect(reopened.failingSince, isNull);
      expect(reopened.failingAttempts, 0);
      expect(await pinsOf(cache, sha), {holder});

      final report = await queue.sync();
      expect(report.delivered.single.ackedServers, ['https://a', 'https://b']);

      await queue.dispose();
    });

    test('a clock set back starts the count over', () async {
      var clock = 1700000000000;
      fake.answer('https://a', 402);
      final queue = queueWith(now: () => clock);

      await queue.enqueue(sha, serverSet: _a);
      await failMore(queue, 5);
      clock -= const Duration(days: 1).inMilliseconds;
      await queue.sync();
      final restarted = (await queue.get(sha))!;
      expect(restarted.failingSince, clock);
      expect(restarted.failingAttempts, 1);

      clock += week.inMilliseconds - 1;
      await failMore(queue, 11);
      clock += 1;
      expect((await queue.sync()).rejected, hasLength(1));

      await queue.dispose();
    });

    test('giveUpAfter null retries forever', () async {
      var clock = 1700000000000;
      fake.answer('https://a', 402);
      final queue = queueWith(giveUpAfter: null, now: () => clock);

      await queue.enqueue(sha, serverSet: _a);
      await failMore(queue, 12);
      clock += const Duration(days: 3650).inMilliseconds;
      expect((await queue.sync()).failed, hasLength(1));

      await queue.dispose();
    });
  });

  group('removing settled records', () {
    test(
      'ticks remove those settled longer than removeSettledAfter ago',
      () async {
        var clock = 1700000000000;
        fake
          ..ackAll(['https://a'])
          ..answer('https://b', 500);
        final queue = queueWith(
          tickInterval: const Duration(milliseconds: 10),
          now: () => clock,
        );
        final [pending] = await putBlobs(cache, 1);

        await queue.enqueue(sha, serverSet: _a);
        await queue.enqueue(
          pending,
          serverSet: const UrlSet.explicit(['https://b']),
        );
        await queue.sync();

        clock += const Duration(days: 30).inMilliseconds;
        queue.start();
        await Future.delayed(const Duration(milliseconds: 50));
        expect(await queue.get(sha), isNotNull, reason: 'not longer ago yet');

        clock += 1;
        for (var i = 0; i < 100 && await queue.get(sha) != null; i++) {
          await Future.delayed(const Duration(milliseconds: 5));
        }
        expect(await queue.get(sha), isNull);
        expect(await queue.get(pending), isNotNull);
        expect((await storedMaps(store)).keys, [pending]);

        await queue.dispose();
      },
    );

    test('removeSettledAfter null keeps them', () async {
      var clock = 1700000000000;
      fake.ackAll(['https://a']);
      final queue = queueWith(
        tickInterval: const Duration(milliseconds: 10),
        removeSettledAfter: null,
        now: () => clock,
      );

      await queue.enqueue(sha, serverSet: _a);
      await queue.sync();
      clock += const Duration(days: 3650).inMilliseconds;
      queue.start();
      await Future.delayed(const Duration(milliseconds: 50));

      expect(await queue.get(sha), isNotNull);

      await queue.dispose();
    });

    test('removeSettled keeps pending records and pushes owed', () async {
      fake
        ..ackAll(['https://a'])
        ..answer('https://b', 500);
      final queue = queueWith();
      final [pending, pushed] = await putBlobs(cache, 2);

      await queue.enqueue(sha, serverSet: _a);
      await queue.enqueue(pushed, serverSet: _a);
      await queue.enqueue(
        pending,
        serverSet: const UrlSet.explicit(['https://b']),
      );
      await queue.sync();
      fake.answer('https://a', 500);
      await queue.reupload(pushed);
      await waitFor(queue, pushed, (r) => r.attempts == 2);

      await queue.removeSettled(
        settledBefore: DateTime.now().add(const Duration(days: 1)),
      );

      expect(await queue.get(sha), isNull);
      expect(await queue.get(pending), isNotNull);
      expect(await queue.get(pushed), isNotNull);

      await queue.dispose();
    });
  });
}

typedef _GetStream = Future<Stream<List<int>>> Function(Uint8List bytes);

/// Reads the blobs of [faults] through them.
class _FaultyCache extends MemoryBlossomCache {
  _FaultyCache(this.faults);

  final Map<String, _GetStream> faults;

  @override
  Future<Stream<List<int>>?> getStream(
    String sha256, {
    int start = 0,
    int? end,
  }) async => switch (faults[sha256]) {
    null => super.getStream(sha256, start: start, end: end),
    final fault => fault((await get(sha256))!),
  };
}

/// Draws the longest backoff each time.
class _LongestWaits implements Random {
  @override
  double nextDouble() => 1;

  @override
  bool nextBool() => throw UnimplementedError();

  @override
  int nextInt(int max) => throw UnimplementedError();
}

/// Accepts the first write, then refuses every other one.
class _RefusingStore implements UploadQueueStore {
  _RefusingStore(this._inner);

  final UploadQueueStore _inner;
  var _writes = 0;

  @override
  Stream<MapEntry<String, Map<String, Object?>>> readAll() => _inner.readAll();

  @override
  Future<Map<String, Object?>?> read(String key) => _inner.read(key);

  @override
  Future<void> put(Map<String, Map<String, Object?>> records) {
    if (_writes++ > 0) throw StateError('disk full');
    return _inner.put(records);
  }

  @override
  Future<void> delete(List<String> keys) => _inner.delete(keys);
}
