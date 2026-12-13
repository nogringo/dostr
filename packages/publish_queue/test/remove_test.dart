import 'dart:async';

import 'package:dostr_publish_queue/dostr_publish_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

import 'support/fake_publisher.dart';
import 'support/helpers.dart';

void main() {
  late FakePublisher fake;
  late int clock;

  setUp(() {
    fake = FakePublisher();
    clock = 1000;
  });

  PublishQueue newQueue({
    bool realClock = false,
    Duration? removeSettledAfter,
  }) => PublishQueue(
    publishFn: fake.fn,
    store: MemoryPublishQueueStore(),
    tickInterval: const Duration(milliseconds: 5),
    initialBackoff: const Duration(milliseconds: 5),
    maxBackoff: const Duration(milliseconds: 5),
    removeSettledAfter: removeSettledAfter,
    now: realClock ? null : () => clock,
  );

  DateTime at(int millis) => DateTime.fromMillisecondsSinceEpoch(millis);

  test('remove drops one record for good and returns it', () async {
    fake.fail('wss://a');
    final queue = newQueue(realClock: true)..start();
    final kept = makeEvent(seed: 1);
    final removed = makeEvent(seed: 2);
    await queue.publish(kept, relaySet: const UrlSet.explicit(['wss://a']));
    await queue.publish(removed, relaySet: const UrlSet.explicit(['wss://a']));

    expect((await queue.remove(removed.id))!.id, removed.id);
    expect(await queue.remove(removed.id), isNull);
    final pushes = fake.calls.where((c) => c.event.id == removed.id).length;
    await queue.retryNow();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(
      fake.calls.where((c) => c.event.id == removed.id),
      hasLength(pushes),
    );
    expect((await queue.listAll()).map((r) => r.id), [kept.id]);

    await queue.dispose();
  });

  test('removeSettled drops the records settled before a date', () async {
    fake.ack('wss://a');
    fake.fail('wss://b');
    final queue = newQueue();
    final old = makeEvent(seed: 1);
    final pending = makeEvent(seed: 2);
    final recent = makeEvent(seed: 3);

    await queue.publish(old, relaySet: const UrlSet.explicit(['wss://a']));
    await queue.publish(pending, relaySet: const UrlSet.explicit(['wss://b']));
    final settled = await waitFor(
      queue,
      old.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );
    expect(settled.settledAt, 1000);
    clock = 2000;
    await queue.publish(recent, relaySet: const UrlSet.explicit(['wss://a']));
    await waitFor(
      queue,
      recent.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );

    await queue.removeSettled(settledBefore: at(2000));
    expect(
      (await queue.listAll()).map((r) => r.id),
      unorderedEquals([pending.id, recent.id]),
    );

    await queue.dispose();
  });

  test(
    'removeSettled keeps a record queued long ago but settled late',
    () async {
      fake.fail('wss://a');
      final queue = newQueue();
      final event = makeEvent();
      await queue.publish(event, relaySet: const UrlSet.explicit(['wss://a']));
      await waitFor(queue, event.id, (r) => r.attempts >= 1);

      clock = 3000;
      fake.ack('wss://a');
      await queue.republish(event.id);
      await waitFor(
        queue,
        event.id,
        (r) => r.status == QueuedPublishStatus.delivered,
      );
      await queue.removeSettled(settledBefore: at(2000));
      expect(await queue.get(event.id), isNotNull);

      await queue.dispose();
    },
  );

  test('removeSettledAfter removes the records settled that long', () async {
    fake.ack('wss://a');
    fake.fail('wss://b');
    final queue = newQueue(removeSettledAfter: const Duration(seconds: 1))
      ..start();
    final delivered = makeEvent(seed: 1);
    final pending = makeEvent(seed: 2);
    await queue.publish(
      delivered,
      relaySet: const UrlSet.explicit(['wss://a']),
    );
    await queue.publish(pending, relaySet: const UrlSet.explicit(['wss://b']));
    await waitFor(
      queue,
      delivered.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );

    clock = 1900;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(await queue.get(delivered.id), isNotNull);

    clock = 2100;
    for (var i = 0; i < 100 && await queue.get(delivered.id) != null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(await queue.get(delivered.id), isNull);
    expect(await queue.get(pending.id), isNotNull);

    await queue.dispose();
  });

  test('the records settled 30 days ago are removed by default', () async {
    fake.ack('wss://a');
    final queue = PublishQueue(
      publishFn: fake.fn,
      store: MemoryPublishQueueStore(),
      tickInterval: const Duration(milliseconds: 5),
      now: () => clock,
    )..start();
    final event = makeEvent();
    await queue.publish(event, relaySet: const UrlSet.explicit(['wss://a']));
    await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );

    clock += const Duration(days: 30).inMilliseconds;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(await queue.get(event.id), isNotNull);

    clock += 1;
    for (var i = 0; i < 100 && await queue.get(event.id) != null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(await queue.get(event.id), isNull);

    await queue.dispose();
  });

  test('a null removeSettledAfter keeps the settled records', () async {
    fake.ack('wss://a');
    final queue = PublishQueue(
      publishFn: fake.fn,
      store: MemoryPublishQueueStore(),
      tickInterval: const Duration(milliseconds: 5),
      removeSettledAfter: null,
      now: () => clock,
    )..start();
    final event = makeEvent();
    await queue.publish(event, relaySet: const UrlSet.explicit(['wss://a']));
    await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );

    clock += const Duration(days: 365).inMilliseconds;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(await queue.get(event.id), isNotNull);

    await queue.dispose();
  });

  test('removeSettled keeps a record with a republish queued', () async {
    fake.ack('wss://a');
    final queue = newQueue();
    final event = makeEvent();
    await queue.publish(event, relaySet: const UrlSet.explicit(['wss://a']));
    await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );

    fake.gate = Completer();
    await queue.republish(event.id);
    await queue.removeSettled(settledBefore: at(2000));
    expect(await queue.get(event.id), isNotNull);

    fake.gate!.complete(const {});
    await queue.dispose();
  });
}
