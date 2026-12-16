import 'dart:async';

import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:dostr_nip13/dostr_nip13.dart';
import 'package:dostr_nip13/src/miner.dart';
import 'package:test/test.dart';

const _pubkey =
    '6d46059232af4d121456d1fff7fa8dadc32b02510e46e85b912b0585cf038574';

/// An id of difficulty 10.
const _id10 =
    '00302f635d4e2059c5cdddca2c00b5f455ec6706cfd960a410acc3e9abe36100';

Nip01Event _event({
  String? id,
  List<List<String>> tags = const [],
  String content = 'Hello, Nostr!',
}) => Nip01Event(
  id: id,
  pubkey: _pubkey,
  kind: 1,
  tags: tags,
  content: content,
  createdAt: 1234567890,
);

int _nonce(Nip01Event event) =>
    int.parse(event.tags.firstWhere((tag) => tag[0] == 'nonce')[1]);

void main() {
  group('getDifficulty', () {
    test('counts single hex digits', () {
      const expected = {
        '0': 4,
        '1': 3,
        '2': 2,
        '3': 2,
        '4': 1,
        '5': 1,
        '6': 1,
        '7': 1,
        '8': 0,
        '9': 0,
        'a': 0,
        'b': 0,
        'c': 0,
        'd': 0,
        'e': 0,
        'f': 0,
      };
      for (final MapEntry(key: hex, value: zeros) in expected.entries) {
        expect(Nip13.getDifficulty(hex), zeros, reason: hex);
      }
    });

    test('counts multi-digit hex strings', () {
      expect(Nip13.getDifficulty('00f'), 8);
      expect(Nip13.getDifficulty('001'), 11);
      expect(Nip13.getDifficulty('007'), 9);
      expect(Nip13.getDifficulty('010'), 7);
      expect(Nip13.getDifficulty('100'), 3);
    });

    test('matches the NIP-13 examples', () {
      expect(Nip13.getDifficulty('002f'), 10);
      expect(
        Nip13.getDifficulty(
          '000006d8c378af1779d2feebc7603a125d99eca0ccf1085959b307f64e5dd358',
        ),
        21,
      );
      expect(
        Nip13.getDifficulty(
          '000000000e9d97a1ab09fc381030b346cdd7a142ad57e6df0b46dc9bef6c7e2d',
        ),
        36,
      );
    });

    test('handles edge cases', () {
      expect(Nip13.getDifficulty(''), 0);
      expect(Nip13.getDifficulty('0000'), 16);
      expect(Nip13.getDifficulty('00000'), 20);
      expect(Nip13.getDifficulty('00F'), 8);
    });

    test('stops at the first character that is not a hex digit', () {
      expect(Nip13.getDifficulty('zz'), 0);
      expect(Nip13.getDifficulty('00zz'), 8);
      expect(Nip13.getDifficulty('00-1'), 8);
    });
  });

  group('mineEvent', () {
    test('meets the target difficulty', () async {
      final mined = await Nip13.mineEvent(_event(), 4);

      expect(Nip13.checkDifficulty(mined.id, 4), isTrue);
      expect(mined.sig, isNull);
    });

    test('replaces an existing nonce tag', () async {
      final mined = await Nip13.mineEvent(
        _event(
          tags: [
            ['nonce', '1', '2'],
            ['t', 'pow'],
          ],
        ),
        4,
      );

      expect(mined.tags.where((tag) => tag[0] == 'nonce'), hasLength(1));
      expect(mined.tags, contains(equals(['t', 'pow'])));
      expect(Nip13.getTargetDifficultyFromEvent(mined), 4);
    });

    test('gives an event with a valid id', () async {
      final mined = await Nip13.mineEvent(_event(), 10);

      expect(mined.hasValidId, isTrue);
    });

    test('hashes the event as Nip01Event computes its id', () async {
      final mined = await Nip13.mineEvent(
        _event(
          tags: [
            ['t', 'pow'],
            ['e', 'quote " and \\ backslash'],
          ],
          content: 'h\u00e9llo "nostr"\n\u{1F389} </script>',
        ),
        12,
      );

      expect(_nonce(mined), greaterThanOrEqualTo(10));
      expect(Nip13.getDifficulty(mined.id), greaterThanOrEqualTo(12));
    });

    test('shares the nonces out across isolates', () async {
      final mined = await Nip13.mineEvent(_event(), 12, isolates: 4);

      expect(Nip13.meetsMinimum(mined, 12, requireCommitment: true), isTrue);
    });

    test('throws once maxIterations nonces failed', () {
      expect(
        Nip13.mineEvent(_event(), 200, maxIterations: 10),
        throwsA(
          isA<MiningLimitReachedException>()
              .having((e) => e.targetDifficulty, 'targetDifficulty', 200)
              .having((e) => e.maxIterations, 'maxIterations', 10),
        ),
      );
    });

    test('throws once maxIterations nonces failed across isolates', () {
      expect(
        Nip13.mineEvent(_event(), 200, maxIterations: 10, isolates: 3),
        throwsA(
          isA<MiningLimitReachedException>()
              .having((e) => e.targetDifficulty, 'targetDifficulty', 200)
              .having((e) => e.maxIterations, 'maxIterations', 10),
        ),
      );
    });

    test('stops every isolate once cancel completes', () {
      expect(
        Nip13.mineEvent(
          _event(),
          256,
          isolates: 4,
          cancel: Future.delayed(const Duration(milliseconds: 100)),
        ),
        throwsA(isA<MiningCancelledException>()),
      );
    });

    test('goes on without maxIterations until cancel completes', () {
      expect(
        Nip13.mineEvent(
          _event(),
          256,
          cancel: Future.delayed(const Duration(milliseconds: 100)),
        ),
        throwsA(isA<MiningCancelledException>()),
      );
    });

    test('stops on a cancel that already completed', () {
      expect(
        Nip13.mineEvent(_event(), 256, cancel: Future.value()),
        throwsA(isA<MiningCancelledException>()),
      );
    });

    test('leaves the event loop free while it mines', () async {
      var ticks = 0;
      final timer = Timer.periodic(
        const Duration(milliseconds: 10),
        (_) => ticks++,
      );
      addTearDown(timer.cancel);

      await expectLater(
        Nip13.mineEvent(
          _event(),
          256,
          cancel: Future.delayed(const Duration(milliseconds: 300)),
        ),
        throwsA(isA<MiningCancelledException>()),
      );
      expect(ticks, greaterThan(3));
    });

    test('throws a RangeError for a target outside 0 to 256', () {
      expect(Nip13.mineEvent(_event(), 257), throwsRangeError);
      expect(Nip13.mineEvent(_event(), -1), throwsRangeError);
    });

    test('throws a RangeError for maxIterations or isolates below 1', () {
      expect(Nip13.mineEvent(_event(), 0, maxIterations: 0), throwsRangeError);
      expect(Nip13.mineEvent(_event(), 0, isolates: 0), throwsRangeError);
    });
  });

  group('Miner.split', () {
    test('gives each nonce to one miner', () {
      final nonces = [
        for (final miner in Miner(_event(), 0, null).split(3))
          for (var i = 0; i < 2; i++) _nonce(miner.tryNext()!),
      ];

      expect(nonces, unorderedEquals([0, 1, 2, 3, 4, 5]));
    });

    test('tries maxIterations nonces in all', () {
      var tries = 0;
      for (final miner in Miner(_event(), 256, 10).split(3)) {
        expect(() {
          while (true) {
            miner.tryNext();
            tries++;
          }
        }, throwsA(isA<MiningLimitReachedException>()));
      }

      expect(tries, 10);
    });
  });

  group('getTargetDifficultyFromEvent', () {
    test('is null without a nonce tag', () {
      expect(Nip13.getTargetDifficultyFromEvent(_event()), isNull);
    });

    test('reads only a decimal target', () {
      int? target(String value) => Nip13.getTargetDifficultyFromEvent(
        _event(
          tags: [
            ['nonce', '1', value],
          ],
        ),
      );

      expect(target('20'), 20);
      expect(target('020'), 20);
      for (final value in ['0x20', ' 20', '20 ', '+20', '-1', 'abc', '']) {
        expect(target(value), isNull, reason: value);
      }
    });

    test('is null for a nonce tag without target', () {
      expect(
        Nip13.getTargetDifficultyFromEvent(
          _event(
            tags: [
              ['nonce', '12345'],
            ],
          ),
        ),
        isNull,
      );
    });

    test('reads only the first nonce tag', () {
      expect(
        Nip13.getTargetDifficultyFromEvent(
          _event(
            tags: [
              ['nonce', '1'],
              ['nonce', '2', '30'],
            ],
          ),
        ),
        isNull,
      );
    });
  });

  group('meetsMinimum', () {
    test('accepts an id with the bits and a target of the minimum', () {
      final event = _event(
        id: _id10,
        tags: [
          ['nonce', '3613431634', '10'],
        ],
      );

      expect(Nip13.meetsMinimum(event, 10), isTrue);
      expect(Nip13.meetsMinimum(event, 8), isTrue);
    });

    test('rejects an id without the bits', () {
      final event = _event(
        id: _id10,
        tags: [
          ['nonce', '3613431634', '20'],
        ],
      );

      expect(Nip13.meetsMinimum(event, 12), isFalse);
    });

    test('rejects a lower committed target, even when the id has the bits', () {
      final event = _event(
        id: _id10,
        tags: [
          ['nonce', '3613431634', '5'],
        ],
      );

      expect(Nip13.meetsMinimum(event, 5), isTrue);
      expect(Nip13.meetsMinimum(event, 8), isFalse);
    });

    test('accepts an id with the bits and no committed target', () {
      expect(Nip13.meetsMinimum(_event(id: _id10), 8), isTrue);
      expect(
        Nip13.meetsMinimum(
          _event(
            id: _id10,
            tags: [
              ['nonce', '3613431634'],
            ],
          ),
          8,
        ),
        isTrue,
      );
    });

    test('rejects an event with no committed target when required', () {
      expect(
        Nip13.meetsMinimum(_event(id: _id10), 8, requireCommitment: true),
        isFalse,
      );
    });

    test('accepts a mined event', () async {
      final mined = await Nip13.mineEvent(_event(), 8);

      expect(Nip13.meetsMinimum(mined, 8, requireCommitment: true), isTrue);
    });
  });
}
