import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_publish_queue/dostr_publish_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

import 'support/fake_publisher.dart';
import 'support/helpers.dart';

const _relays = UrlSet.explicit(['wss://a']);

Nip01Event _deletion({
  String pubkey = 'a',
  List<String> ids = const [],
  List<String> addresses = const [],
  int createdAt = 1000,
}) => Nip01Event(
  pubkey: pubkey * 64,
  kind: 5,
  createdAt: createdAt,
  tags: [
    for (final id in ids) ['e', id],
    for (final address in addresses) ['a', address],
  ],
  content: '',
  sig: fakeSig,
);

void main() {
  late FakePublisher fake;

  setUp(() {
    fake = FakePublisher();
    fake.fail('wss://a');
  });

  PublishQueue newQueue() => PublishQueue(
    publishFn: fake.fn,
    store: MemoryPublishQueueStore(),
    tickInterval: const Duration(milliseconds: 5),
    initialBackoff: const Duration(milliseconds: 5),
    maxBackoff: const Duration(milliseconds: 5),
  )..start();

  int pushesOf(Nip01Event event) =>
      fake.calls.where((c) => c.event.id == event.id).length;

  test('a deletion request cancels the pending records of the event it '
      'deletes, whatever their account', () async {
    final queue = newQueue();
    final note = makeEvent();
    await queue.publish(note, relaySet: _relays, account: 'alice');
    await waitFor(queue, note.id, (r) => r.attempts >= 1, account: 'alice');

    final deletion = _deletion(ids: [note.id]);
    await queue.publish(deletion, relaySet: _relays, account: 'bob');
    final cancelled = (await queue.get(note.id, account: 'alice'))!;
    expect(cancelled.status, QueuedPublishStatus.cancelled);
    expect(cancelled.deletedBy, deletion.id);
    expect(cancelled.cancelledAt, isNotNull);

    final pushes = pushesOf(note);
    await waitFor(queue, deletion.id, (r) => r.attempts >= 3, account: 'bob');
    expect(pushesOf(note), pushes);

    await queue.dispose();
  });

  test('an event queued after its deletion request is never sent', () async {
    final queue = newQueue();
    final note = makeEvent();
    final deletion = _deletion(ids: [note.id]);
    await queue.publish(deletion, relaySet: _relays);

    final queued = await queue.publish(note, relaySet: _relays);
    expect(queued.status, QueuedPublishStatus.cancelled);
    expect(queued.deletedBy, deletion.id);
    await waitFor(queue, deletion.id, (r) => r.attempts >= 2);
    expect(pushesOf(note), 0);

    await queue.dispose();
  });

  test('a deletion request signed by another key cancels nothing', () async {
    final queue = newQueue();
    final note = makeEvent(pubkey: 'a');
    await queue.publish(note, relaySet: _relays);
    await queue.publish(
      _deletion(pubkey: 'b', ids: [note.id]),
      relaySet: _relays,
    );

    final record = (await queue.get(note.id))!;
    expect(record.status, QueuedPublishStatus.pending);
    expect(record.deletedBy, isNull);

    await queue.dispose();
  });

  test(
    'the recipient of a gift wrap deletes it, the sender does not',
    () async {
      final queue = newQueue();
      Nip01Event wrap(String recipient) => Nip01Event(
        pubkey: 'e' * 64,
        kind: 1059,
        createdAt: 500,
        tags: [
          ['p', recipient * 64],
        ],
        content: 'sealed for $recipient',
        sig: fakeSig,
      );
      final toSelf = wrap('a');
      final toOther = wrap('c');
      await queue.publish(toSelf, relaySet: _relays);
      await queue.publish(toOther, relaySet: _relays);

      await queue.publish(
        _deletion(pubkey: 'a', ids: [toSelf.id, toOther.id]),
        relaySet: _relays,
      );
      expect(
        (await queue.get(toSelf.id))!.status,
        QueuedPublishStatus.cancelled,
      );
      expect(
        (await queue.get(toOther.id))!.status,
        QueuedPublishStatus.pending,
      );

      await queue.dispose();
    },
  );

  test(
    'an address deletion cancels the versions up to its created_at',
    () async {
      final queue = newQueue();
      Nip01Event version(int createdAt) => Nip01Event(
        pubkey: 'a' * 64,
        kind: 30023,
        createdAt: createdAt,
        tags: [
          ['d', 'post'],
        ],
        content: 'v$createdAt',
        sig: fakeSig,
      );
      final older = version(100);
      final newer = version(300);
      await queue.publish(older, relaySet: _relays);
      await queue.publish(newer, relaySet: _relays);

      await queue.publish(
        _deletion(addresses: ['30023:${'a' * 64}:post'], createdAt: 200),
        relaySet: _relays,
      );
      expect(
        (await queue.get(older.id))!.status,
        QueuedPublishStatus.cancelled,
      );
      expect((await queue.get(newer.id))!.status, QueuedPublishStatus.pending);

      await queue.dispose();
    },
  );

  test('a delivered record keeps its status', () async {
    fake.ack('wss://a');
    final queue = newQueue();
    final note = makeEvent();
    await queue.publish(note, relaySet: _relays);
    await waitFor(
      queue,
      note.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );

    await queue.publish(_deletion(ids: [note.id]), relaySet: _relays);
    final record = (await queue.get(note.id))!;
    expect(record.status, QueuedPublishStatus.delivered);
    expect(record.deletedBy, isNull);

    await queue.dispose();
  });

  test('publish reopens a deleted record once its deletion request is '
      'cancelled', () async {
    final queue = newQueue();
    final note = makeEvent();
    final deletion = _deletion(ids: [note.id]);
    await queue.publish(note, relaySet: _relays);
    await queue.publish(deletion, relaySet: _relays);

    expect(
      (await queue.publish(note, relaySet: _relays)).status,
      QueuedPublishStatus.cancelled,
    );
    await queue.cancel(deletion.id);
    final reopened = await queue.publish(note, relaySet: _relays);
    expect(reopened.status, QueuedPublishStatus.pending);
    expect(reopened.deletedBy, isNull);
    expect(reopened.cancelledAt, isNull);

    await queue.dispose();
  });

  test('a deletion request never cancels another one', () async {
    final queue = newQueue();
    final first = _deletion(ids: ['f' * 64]);
    await queue.publish(first, relaySet: _relays);
    await queue.publish(
      _deletion(ids: [first.id], createdAt: 2000),
      relaySet: _relays,
    );

    expect((await queue.get(first.id))!.status, QueuedPublishStatus.pending);

    await queue.dispose();
  });
}
