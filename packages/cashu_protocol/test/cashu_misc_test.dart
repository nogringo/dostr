import 'package:dostr_cashu_protocol/dostr_cashu_protocol.dart';
import 'package:test/test.dart';

void main() {
  test('CashuSeed throws on an invalid seed phrase', () {
    expect(
      () => CashuSeed(userSeedPhrase: CashuUserSeedphrase(seedPhrase: 'foo')),
      throwsException,
    );
  });

  test('CashuKeyset keeps fetchedAt in storage', () {
    final keyset = CashuKeyset(
      id: '00ab',
      mintUrl: 'https://mint.example',
      unit: 'sat',
      active: true,
      inputFeePPK: 0,
      mintKeyPairs: {},
      fetchedAt: 5,
    );
    expect(CashuKeyset.fromJson(keyset.toJson()).fetchedAt, 5);
  });

  test('CashuTools.splitAmount splits amounts past 32 bits', () {
    const amount = 5 * 4294967296 + 3;
    expect(CashuTools.splitAmount(amount), [1, 2, 4294967296, 4 * 4294967296]);
  });

  group('CashuTools.calculateInputFees', () {
    int fees(Map<String, int> counts) => CashuTools.calculateInputFees(
      proofs: [
        for (final MapEntry(key: id, value: count) in counts.entries)
          for (var i = 0; i < count; i++)
            CashuProof(keysetId: id, amount: 1, secret: '', unblindedSig: ''),
      ],
      inputFeePPKs: {'free': 0, 'cheap': 100, 'dear': 1000},
    );

    test('rounds the sum up, not each fee', () {
      expect(fees({}), 0);
      expect(fees({'free': 5}), 0);
      expect(fees({'cheap': 3}), 1);
      expect(fees({'cheap': 10}), 1);
      expect(fees({'cheap': 11}), 2);
      expect(fees({'cheap': 1, 'dear': 2, 'free': 1}), 3);
    });

    test('throws on a keyset it has no fee for', () {
      expect(() => fees({'other': 1}), throwsArgumentError);
    });
  });
}
