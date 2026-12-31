import 'dart:async';

import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_publish_queue/dostr_publish_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

import 'support/fake_publisher.dart';
import 'support/helpers.dart';

const _maxBackoff = Duration(seconds: 10);

void main() {
  late FakePublisher fake;
  late int clock;

  setUp(() {
    fake = FakePublisher();
    clock = 0;
  });

  Future<PublishQueue> newQueue({
    PublishFn? publishFn,
    int maxConcurrentPublishes = 10,
  }) async {
    final queue = PublishQueue(
      publishFn: publishFn ?? fake.fn,
      store: MemoryPublishQueueStore(),
      tickInterval: const Duration(hours: 1),
      initialBackoff: _maxBackoff,
      maxBackoff: _maxBackoff,
      maxUnreachableRounds: 1,
      maxConcurrentPublishes: maxConcurrentPublishes,
      onlineSignal: Stream.value(true),
      now: () => clock,
    )..start();
    await Future<void>.delayed(Duration.zero);
    return queue;
  }

  Future<void> tickAfterMaxBackoff(PublishQueue queue) async {
    clock += _maxBackoff.inMilliseconds;
    await queue.retryNow();
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }

  test('the relays an event was cut off from are tried together', () async {
    final queue = await newQueue();
    final event = makeEvent();
    await queue.publish(
      event,
      relaySet: const UrlSet.explicit(['wss://gone', 'wss://back']),
    );
    await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.failed,
    );

    fake.ack('wss://back');
    await tickAfterMaxBackoff(queue);
    final record = (await queue.get(event.id))!;
    expect(record.ackedRelays, ['wss://back']);
    expect(record.terminalErrors.keys, ['wss://gone']);
    expect(fake.calls, hasLength(2));

    await queue.dispose();
  });

  test('a silent relay does not hold up one cut off for an identity', () async {
    fake.fail('wss://members', kind: RelayFailureKind.identityNotAllowed);
    final queue = await newQueue();
    final event = makeEvent();
    await queue.publish(
      event,
      relaySet: const UrlSet.explicit(['wss://gone', 'wss://members']),
    );
    await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.failed,
    );

    fake.ack('wss://members');
    await tickAfterMaxBackoff(queue);
    final record = (await queue.get(event.id))!;
    expect(record.ackedRelays, ['wss://members']);
    expect(fake.calls, hasLength(2));

    await queue.dispose();
  });

  test('a relay cut off is tried while the event is retried on '
      'another', () async {
    fake.refuse('wss://busy', message: 'error: busy');
    final queue = await newQueue();
    final event = makeEvent();
    await queue.publish(
      event,
      relaySet: const UrlSet.explicit(['wss://busy', 'wss://back']),
    );
    await waitFor(queue, event.id, (r) => r.attempts == 1);

    fake.ack('wss://back');
    await tickAfterMaxBackoff(queue);
    final record = (await queue.get(event.id))!;
    expect(record.status, QueuedPublishStatus.pending);
    expect(record.ackedRelays, ['wss://back']);
    expect(record.lastErrors, {'wss://busy': 'error: busy'});

    await queue.dispose();
  });

  test('the try of a relay cut off does not hold up the retries on '
      'another', () async {
    fake.refuse('wss://busy', message: 'error: busy');
    var hang = false;
    final queue = await newQueue(
      publishFn: (event, relays, {account}) async {
        final outcomes = await fake.fn(event, relays, account: account);
        if (hang && relays.contains(RelayUrl.parse('wss://gone'))) {
          await Completer<void>().future;
        }
        return outcomes;
      },
    );
    final event = makeEvent();
    await queue.publish(
      event,
      relaySet: const UrlSet.explicit(['wss://busy', 'wss://gone']),
    );
    await waitFor(queue, event.id, (r) => r.attempts == 1);

    hang = true;
    await tickAfterMaxBackoff(queue);
    fake.ack('wss://busy');
    await tickAfterMaxBackoff(queue);
    expect((await queue.get(event.id))!.ackedRelays, ['wss://busy']);
    expect(fake.calls.where((call) => call.relays.contains('wss://gone')), [
      anything,
      anything,
    ]);

    await queue.dispose();
  });

  test('a tick during an attempt does not cut its backoff short', () async {
    final queue = await newQueue(maxConcurrentPublishes: 1);
    final gate = fake.gate = Completer();
    final event = makeEvent();
    await queue.publish(event, relaySet: const UrlSet.explicit(['wss://busy']));
    await Future<void>.delayed(const Duration(milliseconds: 5));

    await queue.retryNow();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    fake
      ..gate = null
      ..refuse('wss://busy', message: 'error: busy');
    gate.complete({
      RelayUrl.parse('wss://busy'): const RelayPublishOutcome.refused(
        'error: busy',
      ),
    });
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect((await queue.get(event.id))!.attempts, 1);
    expect(fake.calls, hasLength(1));

    await queue.dispose();
  });
}
