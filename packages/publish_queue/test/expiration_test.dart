import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_publish_queue/dostr_publish_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

import 'support/fake_publisher.dart';
import 'support/helpers.dart';

const _relays = UrlSet.explicit(['wss://a', 'wss://b']);

void main() {
  late FakePublisher fake;
  late int clock;

  setUp(() {
    fake = FakePublisher();
    clock = const Duration(seconds: 1000).inMilliseconds;
  });

  PublishQueue newQueue() => PublishQueue(
    publishFn: fake.fn,
    store: MemoryPublishQueueStore(),
    initialBackoff: const Duration(seconds: 10),
    maxBackoff: const Duration(seconds: 10),
    onlineSignal: Stream.value(true),
    now: () => clock,
  );

  Nip01Event expiringAt(int seconds) => makeEvent(
    tags: [
      ['expiration', '$seconds'],
    ],
  );

  test('publish rejects an event past its expiration', () async {
    final queue = newQueue();

    await expectLater(
      queue.publish(expiringAt(1000), relaySet: _relays),
      throwsArgumentError,
    );
    expect(await queue.listAll(), isEmpty);

    await queue.dispose();
  });

  test('an event that expires while queued is no longer sent', () async {
    fake.ack('wss://a');
    final queue = newQueue();
    final event = expiringAt(1010);
    await queue.publish(event, relaySet: _relays);
    await waitFor(queue, event.id, (r) => r.attempts == 1);

    clock += const Duration(seconds: 10).inMilliseconds;
    await queue.retryNow();
    final expired = await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.failed,
    );
    expect(expired.ackedRelays, ['wss://a']);
    expect(expired.terminalErrors.keys, ['wss://b']);
    expect(expired.terminalErrors.values.single, startsWith('expired:'));
    expect(expired.lastErrors, isEmpty);
    expect(fake.relaysCalled, ['wss://a', 'wss://b']);

    await queue.dispose();
  });

  test('a push republish queues on an expired event is dropped', () async {
    fake.ackAll(['wss://a', 'wss://b']);
    final queue = newQueue();
    final event = expiringAt(1010);
    await queue.publish(event, relaySet: _relays);
    await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );

    clock += const Duration(seconds: 10).inMilliseconds;
    await queue.republish(event.id);
    final record = await waitFor(
      queue,
      event.id,
      (r) => r.forcedRelays == null,
    );
    expect(record.status, QueuedPublishStatus.delivered);
    expect(fake.relaysCalled, ['wss://a', 'wss://b']);

    await queue.dispose();
  });
}
