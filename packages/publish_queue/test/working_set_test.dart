import 'dart:convert';

import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_publish_queue/dostr_publish_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

import 'support/fake_publisher.dart';
import 'support/helpers.dart';

const _relays = UrlSet.explicit(['wss://a']);

/// Keeps the records as JSON, as a store on disk does, and records the keys
/// the queue reads one by one.
class _DiskStore implements PublishQueueStore {
  final Map<String, String> _json = {};
  final List<String> reads = [];

  @override
  Stream<MapEntry<String, Map<String, Object?>>> readAll() async* {
    for (final MapEntry(:key, :value) in _json.entries.toList()) {
      yield MapEntry(key, _decode(value));
    }
  }

  @override
  Future<Map<String, Object?>?> read(String key) async {
    reads.add(key);
    return switch (_json[key]) {
      final json? => _decode(json),
      null => null,
    };
  }

  @override
  Future<void> put(Map<String, Map<String, Object?>> records) async {
    for (final MapEntry(:key, :value) in records.entries) {
      _json[key] = jsonEncode(value);
    }
  }

  @override
  Future<void> delete(List<String> keys) async => keys.forEach(_json.remove);

  static Map<String, Object?> _decode(String json) =>
      jsonDecode(json) as Map<String, Object?>;
}

void main() {
  late FakePublisher fake;
  late _DiskStore store;

  setUp(() {
    fake = FakePublisher()..ack('wss://a');
    store = _DiskStore();
  });

  PublishQueue newQueue() => PublishQueue(
    publishFn: fake.fn,
    store: store,
    tickInterval: const Duration(milliseconds: 5),
    initialBackoff: const Duration(milliseconds: 5),
    maxBackoff: const Duration(milliseconds: 5),
  )..start();

  Future<void> deliver(PublishQueue queue, Nip01Event event) async {
    await queue.publish(event, relaySet: _relays);
    await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );
  }

  test(
    'a settled record is read from the store, a pending one is not',
    () async {
      final queue = newQueue();
      final delivered = makeEvent(seed: 1);
      await deliver(queue, delivered);
      fake.fail('wss://a');
      final pending = makeEvent(seed: 2);
      await queue.publish(pending, relaySet: _relays);

      store.reads.clear();
      expect(
        (await queue.get(pending.id))!.status,
        QueuedPublishStatus.pending,
      );
      expect(store.reads, isEmpty);
      expect(
        (await queue.get(delivered.id))!.status,
        QueuedPublishStatus.delivered,
      );
      expect(store.reads, [delivered.id]);

      await queue.dispose();
    },
  );

  test('after a restart, a delivered newer version supersedes an older '
      'one', () async {
    final before = newQueue();
    final newer = makeEvent(kind: 10002, createdAt: 200, seed: 2);
    await deliver(before, newer);
    await before.dispose();

    final after = newQueue();
    final older = makeEvent(kind: 10002, createdAt: 100, seed: 1);
    final stored = await after.publish(older, relaySet: _relays);
    expect(stored.status, QueuedPublishStatus.superseded);
    expect(stored.supersededBy, newer.id);

    await after.dispose();
  });

  test('after a restart, a delivered deletion request cancels the event it '
      'deletes', () async {
    final before = newQueue();
    final note = makeEvent(seed: 1);
    final deletion = Nip01Event(
      pubkey: 'a' * 64,
      kind: 5,
      tags: [
        ['e', note.id],
      ],
      content: '',
      sig: fakeSig,
    );
    await deliver(before, deletion);
    await before.dispose();

    final after = newQueue();
    final stored = await after.publish(note, relaySet: _relays);
    expect(stored.status, QueuedPublishStatus.cancelled);
    expect(stored.deletedBy, deletion.id);

    await after.dispose();
  });

  test(
    'listAll, watch, republish and remove read the settled records',
    () async {
      final before = newQueue();
      final first = makeEvent(seed: 1);
      final second = makeEvent(seed: 2);
      await deliver(before, first);
      await deliver(before, second);
      await before.dispose();

      final queue = newQueue();
      expect((await queue.listAll()).map((r) => r.id), [first.id, second.id]);
      expect(
        (await queue.watch(first.id).first)!.status,
        QueuedPublishStatus.delivered,
      );

      final pushes = fake.calls.length;
      await queue.republish(first.id);
      final republished = await waitFor(
        queue,
        first.id,
        (r) => r.attempts == 2,
      );
      expect(republished.status, QueuedPublishStatus.delivered);
      expect(fake.calls, hasLength(pushes + 1));

      expect((await queue.remove(second.id))!.id, second.id);
      expect((await queue.listAll()).map((r) => r.id), [first.id]);

      await queue.dispose();
    },
  );
}
