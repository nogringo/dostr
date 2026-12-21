import 'dart:async';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:dostr_upload_queue/dostr_upload_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

import 'support/fake_accounts.dart';
import 'support/fake_blossom.dart';
import 'support/helpers.dart';

const _a = UrlSet.explicit(['https://a']);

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
    Duration initialBackoff = const Duration(milliseconds: 1),
    UrlListFn? serverListFn,
  }) => newQueue(
    cache: cache,
    store: store,
    httpClient: fake.client,
    accounts: accounts,
    serverListFn: serverListFn,
    initialBackoff: initialBackoff,
  );

  group('account binding', () {
    test('every attempt is signed by the account', () async {
      fake.ackAll(['https://a']);
      final queue = queueWith();

      await queue.upload(sha, serverSet: _a, account: alice);
      final delivered = await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
        account: alice,
      );

      expect(delivered.account, alice);
      expect(fake.calls.single.pubkey, alice);
      expect(accounts.signers[alice]!.signatures, 1);
      expect(
        await queue.get(sha),
        isNull,
        reason: 'the record without an account is another one',
      );

      await queue.dispose();
    });

    test('the same blob queued by two accounts is two records', () async {
      fake.ackAll(['https://a', 'https://b']);
      final queue = queueWith();

      await queue.upload(sha, serverSet: _a, account: alice);
      await queue.upload(
        sha,
        serverSet: const UrlSet.explicit(['https://b']),
        account: bob,
      );

      final all = await queue.listAll();
      expect(all, hasLength(2));
      expect(all.singleWhere((r) => r.account == alice).servers, [
        'https://a',
      ], reason: 'bob must not widen the servers of alice');
      expect(all.singleWhere((r) => r.account == bob).servers, ['https://b']);

      await queue.dispose();
    });

    test('a record whose account cannot sign waits untouched', () async {
      fake.ackAll(['https://a']);
      accounts.signers[alice]!.signable = false;
      final queue = queueWith();

      await queue.upload(sha, serverSet: _a, account: alice);
      await queue.retryNow();
      await Future.delayed(const Duration(milliseconds: 50));

      expect(fake.calls, isEmpty);
      final record = (await queue.get(sha, account: alice))!;
      expect(record.status, QueuedUploadStatus.pending);
      expect(record.attempts, 0, reason: 'waiting costs no attempt');
      expect(record.lastErrors, isEmpty);

      await queue.dispose();
    });

    test('a record whose account logged out waits until it is back', () async {
      fake.ackAll(['https://a']);
      final queue = queueWith();
      await queue.enqueue(sha, serverSet: _a, account: alice);

      final signer = accounts.signers.remove(alice)!;
      await queue.retryNow();
      await Future.delayed(const Duration(milliseconds: 20));
      expect(fake.calls, isEmpty);

      accounts.signers[alice] = signer;
      await queue.retryNow();
      final delivered = await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
        account: alice,
      );
      expect(delivered.attempts, 1, reason: 'the waits cost nothing');
      expect(fake.calls.single.pubkey, alice);

      await queue.dispose();
    });

    final refusals = <String, Object Function()>{
      'turns the signature down': () =>
          SignerRequestRejectedException(originalMessage: 'denied'),
      'has its request cancelled': () => SignerRequestCancelledException('r1'),
    };
    for (final MapEntry(key: name, value: refusal) in refusals.entries) {
      test('a signer that $name is not asked again', () async {
        fake.ackAll(['https://a']);
        accounts.signers[alice]!.error = refusal();
        final queue = queueWith();

        await queue.upload(sha, serverSet: _a, account: alice);
        final refused = await waitFor(
          queue,
          sha,
          (r) => r.status == QueuedUploadStatus.rejected,
          account: alice,
        );
        expect(refused.rejectedServers, {
          'https://a': 'signer-refused: ${refusal()}',
        });
        expect(refused.rejectionCauses, {'https://a': RejectionCause.signer});
        expect(refused.lastErrors, isEmpty);
        expect(fake.calls, isEmpty);
        expect((await cache.head(sha))!.pinned, isFalse);

        await queue.retryNow();
        final report = await queue.sync();
        await Future.delayed(const Duration(milliseconds: 20));
        expect(report.rejected, isEmpty, reason: 'sync sends what is pending');
        expect((await queue.get(sha, account: alice))!.attempts, 1);

        await queue.dispose();
      });
    }

    test(
      'a signer that refused is asked for the servers found alone',
      () async {
        fake.ackAll(['https://a', 'https://b']);
        final signer = accounts.signers[alice]!
          ..error = SignerRequestRejectedException();
        final lists = FakeServerLists();
        final queue = queueWith(serverListFn: lists.fn);

        await queue.enqueue(
          sha,
          serverSet: UrlSet.blossom(alice),
          account: alice,
        );
        await queue.upload(sha, serverSet: _a, account: alice);
        final refused = await waitFor(
          queue,
          sha,
          (r) => r.rejectedServers.isNotEmpty,
          account: alice,
        );
        expect(refused.rejectionCauses, {'https://a': RejectionCause.signer});
        expect(refused.status, QueuedUploadStatus.pending);
        expect(refused.pendingServerSet, isNotNull);

        signer.error = null;
        await queue.sync();
        expect(signer.signatures, 0);
        expect((await queue.get(sha, account: alice))!.attempts, 1);

        lists.servers(alice, ['https://a', 'https://b']);
        final report = await queue.sync();
        expect(report.rejected.single.ackedServers, ['https://b']);
        expect(fake.calls.single.servers, ['https://b']);

        await queue.dispose();
      },
    );

    test('upload asks a signer that refused again', () async {
      fake.ackAll(['https://a']);
      final signer = accounts.signers[alice]!
        ..error = SignerRequestRejectedException();
      final queue = queueWith();

      await queue.upload(sha, serverSet: _a, account: alice);
      await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.rejected,
        account: alice,
      );

      signer.error = null;
      final reopened = await queue.upload(sha, serverSet: _a, account: alice);
      expect(reopened.status, QueuedUploadStatus.pending);
      expect(reopened.rejectedServers, isEmpty);
      expect(await pinsOf(cache, sha), {'$holder:$alice'});

      final delivered = await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
        account: alice,
      );
      expect(delivered.ackedServers, ['https://a']);
      expect(signer.signatures, 1);

      await queue.dispose();
    });

    test(
      'a refusal while enqueue made the record due again keeps it',
      () async {
        fake.ackAll(['https://a']);
        final gate = Completer<void>();
        final signer = accounts.signers[alice]!..gate = gate.future;
        final queue = queueWith();

        await queue.upload(sha, serverSet: _a, account: alice);
        await queue.enqueue(sha, serverSet: _a, account: alice);
        signer.error = SignerRequestRejectedException();
        gate.complete();

        final record = await waitFor(
          queue,
          sha,
          (r) => r.attempts == 1,
          account: alice,
        );
        expect(record.status, QueuedUploadStatus.pending);
        expect(record.rejectedServers, isEmpty);
        expect(
          record.lastErrors['https://a'],
          contains('SignerRequestRejectedException'),
        );

        await queue.dispose();
      },
    );

    test('a record without an account is signed by a throwaway key', () async {
      fake.ackAll(['https://a']);
      for (final signer in accounts.signers.values) {
        signer.signable = false;
      }
      final queue = queueWith();

      await queue.upload(sha, serverSet: _a);
      await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
      );
      expect(fake.calls.single.pubkey, isNot(anyOf(alice, bob)));

      await queue.dispose();
    });
  });

  group('local data', () {
    test('clearLocalAccountData only removes that account', () async {
      fake.fail('https://a');
      final queue = queueWith(initialBackoff: const Duration(seconds: 30));

      await queue.upload(sha, serverSet: _a, account: alice);
      await queue.upload(sha, serverSet: _a, account: bob);
      await queue.upload(sha, serverSet: _a);

      await queue.clearLocalAccountData(account: alice);

      expect(await queue.get(sha, account: alice), isNull);
      expect(await queue.get(sha, account: bob), isNotNull);
      expect(
        await queue.get(sha),
        isNotNull,
        reason: 'a record without an account belongs to no account',
      );
      expect(await pinsOf(cache, sha), {holder, '$holder:$bob'});

      await queue.dispose();
    });

    test('clearing one account keeps the pin another still needs', () async {
      fake.fail('https://a');
      final queue = queueWith(initialBackoff: const Duration(seconds: 30));

      await queue.upload(sha, serverSet: _a, account: alice);
      await queue.upload(sha, serverSet: _a, account: bob);
      expect((await cache.head(sha))!.pinned, isTrue);

      await queue.clearLocalAccountData(account: alice);
      expect((await cache.head(sha))!.pinned, isTrue, reason: 'bob owes it');

      await queue.clearLocalAccountData(account: bob);
      expect((await cache.head(sha))!.pinned, isFalse);

      await queue.dispose();
    });

    test('an account delivered keeps the pin of one still pending', () async {
      fake
        ..ackAll(['https://a'])
        ..fail('https://b');
      final queue = queueWith(initialBackoff: const Duration(seconds: 30));

      await queue.upload(
        sha,
        serverSet: const UrlSet.explicit(['https://b']),
        account: bob,
      );
      await queue.upload(sha, serverSet: _a, account: alice);

      await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
        account: alice,
      );
      await queue.retryNow();
      expect(await pinsOf(cache, sha), {'$holder:$bob'});

      await queue.dispose();
    });

    test('both clear methods are idempotent', () async {
      fake.fail('https://a');
      final queue = queueWith(initialBackoff: const Duration(seconds: 30));

      await queue.upload(sha, serverSet: _a, account: alice);

      await queue.clearLocalAccountData(account: alice);
      await queue.clearLocalAccountData(account: alice);
      await queue.clearLocalAccountData(account: 'c' * 64);
      await queue.clearAllLocalData();
      await queue.clearAllLocalData();

      expect(await queue.listAll(), isEmpty);
      expect((await cache.head(sha))!.pinned, isFalse);

      await queue.dispose();
    });

    test('clearAllLocalData empties the store and releases its pins', () async {
      fake.fail('https://a');
      final queue = queueWith(initialBackoff: const Duration(seconds: 30));

      await queue.upload(sha, serverSet: _a, account: alice);
      await queue.upload(sha, serverSet: _a);

      await queue.clearAllLocalData();

      expect(await queue.listAll(), isEmpty);
      expect(await storedMaps(store), isEmpty);
      expect((await cache.head(sha))!.pinned, isFalse);
      expect(
        await cache.get(sha),
        isNotNull,
        reason: 'the blob belongs to the caller',
      );

      await queue.dispose();
    });

    test('clearAllLocalData leaves a pin the caller holds', () async {
      await cache.pin(sha);
      fake.fail('https://a');
      final queue = queueWith(initialBackoff: const Duration(seconds: 30));

      await queue.upload(sha, serverSet: _a);
      await queue.clearAllLocalData();

      expect(await pinsOf(cache, sha), {BlossomCache.defaultHolder});

      await queue.dispose();
    });

    test('clearing aborts the attempts in flight', () async {
      final gate = Completer<void>();
      fake
        ..ackAll(['https://a'])
        ..beforeUpload = (_) => gate.future;
      final queue = queueWith();

      await queue.upload(sha, serverSet: _a, account: alice);
      await Future.delayed(const Duration(milliseconds: 20));
      await queue.clearLocalAccountData(account: alice);
      gate.complete();
      await queue.dispose();

      expect(fake.aborted.single.method, 'PUT');
      expect(await storedMaps(store), isEmpty);
      expect((await cache.head(sha))!.pinned, isFalse);
    });
  });

  group('remove', () {
    test('removes a pending record and releases its pin', () async {
      fake.fail('https://a');
      final queue = queueWith(initialBackoff: const Duration(seconds: 30));

      await queue.upload(sha, serverSet: _a);
      final removed = await queue.remove(sha);

      expect(removed!.sha256, sha);
      expect(await queue.get(sha), isNull);
      expect((await cache.head(sha))!.pinned, isFalse);
      expect(await cache.get(sha), isNotNull);

      await queue.dispose();
    });

    test('only touches the record it names', () async {
      fake.fail('https://a');
      final queue = queueWith(initialBackoff: const Duration(seconds: 30));

      await queue.upload(sha, serverSet: _a, account: alice);
      await queue.upload(sha, serverSet: _a, account: bob);
      await queue.upload(sha, serverSet: _a);

      await queue.remove(sha, account: alice);

      expect(await queue.get(sha, account: alice), isNull);
      expect(await queue.get(sha, account: bob), isNotNull);
      expect(await queue.get(sha), isNotNull);
      expect(await pinsOf(cache, sha), {holder, '$holder:$bob'});

      await queue.dispose();
    });

    test('removes a delivered record', () async {
      fake.ackAll(['https://a']);
      final queue = queueWith();

      await queue.upload(sha, serverSet: _a);
      await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
      );
      await queue.remove(sha);

      expect(await queue.listAll(), isEmpty);

      await queue.dispose();
    });

    test('of a missing record gives null and leaves a caller pin', () async {
      await cache.pin(sha);
      final queue = queueWith();

      expect(await queue.remove(sha), isNull);
      expect(await queue.remove(sha, account: alice), isNull);
      expect(await queue.remove('b' * 64), isNull);

      expect(await pinsOf(cache, sha), {BlossomCache.defaultHolder});

      await queue.dispose();
    });

    test('aborts an attempt in flight for good', () async {
      final gate = Completer<void>();
      fake
        ..ackAll(['https://a'])
        ..beforeUpload = (_) => gate.future;
      final queue = queueWith();

      await queue.upload(sha, serverSet: _a);
      await Future.delayed(const Duration(milliseconds: 20));
      await queue.remove(sha);
      gate.complete();
      await queue.dispose();

      expect(fake.aborted.single.method, 'PUT');
      expect(await queue.get(sha), isNull);
      expect((await cache.head(sha))!.pinned, isFalse);
    });

    test('an upload after it starts a new record', () async {
      final gate = Completer<void>();
      fake
        ..ackAll(['https://a'])
        ..beforeUpload = (_) => gate.future;
      final queue = queueWith();

      await queue.upload(sha, serverSet: _a);
      await Future.delayed(const Duration(milliseconds: 20));
      await queue.remove(sha);
      await queue.upload(sha, serverSet: _a);
      fake.beforeUpload = null;
      gate.complete();

      final delivered = await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
      );
      expect(delivered.attempts, 1);

      await queue.dispose();
      expect((await cache.head(sha))!.pinned, isFalse);
    });
  });
}
