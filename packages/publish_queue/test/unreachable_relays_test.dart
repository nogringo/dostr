import 'dart:async';

import 'package:dostr_publish_queue/dostr_publish_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

import 'support/fake_publisher.dart';
import 'support/helpers.dart';

const _gone = UrlSet.explicit(['wss://gone']);

void main() {
  late FakePublisher fake;
  late int clock;

  setUp(() {
    fake = FakePublisher();
    clock = 0;
  });

  Future<PublishQueue> newQueue({
    PublishQueueStore? store,
    int maxUnreachableRounds = 12,
    Stream<bool>? onlineSignal,
  }) async {
    final queue = PublishQueue(
      publishFn: fake.fn,
      store: store ?? MemoryPublishQueueStore(),
      tickInterval: const Duration(hours: 1),
      initialBackoff: const Duration(seconds: 10),
      maxBackoff: const Duration(seconds: 10),
      maxUnreachableRounds: maxUnreachableRounds,
      maxConcurrentPublishes: 1,
      onlineSignal: onlineSignal ?? Stream.value(true),
      now: () => clock,
    )..start();
    await Future<void>.delayed(Duration.zero);
    return queue;
  }

  test('an unreachable relay is tried once for every event owed it', () async {
    final queue = await newQueue();
    final events = [
      for (var seed = 1; seed <= 5; seed++) makeEvent(seed: seed),
    ];

    for (final event in events) {
      await queue.publish(event, relaySet: _gone);
    }
    for (final event in events) {
      final record = await waitFor(
        queue,
        event.id,
        (r) => r.unreachableRounds.isNotEmpty,
      );
      expect(record.unreachableRounds, {'wss://gone': 1});
      expect(record.lastErrors, {'wss://gone': 'no response'});
    }
    expect(fake.calls, hasLength(1));

    await queue.dispose();
  });

  test('an event owed a dead relay is cut off without trying it', () async {
    final queue = await newQueue(maxUnreachableRounds: 2);
    final first = makeEvent(seed: 1);
    final second = makeEvent(seed: 2);

    await queue.publish(first, relaySet: _gone);
    await waitFor(queue, first.id, (r) => r.unreachableRounds.isNotEmpty);
    clock += const Duration(seconds: 10).inMilliseconds;
    await queue.retryNow();
    await waitFor(
      queue,
      first.id,
      (r) => r.status == QueuedPublishStatus.failed,
    );

    await queue.publish(second, relaySet: _gone);
    final failed = await waitFor(
      queue,
      second.id,
      (r) => r.status == QueuedPublishStatus.failed,
    );
    expect(failed.terminalErrors, {
      'wss://gone': 'max-inaccessible-attempts: no response',
    });
    expect(failed.attempts, 0);
    expect(fake.calls, hasLength(2));

    await queue.dispose();
  });

  test('a relay cut off is retried once it answers again', () async {
    final queue = await newQueue(maxUnreachableRounds: 1);
    final first = makeEvent(seed: 1);
    await queue.publish(first, relaySet: _gone);
    await waitFor(
      queue,
      first.id,
      (r) => r.status == QueuedPublishStatus.failed,
    );

    fake.ack('wss://gone');
    clock += const Duration(seconds: 10).inMilliseconds;
    await queue.publish(makeEvent(seed: 2), relaySet: _gone);
    final reopened = await waitFor(
      queue,
      first.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );
    expect(reopened.terminalErrors, isEmpty);
    expect(reopened.unreachableRounds, isEmpty);
    expect(reopened.failedAt, isNull);

    await queue.dispose();
  });

  test('a relay cut off before a restart is retried once it answers', () async {
    final store = MemoryPublishQueueStore();
    final before = await newQueue(store: store, maxUnreachableRounds: 1);
    final first = makeEvent(seed: 1);
    await before.publish(first, relaySet: _gone);
    await waitFor(
      before,
      first.id,
      (r) => r.status == QueuedPublishStatus.failed,
    );
    await before.dispose();

    fake.ack('wss://gone');
    final after = await newQueue(store: store);
    await after.publish(makeEvent(seed: 2), relaySet: _gone);
    await waitFor(
      after,
      first.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );

    await after.dispose();
  });

  test('a relay cut off is tried again every maxBackoff', () async {
    final queue = await newQueue(maxUnreachableRounds: 1);
    final event = makeEvent();
    await queue.publish(event, relaySet: _gone);
    await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.failed,
    );

    await queue.retryNow();
    clock += const Duration(seconds: 10).inMilliseconds;
    await queue.retryNow();
    await waitFor(queue, event.id, (r) => r.attempts == 2);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await queue.retryNow();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(fake.calls, hasLength(2));

    fake.ack('wss://gone');
    clock += const Duration(seconds: 10).inMilliseconds;
    await queue.retryNow();
    final delivered = await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );
    expect(delivered.terminalErrors, isEmpty);
    expect(fake.calls, hasLength(3));

    await queue.dispose();
  });

  test('a relay cut off is tried again once back online only', () async {
    final online = StreamController<bool>();
    final queue = await newQueue(
      maxUnreachableRounds: 1,
      onlineSignal: online.stream,
    );
    online.add(true);
    await Future<void>.delayed(Duration.zero);
    final event = makeEvent();
    await queue.publish(event, relaySet: _gone);
    await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.failed,
    );

    online.add(false);
    await Future<void>.delayed(Duration.zero);
    clock += const Duration(seconds: 10).inMilliseconds;
    await queue.retryNow();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(fake.calls, hasLength(1));

    online.add(true);
    await waitFor(queue, event.id, (r) => r.attempts == 2);
    expect(fake.calls, hasLength(2));

    await queue.dispose();
    await online.close();
  });

  test('publish again tries a relay cut off from the first round', () async {
    final queue = await newQueue(maxUnreachableRounds: 1);
    final event = makeEvent();
    await queue.publish(event, relaySet: _gone);
    await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.failed,
    );

    fake.ack('wss://gone');
    final reopened = await queue.publish(event, relaySet: _gone);
    expect(reopened.status, QueuedPublishStatus.pending);
    expect(reopened.terminalErrors, isEmpty);
    expect(reopened.unreachableRounds, isEmpty);
    await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );
    expect(fake.calls, hasLength(2));

    await queue.dispose();
  });

  test('the waits end when the device comes back online', () async {
    final online = StreamController<bool>();
    final queue = await newQueue(onlineSignal: online.stream);
    online.add(true);
    await Future<void>.delayed(Duration.zero);

    final first = makeEvent(seed: 1);
    await queue.publish(first, relaySet: _gone);
    await waitFor(queue, first.id, (_) => fake.calls.isNotEmpty);
    online
      ..add(false)
      ..add(true);
    await Future<void>.delayed(Duration.zero);

    final second = makeEvent(seed: 2);
    await queue.publish(second, relaySet: _gone);
    await waitFor(queue, second.id, (r) => r.attempts >= 1);
    expect(fake.calls, hasLength(2));

    await queue.dispose();
    await online.close();
  });
}
