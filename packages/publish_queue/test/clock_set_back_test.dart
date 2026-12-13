import 'dart:async';

import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_publish_queue/dostr_publish_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

import 'support/fake_publisher.dart';
import 'support/helpers.dart';

const _gone = UrlSet.explicit(['wss://gone']);
final _twoDays = const Duration(days: 2).inMilliseconds;

void main() {
  late FakePublisher fake;
  late int clock;

  setUp(() {
    fake = FakePublisher();
    clock = const Duration(days: 10).inMilliseconds;
  });

  Future<PublishQueue> newQueue({
    int maxUnreachableRounds = 12,
    Stream<bool>? onlineSignal,
  }) async {
    final queue = PublishQueue(
      publishFn: fake.fn,
      store: MemoryPublishQueueStore(),
      tickInterval: const Duration(hours: 1),
      initialBackoff: const Duration(seconds: 10),
      maxBackoff: const Duration(minutes: 1),
      maxUnreachableRounds: maxUnreachableRounds,
      onlineSignal: onlineSignal ?? Stream.value(true),
      now: () => clock,
    )..start();
    await Future<void>.delayed(Duration.zero);
    return queue;
  }

  test(
    'an entry waiting out its backoff is due once the clock is set back',
    () async {
      fake.refuse('wss://slow', message: 'rate-limited: slow down');
      final queue = await newQueue();
      final event = makeEvent();
      await queue.publish(
        event,
        relaySet: const UrlSet.explicit(['wss://slow']),
      );
      await waitFor(queue, event.id, (r) => r.attempts == 1);

      await queue.retryNow();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(fake.calls, hasLength(1));

      clock -= _twoDays;
      await queue.retryNow();
      final retried = await waitFor(queue, event.id, (r) => r.attempts == 2);
      expect(
        retried.nextAttemptAt,
        lessThanOrEqualTo(clock + const Duration(minutes: 1).inMilliseconds),
      );

      await queue.dispose();
    },
  );

  test(
    'a relay found unreachable is tried once the clock is set back',
    () async {
      final queue = await newQueue();
      final first = makeEvent(seed: 1);
      await queue.publish(first, relaySet: _gone);
      await waitFor(queue, first.id, (r) => r.unreachableRounds.isNotEmpty);

      clock -= _twoDays;
      final second = makeEvent(seed: 2);
      await queue.publish(second, relaySet: _gone);
      await waitFor(queue, second.id, (r) => r.attempts == 1);
      expect(fake.calls, hasLength(2));

      await queue.dispose();
    },
  );

  test('a relay cut off is tried once the clock is set back', () async {
    final queue = await newQueue(maxUnreachableRounds: 1);
    final event = makeEvent();
    await queue.publish(event, relaySet: _gone);
    await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.failed,
    );
    clock += const Duration(minutes: 1).inMilliseconds;
    await queue.retryNow();
    await waitFor(queue, event.id, (r) => r.attempts == 2);

    await queue.retryNow();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect(fake.calls, hasLength(2));

    clock -= _twoDays;
    await queue.retryNow();
    await waitFor(queue, event.id, (r) => r.attempts == 3);

    await queue.dispose();
  });

  test(
    'a relay cut off for an identity is tried once the clock is set back',
    () async {
      fake.fail(
        'wss://members',
        kind: RelayFailureKind.identityNotAllowed,
        detail: 'auth-required: members only',
      );
      final queue = await newQueue(maxUnreachableRounds: 1);
      final event = makeEvent();
      await queue.publish(
        event,
        relaySet: const UrlSet.explicit(['wss://members']),
      );
      await waitFor(
        queue,
        event.id,
        (r) => r.status == QueuedPublishStatus.failed,
      );

      await queue.retryNow();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(fake.calls, hasLength(1));

      clock -= _twoDays;
      await queue.retryNow();
      await waitFor(queue, event.id, (r) => r.attempts == 2);

      await queue.dispose();
    },
  );

  test('an answer from before the clock was set back does not make an '
      'offline attempt online', () async {
    final online = StreamController<bool>();
    final queue = await newQueue(onlineSignal: online.stream);
    online.add(true);
    await Future<void>.delayed(Duration.zero);
    fake.ack('wss://up');
    final answered = makeEvent(seed: 1);
    await queue.publish(
      answered,
      relaySet: const UrlSet.explicit(['wss://up']),
    );
    await waitFor(
      queue,
      answered.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );

    online.add(false);
    await Future<void>.delayed(Duration.zero);
    clock -= _twoDays;
    final offline = makeEvent(seed: 2);
    await queue.publish(offline, relaySet: _gone);
    final record = await waitFor(queue, offline.id, (r) => r.attempts == 1);
    expect(record.unreachableRounds, isEmpty);
    expect(record.onlineFailures, 0);

    await queue.dispose();
    await online.close();
  });
}
