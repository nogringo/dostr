import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_publish_queue/src/queued_publish.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

import 'support/helpers.dart';

RelayUrl _relay(String url) => RelayUrl.parse(url);

QueuedPublish _record({
  Nip01Event? event,
  String? account,
  List<String> relays = const ['wss://relay.example'],
  List<String> ackedRelays = const [],
  Map<String, String> lastErrors = const {},
  Map<String, String> terminalErrors = const {},
  Map<String, int> unreachableRounds = const {},
  int attempts = 0,
  int onlineFailures = 0,
  int? failedAt,
}) {
  return newQueuedPublish(
    event ?? makeEvent(),
    account: account,
    relays: relays.map(_relay).toList(),
    now: 0,
  ).copyWith(
    ackedRelays: ackedRelays.map(_relay).toList(),
    lastErrors: lastErrors.map((k, v) => MapEntry(_relay(k), v)),
    terminalErrors: terminalErrors.map((k, v) => MapEntry(_relay(k), v)),
    unreachableRounds: unreachableRounds.map((k, v) => MapEntry(_relay(k), v)),
    attempts: attempts,
    onlineFailures: onlineFailures,
    failedAt: failedAt,
  );
}

void main() {
  group('QueuedPublish', () {
    test('remainingRelays excludes acked and terminal relays', () {
      final r = _record(
        relays: const ['wss://a', 'wss://b', 'wss://c'],
        ackedRelays: const ['wss://b'],
        terminalErrors: const {'wss://c': 'pow: too low'},
      );
      expect(r.remainingRelays, ['wss://a']);
    });

    test('status reflects terminal timestamps', () {
      final base = _record(
        relays: const ['wss://a'],
        ackedRelays: const ['wss://a'],
        attempts: 1,
      );
      expect(base.status, QueuedPublishStatus.pending);
      expect(base.copyWith(failedAt: 1).status, QueuedPublishStatus.failed);
      expect(
        base.copyWith(deliveredAt: 1).status,
        QueuedPublishStatus.delivered,
      );
      expect(
        base.copyWith(deliveredAt: 1, supersededBy: 'newer').status,
        QueuedPublishStatus.superseded,
      );
      final restored = queuedPublishFromMap(
        base.copyWith(supersededBy: 'newer').toMap(),
      );
      expect(restored.supersededBy, 'newer');
      expect(
        base.copyWith(deliveredAt: 1, cancelledAt: 1).status,
        QueuedPublishStatus.cancelled,
      );
      expect(
        queuedPublishFromMap(base.copyWith(cancelledAt: 1).toMap()).cancelledAt,
        1,
      );
    });

    test('its lists and maps cannot be changed', () {
      final r = _record(lastErrors: const {'wss://relay.example': 'refused'});
      expect(() => r.relays.add(_relay('wss://b')), throwsUnsupportedError);
      expect(() => r.lastErrors.clear(), throwsUnsupportedError);
      final acked = r.copyWith(ackedRelays: [_relay('wss://relay.example')]);
      expect(() => acked.ackedRelays.clear(), throwsUnsupportedError);
    });

    test('keyFor composes account and event id, bare when unattributed', () {
      expect(QueuedPublish.keyFor(eventId: 'evt'), 'evt');
      expect(QueuedPublish.keyFor(eventId: 'evt', account: null), 'evt');
      expect(QueuedPublish.keyFor(eventId: 'evt', account: 'npub'), 'npub|evt');
    });

    test('toMap → fromMap roundtrip preserves the account', () {
      final original = _record(account: 'account-pubkey');
      final restored = queuedPublishFromMap(original.toMap());
      expect(restored.account, 'account-pubkey');
      expect(restored.key, 'account-pubkey|${original.id}');
    });

    test('toMap → fromMap roundtrip preserves the delivery state', () {
      final original =
          _record(
            relays: const ['wss://relay.example'],
            lastErrors: const {'wss://relay.example': 'timed out'},
            terminalErrors: const {'wss://other.example': 'blocked: banned'},
            unreachableRounds: const {'wss://relay.example': 2},
            attempts: 2,
            onlineFailures: 1,
            failedAt: 400,
          ).copyWith(
            identityRefusals: {_relay('wss://relay.example'): 1},
            supersededAt: 500,
            cancelledAt: 600,
            deletedBy: 'deletion',
            heldBackRelays: [_relay('wss://relay.example')],
          );
      final restored = queuedPublishFromMap(original.toMap());
      expect(restored.id, original.id);
      expect(restored.event.id, original.event.id);
      expect(restored.event.sig, original.event.sig);
      expect(restored.relays, original.relays);
      expect(restored.lastErrors, original.lastErrors);
      expect(restored.terminalErrors, original.terminalErrors);
      expect(restored.unreachableRounds, original.unreachableRounds);
      expect(restored.attempts, original.attempts);
      expect(restored.onlineFailures, original.onlineFailures);
      expect(restored.failedAt, original.failedAt);
      expect(restored.identityRefusals, original.identityRefusals);
      expect(restored.supersededAt, 500);
      expect(restored.cancelledAt, 600);
      expect(restored.deletedBy, 'deletion');
      expect(restored.heldBackRelays, original.heldBackRelays);
    });

    test('fromMap holds back the relays that failed of a record stored '
        'without', () {
      final map = _record(
        relays: const ['wss://a', 'wss://b'],
        lastErrors: const {'wss://a': 'timed out'},
      ).toMap();
      expect(queuedPublishFromMap(map).readyRelays, ['wss://a', 'wss://b']);
      map.remove('heldBackRelays');
      expect(queuedPublishFromMap(map).readyRelays, ['wss://b']);
    });

    test('fromMap dates the resolution of a record stored without', () {
      final event = makeEvent();
      final unresolved = newQueuedPublish(
        event,
        relays: const [],
        pendingRelaySet: const UrlSet.outbox('p'),
        now: 1,
      ).copyWith(nextResolutionAt: 2, nextAttemptAt: 3);
      final map = unresolved.toMap();
      expect(queuedPublishFromMap(map).nextResolutionAt, 2);
      map.remove('nextResolutionAt');
      expect(queuedPublishFromMap(map).nextResolutionAt, 3);

      final resolved = unresolved.copyWith(clearPendingRelaySet: true);
      expect(resolved.nextResolutionAt, isNull);
      expect(queuedPublishFromMap(resolved.toMap()).nextResolutionAt, isNull);
    });

    test('settledAt is when the record took its status', () {
      final base = _record(relays: const ['wss://a']);
      expect(base.settledAt, isNull);
      expect(base.copyWith(failedAt: 1).settledAt, 1);
      expect(base.copyWith(deliveredAt: 2).settledAt, 2);
      expect(
        base.copyWith(supersededBy: 'newer', supersededAt: 3).settledAt,
        3,
      );
      expect(base.copyWith(cancelledAt: 4).settledAt, 4);
    });

    test('fromMap reads a record of broadcast_queue_shim_for_ndk', () {
      final event = makeEvent();
      final restored = queuedPublishFromMap({
        'id': event.id,
        'event': event.toJson(),
        'relays': const ['wss://relay.example', 'not a relay'],
        'ackedRelays': const [],
        'lastErrors': const {'not a relay': 'no response'},
        'attempts': 0,
        'firstAttemptAt': null,
        'lastAttemptAt': null,
        'nextAttemptAt': 0,
        'deliveredAt': null,
        'createdAt': 0,
        'forcedRelays': null,
      });
      expect(restored.account, isNull);
      expect(restored.key, event.id);
      expect(restored.relays, ['wss://relay.example']);
      expect(restored.lastErrors, isEmpty);
      expect(restored.terminalErrors, isEmpty);
      expect(restored.unreachableRounds, isEmpty);
      expect(restored.identityRefusals, isEmpty);
      expect(restored.onlineFailures, 0);
      expect(restored.failedAt, isNull);
    });
  });
}
