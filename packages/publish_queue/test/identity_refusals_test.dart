import 'dart:async';

import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_publish_queue/dostr_publish_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

import 'support/fake_publisher.dart';
import 'support/helpers.dart';

const _members = UrlSet.explicit(['wss://members']);
const _refusal = 'identityNotAllowed: auth-required: members only';

void main() {
  late FakePublisher fake;
  late int clock;

  setUp(() {
    fake = FakePublisher();
    clock = 0;
  });

  void askForIdentity(String relay) => fake.fail(
    relay,
    kind: RelayFailureKind.identityNotAllowed,
    detail: 'auth-required: members only',
  );

  Future<PublishQueue> newQueue({int maxUnreachableRounds = 12}) async {
    final queue = PublishQueue(
      publishFn: fake.fn,
      store: MemoryPublishQueueStore(),
      tickInterval: const Duration(hours: 1),
      initialBackoff: const Duration(seconds: 10),
      maxBackoff: const Duration(seconds: 10),
      maxUnreachableRounds: maxUnreachableRounds,
      onlineSignal: Stream.value(true),
      now: () => clock,
    )..start();
    await Future<void>.delayed(Duration.zero);
    return queue;
  }

  test('a relay asking for an identity is cut off after the cap', () async {
    askForIdentity('wss://members');
    final queue = await newQueue(maxUnreachableRounds: 2);
    final event = makeEvent();

    await queue.publish(event, relaySet: _members);
    final first = await waitFor(queue, event.id, (r) => r.attempts == 1);
    expect(first.status, QueuedPublishStatus.pending);
    expect(first.identityRefusals, {'wss://members': 1});
    expect(first.unreachableRounds, isEmpty);
    expect(first.lastErrors, {'wss://members': _refusal});

    clock += const Duration(seconds: 10).inMilliseconds;
    await queue.retryNow();
    final failed = await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.failed,
    );
    expect(failed.terminalErrors, {
      'wss://members': 'max-identity-refusals: $_refusal',
    });
    expect(failed.identityRefusals, {'wss://members': 2});
    expect(failed.lastErrors, isEmpty);

    await queue.dispose();
  });

  test('a relay cut off for an identity is tried on its record alone, '
      'every maxBackoff', () async {
    askForIdentity('wss://members');
    final queue = await newQueue(maxUnreachableRounds: 1);
    final refused = makeEvent(seed: 1);
    await queue.publish(refused, relaySet: _members);
    await waitFor(
      queue,
      refused.id,
      (r) => r.status == QueuedPublishStatus.failed,
    );

    fake.ack('wss://members');
    final other = makeEvent(seed: 2);
    await queue.publish(other, relaySet: _members);
    await waitFor(
      queue,
      other.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );
    await queue.retryNow();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    expect((await queue.get(refused.id))!.status, QueuedPublishStatus.failed);
    expect(fake.calls, hasLength(2));

    clock += const Duration(seconds: 10).inMilliseconds;
    await queue.retryNow();
    final delivered = await waitFor(
      queue,
      refused.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );
    expect(delivered.terminalErrors, isEmpty);
    expect(delivered.identityRefusals, isEmpty);
    expect(fake.calls, hasLength(3));

    await queue.dispose();
  });

  test('publish again gives a relay cut off for an identity a fresh '
      'start', () async {
    askForIdentity('wss://members');
    final queue = await newQueue(maxUnreachableRounds: 1);
    final event = makeEvent();
    await queue.publish(event, relaySet: _members);
    await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.failed,
    );

    fake.ack('wss://members');
    final reopened = await queue.publish(event, relaySet: _members);
    expect(reopened.status, QueuedPublishStatus.pending);
    expect(reopened.terminalErrors, isEmpty);
    expect(reopened.identityRefusals, isEmpty);
    await waitFor(
      queue,
      event.id,
      (r) => r.status == QueuedPublishStatus.delivered,
    );

    await queue.dispose();
  });

  test('a relay asking for an identity answers, which reopens the records '
      'that cut it off as unreachable', () async {
    fake.timeOut('wss://members');
    final queue = await newQueue(maxUnreachableRounds: 1);
    final silent = makeEvent(seed: 1);
    await queue.publish(silent, relaySet: _members);
    final cutOff = await waitFor(
      queue,
      silent.id,
      (r) => r.status == QueuedPublishStatus.failed,
    );
    expect(cutOff.terminalErrors, {
      'wss://members': 'max-inaccessible-attempts: timed out',
    });

    askForIdentity('wss://members');
    clock += const Duration(seconds: 10).inMilliseconds;
    await queue.publish(makeEvent(seed: 2), relaySet: _members);
    final refused = await waitFor(
      queue,
      silent.id,
      (r) => r.identityRefusals.isNotEmpty,
    );
    expect(refused.unreachableRounds, isEmpty);
    expect(refused.terminalErrors, {
      'wss://members': 'max-identity-refusals: $_refusal',
    });

    await queue.dispose();
  });
}
