import 'package:dostr_event_store/rules.dart';
import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:test/test.dart';

final _alice = 'a' * 64;
final _bob = 'b' * 64;

Nip01Event _event({
  String? id,
  String? pubkey,
  int kind = 1,
  int createdAt = 1000,
  List<List<String>> tags = const [],
}) => Nip01Event(
  id: id,
  pubkey: pubkey ?? _alice,
  kind: kind,
  createdAt: createdAt,
  tags: tags,
  content: '',
);

void main() {
  group('deletedAddresses', () {
    test('gives the addresses of its author as addressOf gives them', () {
      final article = _event(
        kind: 30023,
        tags: [
          ['d', 'part:one'],
        ],
      );
      final relays = _event(
        kind: 10002,
        tags: [
          ['d', 'ignored'],
        ],
      );
      final request = _event(
        kind: 5,
        tags: [
          ['a', '30023:$_alice:part:one'],
          ['a', '10002:$_alice:'],
        ],
      );

      expect(deletedAddresses(request), [
        addressOf(article),
        addressOf(relays),
      ]);
    });

    test('skips another author, a regular kind and a malformed kind', () {
      final request = _event(
        kind: 5,
        tags: [
          ['a', '30023:$_bob:post'],
          ['a', '1:$_alice:'],
          ['a', '030023:$_alice:post'],
          ['a', 'x:$_alice:post'],
          ['a', '30023'],
        ],
      );

      expect(deletedAddresses(request), isEmpty);
    });
  });

  test('addressOf is null for a regular or ephemeral kind', () {
    expect(addressOf(_event()), isNull);
    expect(addressOf(_event(kind: 20001)), isNull);
  });

  group('newestFirst and replaces', () {
    test('the later created_at comes first, whatever the ids', () {
      final older = _event(id: '0' * 64, createdAt: 1000);
      final newer = _event(id: 'f' * 64, createdAt: 2000);

      expect([older, newer]..sort(newestFirst), [newer, older]);
      expect(replaces(newer, older), isTrue);
      expect(replaces(older, newer), isFalse);
    });

    test('the lower id comes first at one created_at', () {
      final lower = _event(id: '0' * 64);
      final higher = _event(id: 'f' * 64);

      expect([higher, lower]..sort(newestFirst), [lower, higher]);
      expect(replaces(lower, higher), isTrue);
      expect(replaces(higher, lower), isFalse);
    });

    test('an event does not replace itself', () {
      final event = _event();

      expect(replaces(event, event), isFalse);
    });
  });

  group('isExpired', () {
    test('from the second of its expiration on', () {
      final event = _event(
        tags: [
          ['expiration', '1000'],
        ],
      );

      expect(isExpired(event, 999), isFalse);
      expect(isExpired(event, 1000), isTrue);
      expect(isExpired(event, 1001), isTrue);
    });

    test('never without an expiration it can read', () {
      final unreadable = _event(
        tags: [
          ['expiration', 'soon'],
        ],
      );

      expect(isExpired(_event(), 1 << 40), isFalse);
      expect(isExpired(unreadable, 1 << 40), isFalse);
    });
  });

  group('canDelete', () {
    final request = _event(kind: 5);

    test('lets an author delete their event, not another one', () {
      expect(canDelete(request, _event()), isTrue);
      expect(canDelete(request, _event(pubkey: _bob)), isFalse);
    });

    test('lets the recipient of a gift wrap delete it', () {
      final toAlice = [
        ['p', _alice],
      ];
      final wrap = _event(pubkey: _bob, kind: 1059, tags: toAlice);
      final mention = _event(pubkey: _bob, kind: 1, tags: toAlice);
      final toSomeoneElse = _event(
        pubkey: _bob,
        kind: 1059,
        tags: [
          ['p', 'c' * 64],
        ],
      );

      expect(canDelete(request, wrap), isTrue);
      expect(canDelete(request, mention), isFalse);
      expect(canDelete(request, toSomeoneElse), isFalse);
    });

    test('never deletes a deletion request', () {
      expect(canDelete(request, _event(kind: 5)), isFalse);
    });
  });
}
