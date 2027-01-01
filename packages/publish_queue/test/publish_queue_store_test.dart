import 'dart:async';

import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_publish_queue/dostr_publish_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

import 'support/fake_publisher.dart';
import 'support/helpers.dart';

const _relays = UrlSet.explicit(['wss://a']);

class _FlakyStore extends MemoryPublishQueueStore {
  bool refuseReads = false;

  /// Reads fail after giving that many records.
  int? failReadsAfter;
  bool refuseWrites = false;
  Duration writeDelay = Duration.zero;

  @override
  Stream<MapEntry<String, Map<String, Object?>>> readAll() async* {
    if (refuseReads) throw StateError('read refused');
    var given = 0;
    await for (final entry in super.readAll()) {
      if (given == failReadsAfter) throw StateError('read failed midway');
      given++;
      yield entry;
    }
  }

  @override
  Future<void> put(Map<String, Map<String, Object?>> records) async {
    if (refuseWrites) throw StateError('write refused');
    await Future<void>.delayed(writeDelay);
    return super.put(records);
  }
}

void main() {
  late _FlakyStore store;
  late FakePublisher fake;

  setUp(() {
    store = _FlakyStore();
    fake = FakePublisher()..ack('wss://a');
  });

  PublishQueue newQueue() => PublishQueue(publishFn: fake.fn, store: store);

  test('a write the store refuses changes nothing', () async {
    final queue = newQueue();
    final event = makeEvent();

    store.refuseWrites = true;
    await expectLater(
      queue.publish(event, relaySet: _relays),
      throwsA(isA<StateError>()),
    );
    expect(await queue.get(event.id), isNull);

    store.refuseWrites = false;
    await queue.publish(event, relaySet: _relays);
    await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );

    await queue.dispose();
  });

  test('onError gets a write the store refuses in the background', () async {
    final errors = <Object>[];
    fake.gate = Completer();
    final queue = PublishQueue(
      publishFn: fake.fn,
      store: store,
      onError: (error, _) => errors.add(error),
    );
    final event = makeEvent();
    await queue.publish(event, relaySet: _relays);
    await waitFor(queue, event.id, (_) => fake.calls.isNotEmpty);

    store.refuseWrites = true;
    fake.gate!.complete({
      RelayUrl.parse('wss://a'): const RelayPublishOutcome.accepted(),
    });
    for (var i = 0; i < 100 && errors.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(errors.single, isA<StateError>());
    expect((await queue.get(event.id))!.attempts, 0);

    store.refuseWrites = false;
    await queue.dispose();
  });

  test('a read the store refuses is tried again on the next call', () async {
    final event = makeEvent();
    await newQueue().publish(event, relaySet: _relays);

    final queue = newQueue();
    store.refuseReads = true;
    await expectLater(queue.get(event.id), throwsA(isA<StateError>()));
    store.refuseReads = false;
    expect(await queue.get(event.id), isNotNull);

    await queue.dispose();
  });

  test('a read that fails midway starts over on the next call', () async {
    final first = makeEvent(seed: 1);
    final second = makeEvent(seed: 2);
    final writer = newQueue();
    await writer.publish(first, relaySet: _relays);
    await writer.publish(second, relaySet: _relays);
    await writer.dispose();

    final queue = newQueue();
    store.failReadsAfter = 1;
    await expectLater(queue.listAll(), throwsA(isA<StateError>()));
    store.failReadsAfter = null;
    expect((await queue.listAll()).map((r) => r.id), [first.id, second.id]);
    expect((await queue.get(first.id))!.id, first.id);

    await queue.dispose();
  });

  test(
    'a stored record the queue cannot read is reported and skipped',
    () async {
      await store.put({
        'broken': {'id': 'broken'},
      });
      final errors = <Object>[];
      final queue = PublishQueue(
        publishFn: fake.fn,
        store: store,
        onError: (error, _) => errors.add(error),
      );
      final event = makeEvent();
      await queue.publish(event, relaySet: _relays);

      expect([for (final r in await queue.listAll()) r.id], [event.id]);
      expect(
        errors.single,
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('broken'),
        ),
      );
      expect((await storedMaps(store)).keys, contains('broken'));

      await queue.clearAllLocalData();
      expect(await storedMaps(store), isEmpty);

      await queue.dispose();
    },
  );

  test('clearLocalAccountData removes the unreadable records of it', () async {
    await store.put({
      'alice|broken': {'id': 'broken'},
      'bob|broken': {'id': 'broken'},
    });
    final queue = PublishQueue(
      publishFn: fake.fn,
      store: store,
      onError: (_, _) {},
    );

    await queue.clearLocalAccountData(account: 'alice');
    expect((await storedMaps(store)).keys, ['bob|broken']);

    await queue.dispose();
  });

  test('watch and watchPending end once the queue is disposed', () async {
    final queue = newQueue();
    final watched = queue.watch('absent').toList();
    final pending = queue.watchPending().toList();
    await Future<void>.delayed(Duration.zero);

    await queue.dispose();
    expect(await watched, [null]);
    expect(await pending, [isEmpty]);
    await expectLater(queue.watch('absent'), emitsThrough(emitsDone));
  });

  test('watch emits the record, then each write of it', () async {
    final queue = newQueue();
    final event = makeEvent();

    final statuses = expectLater(
      queue.watch(event.id).map((r) => r?.status),
      emitsInOrder([
        null,
        QueuedPublishStatus.pending,
        QueuedPublishStatus.delivered,
      ]),
    );
    await Future<void>.delayed(Duration.zero);
    await queue.publish(event, relaySet: _relays);
    await statuses;

    await queue.dispose();
  });

  test('watchPending drops a record once delivered', () async {
    final queue = newQueue();
    final event = makeEvent();

    final pending = expectLater(
      queue.watchPending().map((records) => [for (final r in records) r.id]),
      emitsInOrder([
        isEmpty,
        [event.id],
        isEmpty,
      ]),
    );
    await Future<void>.delayed(Duration.zero);
    await queue.publish(event, relaySet: _relays);
    await pending;

    await queue.dispose();
  });

  test('records are listed by creation, whatever the order they were written '
      'in', () async {
    var clock = 2000;
    PublishQueue newClockedQueue() =>
        PublishQueue(publishFn: fake.fn, store: store, now: () => clock);
    List<String> idsOf(List<QueuedPublish> records) => [
      for (final r in records) r.id,
    ];
    final first = makeEvent(seed: 1);
    final second = makeEvent(seed: 2);
    const b = UrlSet.explicit(['wss://b']);

    final before = newClockedQueue();
    await before.publish(second, relaySet: b);
    clock = 1000;
    await before.publish(first, relaySet: _relays);
    await waitFor(
      before,
      first.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );
    expect(idsOf(await before.watchPending().first), [second.id]);
    await before.publish(first, relaySet: b);
    expect(idsOf(await before.watchPending().first), [first.id, second.id]);
    await before.dispose();

    final after = newClockedQueue();
    expect(idsOf(await after.watchPending().first), [first.id, second.id]);
    expect(idsOf(await after.listAll()), [first.id, second.id]);
    await after.dispose();
  });

  test('watchPending gives no list for a push of a settled record', () async {
    final queue = newQueue();
    final event = makeEvent();
    await queue.publish(event, relaySet: _relays);
    await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );

    final pending = queue.watchPending().toList();
    await queue.republish(event.id);
    await waitFor(queue, event.id, (r) => r.attempts == 2);
    await queue.dispose();
    expect(await pending, [isEmpty]);
  });

  test('dispose waits for the writes the caller did not await', () async {
    fake.gate = Completer<Map<RelayUrl, RelayPublishOutcome>>();
    final queue = newQueue();
    final event = makeEvent();
    await queue.publish(event, relaySet: _relays);

    store.writeDelay = const Duration(milliseconds: 20);
    unawaited(queue.cancel(event.id));
    await queue.dispose();
    expect(
      (await storedRecords(store)).single.status,
      QueuedPublishStatus.cancelled,
    );
  });
}
