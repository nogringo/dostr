import 'dart:async';

import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_publish_queue/dostr_publish_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

import 'support/fake_publisher.dart';
import 'support/helpers.dart';

class _SlowStore extends MemoryPublishQueueStore {
  @override
  Future<void> put(Map<String, Map<String, Object?>> records) async {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await super.put(records);
  }
}

void main() {
  late FakePublisher fake;

  setUp(() {
    fake = FakePublisher()..gate = Completer();
  });

  PublishQueue newQueue({PublishQueueStore? store}) => PublishQueue(
    publishFn: fake.fn,
    store: store ?? MemoryPublishQueueStore(),
    initialBackoff: const Duration(hours: 1),
    maxBackoff: const Duration(hours: 1),
  );

  void acceptParkedAttempt(String relay) {
    final gate = fake.gate!;
    fake.gate = null;
    gate.complete({
      RelayUrl.parse(relay): const RelayPublishOutcome.accepted(),
    });
  }

  test('a republish during an attempt pushes once it is done', () async {
    final queue = newQueue();
    final event = makeEvent();
    await queue.publish(event, relaySet: const UrlSet.explicit(['wss://a']));
    await waitFor(queue, event.id, (_) => fake.calls.isNotEmpty);

    await queue.republish(event.id, relay: 'wss://a');
    fake.ack('wss://a');
    acceptParkedAttempt('wss://a');

    final pushed = await waitFor(
      queue,
      event.id,
      (r) => r.attempts == 2 && r.forcedRelays == null,
    );
    expect(pushed.status, QueuedPublishStatus.delivered);
    expect(fake.calls, hasLength(2));

    await queue.dispose();
  });

  test('a publish during an attempt keeps the acks it records', () async {
    final queue = newQueue(store: _SlowStore());
    final event = makeEvent();
    await queue.publish(event, relaySet: const UrlSet.explicit(['wss://a']));
    await waitFor(queue, event.id, (_) => fake.calls.isNotEmpty);

    acceptParkedAttempt('wss://a');
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await queue.publish(event, relaySet: const UrlSet.explicit(['wss://b']));
    fake.ack('wss://b');

    final delivered = await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );
    expect(delivered.ackedRelays, unorderedEquals(['wss://a', 'wss://b']));
    expect(delivered.attempts, 2);
    expect(fake.calls.last.relays, ['wss://b']);

    await queue.dispose();
  });

  group('while a relay is silent', () {
    late PublishQueue queue;
    late Completer<Map<RelayUrl, RelayPublishOutcome>> silent;
    final event = makeEvent();

    List<List<String>> relaysOfCalls() => [
      for (final call in fake.calls) call.relays,
    ];

    Future<void> settle() => Future.delayed(const Duration(milliseconds: 30));

    /// Publishes to [relays] with an attempt that stays parked on [silent].
    Future<void> publishParked(List<String> relays) async {
      silent = fake.gate = Completer();
      await queue.publish(event, relaySet: UrlSet.explicit(relays));
      await settle();
      fake.gate = null;
    }

    setUp(() => queue = newQueue());
    tearDown(() => queue.dispose());

    test('a relay publish adds gets the event at once', () async {
      await publishParked(['wss://silent']);

      fake.ack('wss://other');
      await queue.publish(
        event,
        relaySet: const UrlSet.explicit(['wss://other']),
      );
      final record = await waitFor(
        queue,
        event.id,
        (r) => r.ackedRelays.isNotEmpty,
      );
      expect(record.ackedRelays, ['wss://other']);
      expect(record.status, QueuedPublishStatus.pending);
      expect(record.onlineFailures, 0);

      silent.complete({
        RelayUrl.parse('wss://silent'): const RelayPublishOutcome.accepted(),
      });
      await waitFor(
        queue,
        event.id,
        (r) => r.status == QueuedPublishStatus.delivered,
      );
      await settle();
      expect(relaysOfCalls(), [
        ['wss://silent'],
        ['wss://other'],
      ]);
    });

    test('a relay republish adds gets the event at once', () async {
      await publishParked(['wss://silent']);

      fake.ack('wss://other');
      await queue.republish(event.id, relay: 'wss://other');
      final record = await waitFor(
        queue,
        event.id,
        (r) => r.ackedRelays.isNotEmpty,
      );
      expect(record.ackedRelays, ['wss://other']);
      expect(record.forcedRelays, isNull);
      expect(relaysOfCalls().last, ['wss://other']);
    });

    test('a relay set that needs a lookup is resolved at once', () async {
      await queue.dispose();
      queue = PublishQueue(
        publishFn: fake.fn,
        store: MemoryPublishQueueStore(),
        relayListFn: (_, _) async => const UrlListLookup.found(['wss://other']),
      );
      await publishParked(['wss://silent']);

      fake.ack('wss://other');
      await queue.publish(event, relaySet: UrlSet.outbox(event.pubkey));
      final record = await waitFor(
        queue,
        event.id,
        (r) => r.ackedRelays.isNotEmpty,
      );
      expect(record.relays, ['wss://silent', 'wss://other']);
      expect(record.ackedRelays, ['wss://other']);
    });

    test('republish pushes to it once done, to the others at once', () async {
      fake.gate = null;
      fake.ack('wss://a');
      await queue.publish(event, relaySet: const UrlSet.explicit(['wss://a']));
      await waitFor(queue, event.id, (r) => r.deliveredAt != null);
      await publishParked(['wss://silent']);
      fake.calls.clear();

      await queue.republish(event.id);
      final pushed = await waitFor(
        queue,
        event.id,
        (r) => r.forcedRelays?.length == 1,
      );
      expect(pushed.forcedRelays, ['wss://silent']);
      expect(relaysOfCalls(), [
        ['wss://a'],
      ]);

      fake.ack('wss://silent');
      silent.complete(const {});
      await waitFor(
        queue,
        event.id,
        (r) => r.status == QueuedPublishStatus.delivered,
      );
      await settle();
      expect(relaysOfCalls(), [
        ['wss://a'],
        ['wss://silent'],
      ]);
      expect((await queue.get(event.id))!.forcedRelays, isNull);
    });

    test('a push to another relay leaves the one being sent as is', () async {
      fake.gate = null;
      fake.ackAll(['wss://a', 'wss://b']);
      await queue.publish(
        event,
        relaySet: const UrlSet.explicit(['wss://a', 'wss://b']),
      );
      await waitFor(queue, event.id, (r) => r.deliveredAt != null);
      fake.calls.clear();

      silent = fake.gate = Completer();
      await queue.republish(event.id, relay: 'wss://a');
      await settle();
      fake.gate = null;
      await queue.republish(event.id, relay: 'wss://b');
      await settle();
      expect((await queue.get(event.id))!.forcedRelays, ['wss://a']);

      silent.complete(const {});
      await settle();
      expect((await queue.get(event.id))!.forcedRelays, isNull);
      expect(relaysOfCalls(), [
        ['wss://a'],
        ['wss://b'],
      ]);
    });

    test('asked again, it is retried once, not in a loop', () async {
      await publishParked(['wss://silent']);
      final first = silent;
      await publishParked(['wss://other']);
      final second = silent;
      expect(relaysOfCalls(), [
        ['wss://silent'],
        ['wss://other'],
      ]);

      first.complete(const {});
      await settle();
      second.complete(const {});
      await settle();
      expect(relaysOfCalls(), [
        ['wss://silent'],
        ['wss://other'],
        ['wss://silent'],
      ]);
      expect(queue.watchPending().first, completion(hasLength(1)));
    });

    test('what it does leaves the answer of another relay as is', () async {
      final dead = RelayUrl.parse('wss://dead');
      fake.gate = null;
      fake
        ..fail('wss://dead')
        ..ack('wss://live');
      final earlier = makeEvent(seed: 2);
      await queue.publish(
        earlier,
        relaySet: const UrlSet.explicit(['wss://dead', 'wss://live']),
      );
      await waitFor(queue, earlier.id, (r) => r.attempts == 1);
      await publishParked(['wss://silent', 'wss://dead']);
      expect(relaysOfCalls().last, ['wss://silent']);

      fake.refuse('wss://dead', message: 'rate-limited: slow down');
      await queue.republish(event.id, relay: 'wss://dead');
      await waitFor(queue, event.id, (r) => r.lastErrors.containsKey(dead));

      silent.complete({
        RelayUrl.parse('wss://silent'): const RelayPublishOutcome.accepted(),
      });
      final record = await waitFor(
        queue,
        event.id,
        (r) => r.ackedRelays.isNotEmpty,
      );
      expect(record.lastErrors, {dead: 'rate-limited: slow down'});
      expect(record.unreachableRounds, isEmpty);
    });
  });

  test('a republish adds to the push not sent yet', () async {
    fake.gate = null;
    fake.ackAll(['wss://a', 'wss://b', 'wss://c']);
    final queue = newQueue();
    final event = makeEvent();
    await queue.publish(
      event,
      relaySet: const UrlSet.explicit(['wss://a', 'wss://b', 'wss://c']),
    );
    await waitFor(queue, event.id, (r) => r.deliveredAt != null);
    fake.calls.clear();

    await Future.wait([
      queue.republish(event.id, relay: 'wss://a'),
      queue.republish(event.id, relay: 'wss://b'),
    ]);
    await waitFor(queue, event.id, (r) => r.forcedRelays == null);
    expect([
      for (final call in fake.calls) ...call.relays,
    ], unorderedEquals(['wss://a', 'wss://b']));

    await queue.dispose();
  });

  test('a push queued again after a cancel is not lost', () async {
    fake.gate = null;
    fake.ack('wss://a');
    final queue = newQueue();
    final event = makeEvent();
    await queue.publish(event, relaySet: const UrlSet.explicit(['wss://a']));
    await waitFor(queue, event.id, (r) => r.deliveredAt != null);
    fake.calls.clear();

    final first = fake.gate = Completer();
    await queue.republish(event.id, relay: 'wss://a');
    await waitFor(queue, event.id, (_) => fake.calls.isNotEmpty);
    fake.gate = null;
    await queue.cancel(event.id);
    await queue.republish(event.id, relay: 'wss://a');
    first.complete(const {});
    await waitFor(queue, event.id, (_) => fake.calls.length == 2);
    await waitFor(queue, event.id, (r) => r.forcedRelays == null);

    await queue.dispose();
  });

  test('a publish called before a clear is cleared with it', () async {
    final queue = newQueue();
    final event = makeEvent();

    final publishing = queue.publish(
      event,
      relaySet: const UrlSet.explicit(['wss://a']),
      account: 'alice',
    );
    await queue.clearLocalAccountData(account: 'alice');
    await publishing;
    expect(await queue.get(event.id, account: 'alice'), isNull);

    await queue.dispose();
  });
}
