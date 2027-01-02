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
const _b = UrlSet.explicit(['https://b']);

/// Blobs queued while the signer of their account has not answered yet.
void main() {
  late BlossomCache cache;
  late FakeBlossom fake;
  late FakeSigner signer;
  late Completer<void> answer;
  late UploadQueue queue;

  setUp(() async {
    cache = await openCache();
    fake = FakeBlossom()..ackAll(['https://a', 'https://b']);
    final accounts = FakeAccounts();
    signer = accounts.signers[alice]!;
    answer = Completer<void>();
    signer.gate = answer.future;
    queue = newQueue(
      cache: cache,
      store: MemoryUploadQueueStore(),
      httpClient: fake.client,
      accounts: accounts,
    );
  });

  tearDown(() => queue.dispose());

  Future<void> settle() => Future.delayed(const Duration(milliseconds: 30));

  Future<void> upload(List<String> hashes, {UrlSet to = _a}) async {
    for (final hash in hashes) {
      await queue.upload(hash, serverSet: to, account: alice);
    }
    await settle();
  }

  Future<void> reach(List<String> hashes, QueuedUploadStatus status) async {
    for (final hash in hashes) {
      await waitFor(queue, hash, (r) => r.status == status, account: alice);
    }
  }

  test('share the next signature', () async {
    final hashes = await putBlobs(cache, 50);
    await upload(hashes);
    expect(signer.requests, 1);

    answer.complete();
    await reach(hashes, QueuedUploadStatus.delivered);
    expect(signer.requests, 3, reason: 'for 1, 32 and 17 blobs');
    expect([for (final call in fake.calls) call.sha256], hashes);
  });

  test('wait for no signature that covers 32 blobs already', () async {
    final hashes = await putBlobs(cache, 40);
    for (final hash in hashes) {
      await queue.enqueue(hash, serverSet: _a, account: alice);
    }
    unawaited(queue.sync());
    await settle();
    expect(signer.requests, 2);

    answer.complete();
    await reach(hashes, QueuedUploadStatus.delivered);
    expect(signer.requests, 2);
  });

  test('wait for none with other servers', () async {
    final [first, second] = await putBlobs(cache, 2);
    await upload([first]);
    await upload([second], to: _b);
    expect(signer.requests, 2);
  });

  test('ask again when that signature is turned down', () async {
    final [first, ...others] = await putBlobs(cache, 4);
    signer.error = SignerRequestRejectedException();
    await upload([first, ...others]);

    final next = Completer<void>();
    signer.gate = next.future;
    answer.complete();
    await reach([first], QueuedUploadStatus.rejected);
    await settle();
    expect(signer.requests, 2);

    signer.error = null;
    next.complete();
    await reach(others, QueuedUploadStatus.delivered);
    expect(signer.requests, 2);
  });

  test('are not signed for once removed', () async {
    final [first, removed, last] = await putBlobs(cache, 3);
    await upload([first, removed, last]);
    await queue.remove(removed, account: alice);
    await queue.remove(last, account: alice);

    answer.complete();
    await reach([first], QueuedUploadStatus.delivered);
    await settle();
    expect(signer.requests, 1);
  });

  test('are not signed for after dispose', () async {
    await upload(await putBlobs(cache, 3));
    await queue.dispose().timeout(const Duration(seconds: 1));

    answer.complete();
    await settle();
    expect(signer.requests, 1);
  });
}
