import 'dart:async';

import 'package:dostr_publish_queue/dostr_publish_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

import 'support/fake_publisher.dart';
import 'support/helpers.dart';

class FakeRelayLists {
  final Map<String, UrlListLookup> answers = {};
  final List<String> calls = [];
  Completer<void>? gate;

  void set(String pubkey, UrlListKind kind, UrlListLookup answer) =>
      answers['${kind.name}|$pubkey'] = answer;

  UrlListFn get fn => (pubkey, kind) async {
    final id = '${kind.name}|$pubkey';
    calls.add(id);
    await gate?.future;
    return answers[id] ?? const UrlListLookup.unavailable('offline');
  };
}

void main() {
  group('PublishQueue with a relay set', () {
    late MemoryPublishQueueStore store;

    setUp(() {
      store = MemoryPublishQueueStore();
    });

    PublishQueue queueFor(FakePublisher fake, FakeRelayLists? lists) =>
        PublishQueue(
          publishFn: fake.fn,
          relayListFn: lists?.fn,
          store: store,
          initialBackoff: const Duration(milliseconds: 5),
          maxBackoff: const Duration(milliseconds: 5),
        );

    test('persists unresolved without waiting for the lookup', () async {
      final fake = FakePublisher()..ack('wss://w');
      final lists = FakeRelayLists()
        ..gate = Completer<void>()
        ..set('p', UrlListKind.outbox, const UrlListLookup.found(['wss://w/']));
      final queue = queueFor(fake, lists);

      final event = makeEvent();
      final record = await queue.publish(
        event,
        relaySet: const UrlSet.outbox('p'),
      );
      expect(record.status, QueuedPublishStatus.pending);
      expect(record.relays, isEmpty);
      expect(record.pendingRelaySet, isA<OutboxUrls>());
      expect(fake.calls, isEmpty);

      lists.gate!.complete();
      final delivered = await waitFor(
        queue,
        event.id,
        (r) => r.status == QueuedPublishStatus.delivered,
      );
      expect(delivered.relays, ['wss://w']);
      expect(delivered.pendingRelaySet, isNull);

      await queue.dispose();
    });

    test('an unavailable lookup backs off and is retried', () async {
      final fake = FakePublisher()..ack('wss://w');
      final lists = FakeRelayLists();
      final queue = queueFor(fake, lists);

      final event = makeEvent();
      await queue.publish(event, relaySet: const UrlSet.outbox('p'));
      final waiting = await waitFor(
        queue,
        event.id,
        (r) => r.resolutionAttempts == 1,
      );
      expect(waiting.status, QueuedPublishStatus.pending);
      expect(waiting.resolutionError, contains('offline'));
      expect(fake.calls, isEmpty);

      lists.set(
        'p',
        UrlListKind.outbox,
        const UrlListLookup.found(['wss://w']),
      );
      await Future.delayed(const Duration(milliseconds: 20));
      await queue.retryNow();
      final delivered = await waitFor(
        queue,
        event.id,
        (r) => r.status == QueuedPublishStatus.delivered,
      );
      expect(delivered.resolutionAttempts, 0);
      expect(delivered.resolutionError, isNull);

      await queue.dispose();
    });

    test('freezes relays at the first successful resolution', () async {
      final fake = FakePublisher()..fail('wss://w');
      final lists = FakeRelayLists()
        ..set('p', UrlListKind.outbox, const UrlListLookup.found(['wss://w']));
      final queue = queueFor(fake, lists);

      final event = makeEvent();
      await queue.publish(event, relaySet: const UrlSet.outbox('p'));
      await waitFor(queue, event.id, (r) => r.attempts >= 1);

      lists.set(
        'p',
        UrlListKind.outbox,
        const UrlListLookup.found(['wss://x']),
      );
      await Future.delayed(const Duration(milliseconds: 20));
      await queue.retryNow();
      final retried = await waitFor(queue, event.id, (r) => r.attempts >= 2);
      expect(retried.relays, ['wss://w']);
      expect(lists.calls, ['outbox|p']);

      await queue.dispose();
    });

    test('a set resolving to no relay fails the entry', () async {
      final fake = FakePublisher();
      final lists = FakeRelayLists()
        ..set('p', UrlListKind.outbox, const UrlListLookup.notFound());
      final queue = queueFor(fake, lists);

      final event = makeEvent();
      await queue.publish(event, relaySet: const UrlSet.outbox('p'));
      final failed = await waitFor(
        queue,
        event.id,
        (r) => r.status == QueuedPublishStatus.failed,
      );
      expect(failed.resolutionError, 'relay set resolved to no relay');
      expect(fake.calls, isEmpty);

      await queue.dispose();
    });

    test('a new set on a delivered entry resolves and reopens it', () async {
      final fake = FakePublisher()..ackAll(['wss://a', 'wss://b']);
      final lists = FakeRelayLists()
        ..set('p', UrlListKind.inbox, const UrlListLookup.found(['wss://b']));
      final queue = queueFor(fake, lists);

      final event = makeEvent();
      await queue.publish(event, relaySet: const UrlSet.explicit(['wss://a']));
      await waitFor(
        queue,
        event.id,
        (r) => r.status == QueuedPublishStatus.delivered,
      );

      await queue.publish(event, relaySet: const UrlSet.inbox('p'));
      final delivered = await waitFor(
        queue,
        event.id,
        (r) =>
            r.status == QueuedPublishStatus.delivered &&
            r.ackedRelays.contains('wss://b'),
      );
      expect(delivered.relays, ['wss://a', 'wss://b']);

      await queue.dispose();
    });

    group('while the lookup does not conclude', () {
      late FakePublisher fake;
      late FakeRelayLists lists;
      late PublishQueue queue;
      final event = makeEvent();

      List<List<String>> relaysOfCalls() => [
        for (final call in fake.calls) call.relays,
      ];

      Future<void> settle() => Future.delayed(const Duration(milliseconds: 30));

      setUp(() {
        fake = FakePublisher()..ackAll(['wss://known', 'wss://found']);
        lists = FakeRelayLists();
        queue = PublishQueue(
          publishFn: fake.fn,
          relayListFn: lists.fn,
          store: store,
          initialBackoff: const Duration(hours: 1),
          maxBackoff: const Duration(hours: 1),
        );
      });
      tearDown(() => queue.dispose());

      test('relays added after the set get the event at once', () async {
        lists
          ..gate = Completer<void>()
          ..set(
            'p',
            UrlListKind.private,
            const UrlListLookup.found(['wss://known', 'wss://found']),
          );
        await queue.publish(event, relaySet: const UrlSet.private('p'));
        await queue.publish(
          event,
          relaySet: const UrlSet.explicit(['wss://known']),
        );
        final sent = await waitFor(
          queue,
          event.id,
          (r) => r.ackedRelays.isNotEmpty,
        );
        expect(sent.ackedRelays, ['wss://known']);
        expect(sent.status, QueuedPublishStatus.pending);
        expect(sent.deliveredAt, isNull);
        expect(sent.pendingRelaySet, const UrlSet.private('p'));

        lists.gate!.complete();
        final delivered = await waitFor(
          queue,
          event.id,
          (r) => r.status == QueuedPublishStatus.delivered,
        );
        expect(delivered.relays, ['wss://known', 'wss://found']);
        expect(relaysOfCalls(), [
          ['wss://known'],
          ['wss://found'],
        ]);
        expect(lists.calls, ['private|p']);
      });

      test('relays added before the set are tried again at once', () async {
        fake.refuse('wss://known', message: 'rate-limited: slow down');
        await queue.publish(
          event,
          relaySet: const UrlSet.explicit(['wss://known']),
        );
        await waitFor(queue, event.id, (r) => r.attempts == 1);

        fake.ack('wss://known');
        lists.gate = Completer<void>();
        await queue.publish(event, relaySet: const UrlSet.private('p'));
        final sent = await waitFor(
          queue,
          event.id,
          (r) => r.ackedRelays.isNotEmpty,
        );
        expect(sent.pendingRelaySet, const UrlSet.private('p'));
      });

      test('republish pushes to its relay at once', () async {
        lists.gate = Completer<void>();
        await queue.publish(event, relaySet: const UrlSet.private('p'));
        await queue.republish(event.id, relay: 'wss://known');
        final sent = await waitFor(
          queue,
          event.id,
          (r) => r.ackedRelays.isNotEmpty,
        );
        expect(sent.forcedRelays, isNull);
        expect(sent.status, QueuedPublishStatus.pending);
      });

      test('what is sent meanwhile leaves its backoff as is', () async {
        await queue.publish(event, relaySet: const UrlSet.private('p'));
        final waiting = await waitFor(
          queue,
          event.id,
          (r) => r.resolutionAttempts == 1,
        );

        await queue.publish(
          event,
          relaySet: const UrlSet.explicit(['wss://known']),
        );
        final sent = await waitFor(
          queue,
          event.id,
          (r) => r.ackedRelays.isNotEmpty,
        );
        await queue.retryNow();
        await settle();
        expect(sent.nextResolutionAt, waiting.nextResolutionAt);
        expect(lists.calls, ['private|p']);
        expect(relaysOfCalls(), [
          ['wss://known'],
        ]);
      });

      test('an unavailable lookup leaves the backoff of the relays', () async {
        fake.fail('wss://known');
        lists.gate = Completer<void>();
        await queue.publish(
          event,
          relaySet: const UrlSet.explicit(['wss://known']),
        );
        await queue.publish(event, relaySet: const UrlSet.private('p'));
        await settle();
        final failed = (await queue.get(event.id))!;
        expect(failed.lastErrors, isNotEmpty);
        fake.calls.clear();

        lists.gate!.complete();
        final record = await waitFor(
          queue,
          event.id,
          (r) => r.resolutionAttempts == 1,
        );
        expect(record.nextAttemptAt, failed.nextAttemptAt);
        await queue.retryNow();
        await settle();
        expect(fake.calls, isEmpty);
      });

      test('the relays found start over from the first backoff', () async {
        fake
          ..fail('wss://known')
          ..fail('wss://found');
        lists
          ..gate = Completer<void>()
          ..set(
            'p',
            UrlListKind.private,
            const UrlListLookup.found(['wss://found']),
          );
        await queue.publish(event, relaySet: const UrlSet.private('p'));
        await queue.publish(
          event,
          relaySet: const UrlSet.explicit(['wss://known']),
        );
        await waitFor(queue, event.id, (r) => r.onlineFailures == 1);

        lists.gate!.complete();
        final record = await waitFor(
          queue,
          event.id,
          (r) => r.lastErrors.length == 2,
        );
        expect(record.onlineFailures, 1);
      });

      test('a relay being sent to is not asked again once it ends', () async {
        lists
          ..gate = Completer<void>()
          ..set(
            'p',
            UrlListKind.private,
            const UrlListLookup.found(['wss://found']),
          );
        final silent = fake.gate = Completer();
        await queue.publish(event, relaySet: const UrlSet.private('p'));
        await queue.publish(
          event,
          relaySet: const UrlSet.explicit(['wss://silent']),
        );
        await settle();
        fake.gate = null;

        lists.gate!.complete();
        await waitFor(queue, event.id, (r) => r.ackedRelays.isNotEmpty);
        silent.complete(const {});
        await settle();
        expect(relaysOfCalls(), [
          ['wss://silent'],
          ['wss://found'],
        ]);
      });

      test('another set is looked up at once', () async {
        lists.gate = Completer<void>();
        await queue.publish(event, relaySet: const UrlSet.private('p'));
        await settle();
        await queue.cancel(event.id);

        lists
          ..gate = null
          ..set(
            'p',
            UrlListKind.outbox,
            const UrlListLookup.found(['wss://found']),
          );
        await queue.publish(event, relaySet: const UrlSet.outbox('p'));
        await waitFor(
          queue,
          event.id,
          (r) => r.status == QueuedPublishStatus.delivered,
        );
      });

      test('the known relays all settled, the record stays pending', () async {
        fake.refuse('wss://known', message: 'blocked: banned');
        await queue.publish(event, relaySet: const UrlSet.private('p'));
        await queue.publish(
          event,
          relaySet: const UrlSet.explicit(['wss://known']),
        );
        final refused = await waitFor(
          queue,
          event.id,
          (r) => r.terminalErrors.isNotEmpty,
        );
        expect(refused.status, QueuedPublishStatus.pending);
        expect(refused.failedAt, isNull);
        await queue.retryNow();
        await settle();
        expect((await queue.get(event.id))!.failedAt, isNull);
        expect(fake.calls, hasLength(1));
      });
    });

    test('an unresolved set survives a restart', () async {
      final fake = FakePublisher()..ack('wss://w');
      final first = queueFor(fake, FakeRelayLists());
      final event = makeEvent();
      await first.publish(event, relaySet: const UrlSet.dm('p'));
      await waitFor(first, event.id, (r) => r.resolutionAttempts >= 1);
      await first.dispose();

      final lists = FakeRelayLists()
        ..set('p', UrlListKind.outbox, const UrlListLookup.notFound())
        ..set('p', UrlListKind.dm, const UrlListLookup.found(['wss://w']));
      final second = queueFor(fake, lists);
      await Future.delayed(const Duration(milliseconds: 20));
      await second.retryNow();
      await waitFor(
        second,
        event.id,
        (r) => r.status == QueuedPublishStatus.delivered,
      );

      await second.dispose();
    });

    test('dispose abandons a resolution waiting on a lookup', () async {
      final fake = FakePublisher();
      final lists = FakeRelayLists()..gate = Completer<void>();
      final queue = queueFor(fake, lists);

      final event = makeEvent();
      await queue.publish(event, relaySet: const UrlSet.private('p'));
      while (lists.calls.isEmpty) {
        await Future.delayed(const Duration(milliseconds: 5));
      }
      await queue.dispose().timeout(const Duration(seconds: 1));

      final record = (await storedRecords(store)).single;
      expect(record.pendingRelaySet, isA<PrivateUrls>());
      expect(record.resolutionAttempts, 0);
      lists.gate!.complete();
    });

    test('an explicit-only set resolves at enqueue time', () async {
      final fake = FakePublisher()..ack('wss://b');
      final queue = queueFor(fake, null);

      final record = await queue.publish(
        makeEvent(),
        relaySet: const UrlSet.fallback([
          UrlSet.explicit([]),
          UrlSet.explicit(['wss://b']),
        ]),
      );
      expect(record.relays, ['wss://b']);
      expect(record.pendingRelaySet, isNull);

      await queue.dispose();
    });

    test('rejects invalid arguments', () async {
      final queue = queueFor(FakePublisher(), null);
      final event = makeEvent();
      expect(
        () => queue.publish(event, relaySet: const UrlSet.outbox('p')),
        throwsStateError,
      );
      for (final invalid in const [
        UrlSet.explicit([]),
        UrlSet.explicit(['', ' ']),
        UrlSet.fallback([UrlSet.explicit([]), UrlSet.union([])]),
        UrlSet.blossom('p'),
        UrlSet.union([
          UrlSet.explicit(['wss://a']),
          UrlSet.blossom('p'),
        ]),
      ]) {
        await expectLater(
          queue.publish(event, relaySet: invalid),
          throwsArgumentError,
        );
      }
      expect(await queue.listAll(), isEmpty);
      await queue.dispose();
    });
  });
}
