import 'dart:async';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:dostr_upload_queue/dostr_upload_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

import 'support/fake_blossom.dart';
import 'support/helpers.dart';

const _ab = UrlSet.explicit(['https://a', 'https://b']);

void main() {
  late MemoryUploadQueueStore store;
  late BlossomCache cache;
  late FakeBlossom fake;

  setUp(() async {
    store = MemoryUploadQueueStore();
    cache = await openCache();
    fake = FakeBlossom();
  });

  UploadQueue queueWith() =>
      newQueue(cache: cache, store: store, httpClient: fake.client);

  Future<void> until(bool Function() condition) async {
    for (var i = 0; i < 400 && !condition(); i++) {
      await Future.delayed(const Duration(milliseconds: 5));
    }
    expect(condition(), isTrue);
  }

  test('follows the bytes each server takes, then gives null', () async {
    fake.ackAll(['https://a', 'https://b']);
    final answering = Completer<void>();
    fake.beforeUpload = (_) => answering.future;
    final queue = queueWith();
    final seen = <UploadProgress?>[];
    final watching = queue.watchProgress(sha).listen(seen.add);

    await queue.upload(sha, serverSet: _ab);
    await until(
      () => seen.lastOrNull?.sent.values.every((sent) => sent == 8) ?? false,
    );
    expect(seen.first, isNull, reason: 'nothing is sent before the attempt');
    expect(seen.last!.size, 8);
    expect(seen.last!.sent, {'https://a': 8, 'https://b': 8});

    answering.complete();
    await waitFor(queue, sha, (r) => r.status == QueuedUploadStatus.delivered);
    await pumpEventQueue();
    expect(seen.last, isNull);

    await watching.cancel();
    await queue.dispose();
  });

  test('ends once the queue is disposed', () async {
    final queue = queueWith();
    final progress = queue.watchProgress(sha).toList();

    await queue.dispose();

    expect(await progress, [null]);
  });
}
