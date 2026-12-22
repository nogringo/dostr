import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:dostr_zaps/dostr_zaps.dart';
import 'package:test/test.dart';

void main() {
  final alice = 'a' * 64;
  final bob = 'b' * 64;
  final carol = 'c' * 64;

  Nip01Event note(List<List<String>> tags) =>
      Nip01Event(pubkey: 'd' * 64, kind: 1, tags: tags, content: '');

  group('ZapSplit.fromEvent', () {
    Map<String, double> weights(List<List<String>> tags) => {
      for (final split in ZapSplit.fromEvent(note(tags)))
        split.pubkey: split.weight,
    };

    test('reads the recipients, their relays and their weights', () {
      final splits = ZapSplit.fromEvent(
        note([
          ['zap', alice, 'wss://relay.example.com/', '1'],
          ['zap', bob, 'not a relay', '2.5'],
        ]),
      );

      expect(splits.map((split) => split.pubkey), [alice, bob]);
      expect(splits.map((split) => split.relay), [
        'wss://relay.example.com',
        null,
      ]);
      expect(splits.map((split) => split.weight), [1, 2.5]);
    });

    test('is empty without zap tags', () {
      expect(
        weights([
          ['p', alice],
        ]),
        isEmpty,
      );
    });

    test('weighs all the same when no tag has a weight', () {
      expect(
        weights([
          ['zap', alice],
          ['zap', bob, 'wss://relay.example.com'],
        ]),
        {alice: 1, bob: 1},
      );
    });

    test('leaves out who has no weight when others have one', () {
      expect(
        weights([
          ['zap', alice, '', '2'],
          ['zap', bob, ''],
          ['zap', carol, '', '0'],
        ]),
        {alice: 2},
      );
    });

    test('counts an invalid weight as none', () {
      for (final weight in ['x', '-1', 'NaN', 'Infinity', '']) {
        expect(
          weights([
            ['zap', alice, '', '1'],
            ['zap', bob, '', weight],
          ]),
          {alice: 1},
          reason: weight,
        );
      }
    });

    test('ignores a tag without a hex pubkey', () {
      expect(
        weights([
          ['zap'],
          ['zap', 'name@domain.com', 'lud16'],
        ]),
        isEmpty,
      );
    });
  });

  group('ZapSplit.share', () {
    List<int> share(int amountSats, List<double> weights) => [
      for (final share in ZapSplit.share(amountSats, [
        for (final weight in weights) ZapSplit(pubkey: alice, weight: weight),
      ]))
        share.amountSats,
    ];

    test('shares by weight', () {
      expect(share(100, [1, 1, 2]), [25, 25, 50]);
    });

    test('always adds up to the amount', () {
      for (final weights in [
        [1.0, 1.0, 1.0],
        [0.1, 0.2, 0.7],
        [1e308, 1e308, 1e308],
        [5e-324, 1.0, 3.0],
      ]) {
        for (final amount in [1, 2, 10, 100, 1001, 2100000000000000]) {
          expect(
            share(amount, weights).reduce((a, b) => a + b),
            amount,
            reason: '$amount by $weights',
          );
        }
      }
    });

    test('leaves out a share of 0', () {
      expect(share(1, [1, 1, 1]), [1]);
      expect(share(0, [1, 1]), isEmpty);
      expect(share(21, []), isEmpty);
    });

    test('refuses a negative amount and weights that are not positive', () {
      expect(() => share(-1, [1]), throwsArgumentError);
      expect(() => share(21, [1, 0]), throwsArgumentError);
      expect(() => share(21, [double.nan]), throwsArgumentError);
    });
  });
}
