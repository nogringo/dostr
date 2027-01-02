import 'dart:async';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:dostr_upload_queue/dostr_upload_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

import 'support/fake_accounts.dart';
import 'support/fake_blossom.dart';
import 'support/helpers.dart';

const _fast = 'https://fast';
const _slow = 'https://slow';
const _slower = 'https://slower';
const _toSlow = UrlSet.explicit([_slow]);

void main() {
  late BlossomCache cache;
  late FakeBlossom fake;
  late FakeAccounts accounts;
  late UploadQueue queue;
  late Completer<void> slow;
  late int clock;

  UploadQueue queueWith({
    int? mirrorMinSize,
    int checkUploadMinSize = 1024 * 1024,
  }) => newQueue(
    cache: cache,
    store: MemoryUploadQueueStore(),
    httpClient: fake.client,
    accounts: accounts,
    maxConcurrentUploads: 1,
    mirrorMinSize: mirrorMinSize,
    checkUploadMinSize: checkUploadMinSize,
    now: () => clock,
  );

  setUp(() async {
    clock = 1700000000000;
    cache = await openCache();
    accounts = FakeAccounts();
    slow = Completer();
    fake = FakeBlossom()
      ..now = (() => clock)
      ..ackAll([_fast, _slow, _slower])
      ..beforeUpload = (server) async {
        if (server != _fast) await slow.future;
      };
    queue = queueWith();
  });

  tearDown(() => queue.dispose());

  FakeSigner signerOf(String account) => accounts.signers[account]!;

  List<String?> sentTo(String server) => [
    for (final upload in fake.uploads)
      if (upload.url.origin == server) upload.headers['x-sha-256'],
  ];

  Future<void> uploadAll(
    List<String> hashes, {
    UrlSet to = _toSlow,
    String? account,
  }) async {
    for (final hash in hashes) {
      await queue.enqueue(hash, serverSet: to, account: account);
    }
    await queue.retryNow();
  }

  Future<void> settle() => Future.delayed(const Duration(milliseconds: 30));

  void pass(Duration time) => clock += time.inMilliseconds;

  Future<void> until(bool Function() condition) async {
    while (!condition()) {
      await Future.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<QueuedUpload> delivered(String hash, {String? account}) => waitFor(
    queue,
    hash,
    (r) => r.status == QueuedUploadStatus.delivered,
    account: account,
  );

  test('is signed again once for the blobs whose turn comes late', () async {
    final hashes = await putBlobs(cache, 3);
    await uploadAll(hashes, account: alice);
    await until(() => fake.uploads.isNotEmpty);
    expect(signerOf(alice).signatures, 1);

    pass(const Duration(hours: 25));
    slow.complete();
    for (final hash in hashes) {
      expect((await delivered(hash, account: alice)).attempts, 1);
    }
    expect(sentTo(_slow), hashes);
    expect(signerOf(alice).signatures, 2);
  });

  test('is kept until 3 hours before it expires', () async {
    final [first, second, third] = await putBlobs(cache, 3);
    await uploadAll([first, second], account: alice);
    await until(() => fake.uploads.isNotEmpty);

    pass(const Duration(hours: 21) - const Duration(milliseconds: 1));
    slow.complete();
    await delivered(second, account: alice);
    expect(signerOf(alice).signatures, 1);

    slow = Completer();
    await uploadAll([first, third], account: bob);
    await until(() => fake.uploads.length == 3);
    pass(const Duration(hours: 21));
    slow.complete();
    await delivered(third, account: bob);
    expect(signerOf(bob).signatures, 2);
  });

  test('is signed again by a throwaway key', () async {
    final hashes = await putBlobs(cache, 2);
    await uploadAll(hashes);
    await until(() => fake.uploads.isNotEmpty);

    pass(const Duration(hours: 25));
    slow.complete();
    expect((await delivered(hashes.last)).attempts, 1);
    expect(sentTo(_slow), hashes);
  });

  test('gives its turn to the next while it is signed again', () async {
    final [first, second, third] = await putBlobs(cache, 3);
    await uploadAll([first, second], account: alice);
    await uploadAll([third], account: bob);
    await until(() => fake.uploads.isNotEmpty);

    final gate = Completer<void>();
    signerOf(alice).gate = gate.future;
    pass(const Duration(hours: 25));
    slow.complete();
    await delivered(third, account: bob);
    expect(sentTo(_slow), [first, third]);

    gate.complete();
    await delivered(second, account: alice);
    expect(sentTo(_slow), [first, third, second]);
  });

  test('a failure is recorded while it is signed again', () async {
    final ready = Completer<void>();
    fake
      ..mirrorAll([_fast])
      ..beforeCheck = ((server) async {
        if (server == _fast) await ready.future;
      })
      ..answerCheck(_slower, 402);
    queue = queueWith(mirrorMinSize: 0, checkUploadMinSize: 0);
    await uploadAll(
      [sha],
      to: const UrlSet.explicit([_slow, _fast, _slower]),
      account: alice,
    );
    await until(() => fake.uploads.isNotEmpty);
    ready.complete();
    await settle();
    expect((await queue.get(sha, account: alice))!.attempts, 0);

    final gate = Completer<void>();
    signerOf(alice).gate = gate.future;
    pass(const Duration(hours: 25));
    slow.complete();
    final failed = await waitFor(
      queue,
      sha,
      (r) => r.attempts == 1,
      account: alice,
    );
    expect(failed.ackedServers, [_slow]);
    expect(failed.lastErrors, {_slower: 'HTTP 402'});
    expect(failed.nextAttemptAt, greaterThan(clock));

    gate.complete();
    await waitFor(
      queue,
      sha,
      (r) => r.ackedServers.contains(_fast),
      account: alice,
    );
    expect(fake.mirrors, hasLength(1));
  });

  test('a signer that refuses it is asked once for every server', () async {
    final [first, second] = await putBlobs(cache, 2);
    const both = UrlSet.explicit([_slow, _slower]);
    await uploadAll([first, second], to: both, account: alice);
    await until(() => fake.uploads.length == 2);

    final signer = _RefusingSigner(alice);
    accounts.signers[alice] = signer;
    fake.beforeUpload = null;
    pass(const Duration(hours: 25));
    slow.complete();
    final rejected = await waitFor(
      queue,
      second,
      (r) => r.status == QueuedUploadStatus.rejected,
      account: alice,
    );
    expect(rejected.rejectionCauses, {
      _slow: RejectionCause.signer,
      _slower: RejectionCause.signer,
    });
    expect(signer.asked, 1);
    expect(sentTo(_slow), [first]);
    expect(sentTo(_slower), [first]);
  });

  test('a refusal settles the servers still waiting for a turn', () async {
    final slower = Completer<void>();
    fake.beforeUpload = (server) =>
        server == _slower ? slower.future : slow.future;
    final [first, second] = await putBlobs(cache, 2);
    const both = UrlSet.explicit([_slow, _slower]);
    await uploadAll([first, second], to: both, account: alice);
    await until(() => fake.uploads.length == 2);

    final signer = _RefusingSigner(alice);
    accounts.signers[alice] = signer;
    pass(const Duration(hours: 25));
    slow.complete();
    final rejected = await waitFor(
      queue,
      second,
      (r) => r.status == QueuedUploadStatus.rejected,
      account: alice,
    );
    expect(rejected.rejectedServers.keys, {_slow, _slower});

    slower.complete();
    await delivered(first, account: alice);
    await settle();
    expect(signer.asked, 1);
    expect(sentTo(_slower), [first]);
  });

  test('a signer that fails leaves the record to retry', () async {
    final [first, second] = await putBlobs(cache, 2);
    await uploadAll([first, second], account: alice);
    await until(() => fake.uploads.isNotEmpty);

    signerOf(alice).error = TimeoutException('bunker out of reach');
    pass(const Duration(hours: 25));
    slow.complete();
    final failed = await waitFor(
      queue,
      second,
      (r) => r.attempts == 1,
      account: alice,
    );
    expect(failed.status, QueuedUploadStatus.pending);
    expect(failed.lastErrors[_slow], contains('bunker out of reach'));

    signerOf(alice).error = null;
    clock = failed.nextAttemptAt;
    await queue.retryNow();
    await delivered(second, account: alice);
    expect(sentTo(_slow), [first, second]);
  });

  test('remove ends the wait for the signature', () async {
    final [first, second, third] = await putBlobs(cache, 3);
    await uploadAll([first, second], account: alice);
    await uploadAll([third], account: bob);
    await until(() => fake.uploads.isNotEmpty);

    signerOf(alice).gate = Completer<void>().future;
    pass(const Duration(hours: 25));
    slow.complete();
    await delivered(third, account: bob);
    await queue.remove(second, account: alice);
    await queue.sync();
    expect(sentTo(_slow), [first, third]);
  });

  test('a mirror that waited for a long upload has it signed again', () async {
    fake.mirrorAll([_fast]);
    queue = queueWith(mirrorMinSize: 0);
    final [blob] = await putBlobs(cache, 1);
    await uploadAll(
      [blob],
      to: const UrlSet.explicit([_slow, _fast]),
      account: alice,
    );
    await until(() => fake.uploads.isNotEmpty);
    await settle();

    pass(const Duration(hours: 25));
    slow.complete();
    expect((await delivered(blob, account: alice)).attempts, 1);
    expect(fake.uploads, hasLength(1));
    expect(fake.mirrors, hasLength(1));
    expect(signerOf(alice).signatures, 2);
  });
}

class _RefusingSigner extends FakeSigner {
  _RefusingSigner(super.publicKey);

  int asked = 0;

  @override
  Future<Never> sign(event) async {
    asked++;
    throw SignerRequestRejectedException(requestId: '$asked');
  }
}
