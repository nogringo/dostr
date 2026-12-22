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

  test('CashuQuoteMelt keeps a null expiry and fee reserve in storage', () {
    CashuQuoteMelt read(int? expiry, int? feeReserve) =>
        CashuQuoteMelt.fromJson(
          CashuQuoteMelt(
            quoteId: 'q',
            amount: 1,
            feeReserve: feeReserve,
            paid: false,
            expiry: expiry,
            mintUrl: 'https://mint.test',
            state: CashuQuoteState.unpaid,
            unit: 'sat',
            request: 'lnbc1',
          ).toJson(),
        );

    expect(read(null, null).expiry, isNull);
    expect(read(null, null).feeReserve, isNull);
    expect(read(5, 2).expiry, 5);
    expect(read(5, 2).feeReserve, 2);
    expect(read(0, 2).expiry, isNull);
  });

  test('CashuMintInfo has no URL when nothing gives one', () {
    expect(CashuMintInfo.fromJson({}).urls, isEmpty);
    expect(CashuMintInfo.fromJson({}, mintUrl: 'https://mint.test').urls, [
      'https://mint.test',
    ]);
  });

  test('CashuTools.splitAmount splits amounts past 32 bits', () {
    const amount = 5 * 4294967296 + 3;
    expect(CashuTools.splitAmount(amount), [1, 2, 4294967296, 4 * 4294967296]);
  });

  test('CashuTools.calculateNumberOfBlankOutputs follows NUT-08', () {
    int count(int reserve) => CashuTools.calculateNumberOfBlankOutputs(reserve);
    expect([0, 1, 2, 3, 4, 5, 1000].map(count), [0, 1, 1, 2, 2, 3, 10]);
    expect(count(1 << 29), 29);
    expect(() => count(-1), throwsArgumentError);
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
