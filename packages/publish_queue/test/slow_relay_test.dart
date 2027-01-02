import 'dart:async';

import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_publish_queue/dostr_publish_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

import 'support/fake_publisher.dart';
import 'support/helpers.dart';

const _fast = 'wss://fast';
const _slow = 'wss://slow';
const _both = UrlSet.explicit([_fast, _slow]);

const _backoff = Duration(seconds: 10);

void main() {
  late FakePublisher fake;
  late MemoryPublishQueueStore store;
  late int clock;
  late PublishQueue queue;

  PublishQueue newQueue({int maxConcurrentPublishes = 1}) => PublishQueue(
    publishFn: fake.fn,
    store: store,
    tickInterval: const Duration(hours: 1),
    initialBackoff: _backoff,
    maxBackoff: const Duration(hours: 1),
    maxConcurrentPublishes: maxConcurrentPublishes,
    now: () => clock,
  );

  setUp(() {
    fake = FakePublisher()
      ..ackAll([_fast, _slow])
      ..slow[_slow] = Completer();
    store = MemoryPublishQueueStore();
    clock = 1000000;
    queue = newQueue();
  });
  tearDown(() => queue.dispose());

  Future<void> settle() => Future.delayed(const Duration(milliseconds: 10));

  void slowAnswers() => fake.slow.remove(_slow)!.complete();

  Future<List<String>> publishAll(int count, {UrlSet relaySet = _both}) async {
    final events = [
      for (var seed = 1; seed <= count; seed++) makeEvent(seed: seed),
    ];
    for (final event in events) {
      await queue.publish(event, relaySet: relaySet);
    }
    await settle();
    return [for (final event in events) event.id];
  }

  Future<QueuedPublish> record(String id) async => (await queue.get(id))!;

  test('holds back no other relay, and gets every event in order', () async {
    await queue.dispose();
    queue = newQueue(maxConcurrentPublishes: 2);
    final ids = await publishAll(5);

    expect(fake.sentTo(_fast), ids);
    expect(fake.sentTo(_slow), ids.take(2));
    for (final id in ids.skip(2)) {
      expect((await record(id)).ackedRelays, [_fast]);
    }

    slowAnswers();
    for (final id in ids) {
      await waitFor(
        queue,
        id,
        (r) => r.status == QueuedPublishStatus.delivered,
      );
    }
    expect(fake.sentTo(_slow), ids);
    expect(fake.sentTo(_fast), ids);
  });

  test('a relay that failed is retried after its own backoff while the event '
      'waits for its turn', () async {
    fake.refuse(_fast, message: 'rate-limited: slow down');
    final [_, second] = await publishAll(2);
    expect((await record(second)).lastErrors, {
      _fast: 'rate-limited: slow down',
    });

    fake.ack(_fast);
    await queue.retryNow();
    await settle();
    expect((await record(second)).ackedRelays, isEmpty);

    clock += _backoff.inMilliseconds;
    await queue.retryNow();
    await settle();
    expect((await record(second)).ackedRelays, [_fast]);
    expect(fake.sentTo(_slow), hasLength(1));
  });

  group('after a restart before its turn came', () {
    late String second;
    late QueuedPublish failed;

    setUp(() async {
      fake.refuse(_fast, message: 'rate-limited: slow down');
      second = (await publishAll(2)).last;
      failed = await record(second);
      expect(failed.nextAttemptAt, greaterThan(clock));
      await queue.dispose();

      fake.slow.clear();
      queue = newQueue();
    });

    test('gets the event at once, and no other before its backoff', () async {
      queue.start();
      final sent = await waitFor(
        queue,
        second,
        (r) => r.ackedRelays.contains(_slow),
      );
      await settle();
      expect(sent.nextAttemptAt, failed.nextAttemptAt);
      expect(sent.onlineFailures, 1);
      expect(fake.sentTo(_fast).where((id) => id == second), hasLength(1));

      fake.ack(_fast);
      clock = failed.nextAttemptAt;
      await queue.retryNow();
      await waitFor(
        queue,
        second,
        (r) => r.status == QueuedPublishStatus.delivered,
      );
      expect(fake.sentTo(_slow).where((id) => id == second), hasLength(1));
    });

    test('goes with the relay that failed when publish asks for the event '
        'during the scan', () async {
      fake.ack(_fast);
      await queue.get(second);
      final published = queue.publish(makeEvent(seed: 2), relaySet: _both);
      await queue.retryNow();
      await published;
      await waitFor(
        queue,
        second,
        (r) => r.status == QueuedPublishStatus.delivered,
      );
      expect(fake.sentTo(_slow).where((id) => id == second), hasLength(1));
    });
  });

  group('a relay that failed in an earlier round', () {
    late String event;

    /// The event is in line again for the slow relay, held by another one.
    Future<void> failBothThenHoldSlow() async {
      fake
        ..refuse(_fast, message: 'rate-limited: slow down')
        ..refuse(_slow, message: 'rate-limited: slow down')
        ..slow.clear();
      event = (await publishAll(1)).single;
      expect((await record(event)).lastErrors, hasLength(2));

      fake
        ..ack(_slow)
        ..slow[_slow] = Completer();
      await queue.publish(
        makeEvent(seed: 2),
        relaySet: const UrlSet.explicit([_slow]),
      );
      await settle();
      clock = (await record(event)).nextAttemptAt;
      await queue.retryNow();
      await settle();
    }

    test('gets the event at once after a restart before its turn came, and no '
        'other before its backoff', () async {
      await failBothThenHoldSlow();
      final failed = await record(event);
      expect(failed.onlineFailures, 2);
      expect(failed.nextAttemptAt, greaterThan(clock));
      await queue.dispose();

      fake.slow.clear();
      queue = newQueue()..start();
      final sent = await waitFor(
        queue,
        event,
        (r) => r.ackedRelays.contains(_slow),
      );
      await settle();
      expect(sent.nextAttemptAt, failed.nextAttemptAt);
      expect(fake.sentTo(_fast).where((id) => id == event), hasLength(2));
    });

    test(
      'is not put off by the one that fails once its wait is over',
      () async {
        await failBothThenHoldSlow();
        clock = (await record(event)).nextAttemptAt;
        fake.refuse(_slow, message: 'rate-limited: slow down');
        slowAnswers();
        await settle();
        expect((await record(event)).nextAttemptAt, greaterThan(clock));

        fake.ack(_fast);
        await queue.retryNow();
        await settle();
        expect((await record(event)).ackedRelays, [_fast]);
        expect(fake.sentTo(_slow).where((id) => id == event), hasLength(2));
      },
    );
  });

  test('the relays that each fail in turn grow the backoff once', () async {
    const relays = ['wss://a', 'wss://b', 'wss://c'];
    for (final relay in relays) {
      fake.refuse(relay, message: 'rate-limited: slow down');
      fake.slow[relay] = Completer();
    }
    final [_, second] = await publishAll(
      2,
      relaySet: const UrlSet.explicit(relays),
    );
    for (final relay in relays) {
      fake.slow.remove(relay)!.complete();
      await settle();
    }

    final failed = await record(second);
    expect(failed.lastErrors.keys, unorderedEquals(relays));
    expect(failed.onlineFailures, 1);
    expect(failed.nextAttemptAt, clock + _backoff.inMilliseconds);
  });

  test('a relay without an answer is tried once until the attempt tells '
      'whether it is unreachable', () async {
    const dead = 'wss://dead';
    final ids = await publishAll(
      3,
      relaySet: const UrlSet.explicit([dead, _slow]),
    );
    expect(fake.sentTo(dead), ids.take(1));

    slowAnswers();
    for (final id in ids) {
      final skipped = await waitFor(
        queue,
        id,
        (r) => r.ackedRelays.isNotEmpty && r.lastErrors.isNotEmpty,
      );
      expect(skipped.unreachableRounds, {dead: 1});
    }
    expect(fake.sentTo(dead), ids.take(1));
  });

  test('a relay found unreachable is due again after its own wait while the '
      'event waits for its turn', () async {
    const dead = 'wss://dead';
    await queue.publish(
      makeEvent(seed: 9),
      relaySet: const UrlSet.explicit([dead, _fast]),
    );
    await settle();
    await publishAll(1, relaySet: const UrlSet.explicit([_slow]));
    final event = makeEvent(seed: 2);
    await queue.publish(event, relaySet: const UrlSet.explicit([dead, _slow]));
    await settle();
    final skipped = await record(event.id);
    expect(skipped.unreachableRounds, {dead: 1});
    expect(skipped.nextAttemptAt, clock + _backoff.inMilliseconds);

    fake.ack(dead);
    clock += _backoff.inMilliseconds;
    await queue.retryNow();
    await settle();
    expect((await record(event.id)).ackedRelays, [dead]);
  });

  group('an event in line for it', () {
    test('is not sent once cancelled, removed or expired', () async {
      await publishAll(1);
      final cancelled = makeEvent(seed: 2);
      final removed = makeEvent(seed: 3);
      final expired = makeEvent(
        tags: [
          ['expiration', '${clock ~/ 1000 + 1}'],
        ],
      );
      for (final event in [cancelled, removed, expired]) {
        await queue.publish(event, relaySet: _both);
      }
      await settle();

      await queue.cancel(cancelled.id);
      await queue.remove(removed.id);
      clock += const Duration(seconds: 1).inMilliseconds;
      slowAnswers();
      await settle();
      expect(fake.sentTo(_slow), hasLength(1));
      expect(
        (await record(expired.id)).terminalErrors[RelayUrl.parse(_slow)],
        startsWith('expired:'),
      );
    });

    test('is sent once when reopened before its turn', () async {
      final [_, second] = await publishAll(2);
      await queue.cancel(second);
      await queue.publish(makeEvent(seed: 2), relaySet: _both);
      slowAnswers();
      await waitFor(
        queue,
        second,
        (r) => r.status == QueuedPublishStatus.delivered,
      );
      await settle();
      expect(fake.sentTo(_slow).where((id) => id == second), hasLength(1));
    });

    test('is sent once when republish pushes it before its turn', () async {
      final [_, second] = await publishAll(2);
      await queue.republish(second, relay: _slow);
      slowAnswers();
      final pushed = await waitFor(
        queue,
        second,
        (r) => r.status == QueuedPublishStatus.delivered,
      );
      await settle();
      expect(pushed.forcedRelays, isNull);
      expect(fake.sentTo(_slow).where((id) => id == second), hasLength(1));
    });

    test('is left to a newer version queued before its turn', () async {
      await publishAll(1);
      final older = makeEvent(kind: 10002, createdAt: 1, content: 'older');
      final newer = makeEvent(kind: 10002, createdAt: 2, content: 'newer');
      await queue.publish(older, relaySet: _both);
      await settle();
      await queue.publish(newer, relaySet: _both);
      await settle();

      slowAnswers();
      await waitFor(
        queue,
        newer.id,
        (r) => r.status == QueuedPublishStatus.delivered,
      );
      expect(fake.sentTo(_slow).skip(1), [newer.id]);
      await queue.retryNow();
      await waitFor(
        queue,
        older.id,
        (r) => r.status == QueuedPublishStatus.superseded,
      );
    });

    test('is not sent once the queue is disposed', () async {
      await publishAll(3);
      await queue.dispose().timeout(const Duration(seconds: 1));
      slowAnswers();
      await settle();
      expect(fake.sentTo(_slow), hasLength(1));
    });
  });
}
