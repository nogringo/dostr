import 'dart:async';
import 'dart:convert';

import 'package:dostr_cashu_protocol/dostr_cashu_protocol.dart';
import 'package:fake_async/fake_async.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

const mintUrl = 'https://mint.example';
const signature = {'id': '00ab', 'amount': 1, 'C_': '02aa'};
const output = {'id': '00ab', 'amount': 1, 'B_': '02bb'};

HttpCashuRepository answering(Object body, {int status = 200}) =>
    HttpCashuRepository(
      client: MockClient(
        (_) async =>
            http.Response(body is String ? body : jsonEncode(body), status),
      ),
    );

void main() {
  final outputs = [CashuBlindedMessage.fromServerMap(output)];
  final quoteKey = CashuKeypair.generateCashuKeyPair();

  group('mint quotes', () {
    Future<CashuQuote> quote(Map<String, Object?> fields) =>
        answering({
          'quote': 'q',
          'request': 'lnbc1',
          'amount': 8,
          'unit': 'sat',
          'expiry': 1701704757,
          ...fields,
        }).getMintQuote(
          mintUrl: mintUrl,
          amount: 8,
          unit: 'sat',
          method: 'bolt11',
          quoteKey: quoteKey,
          quoteKeyCounter: 0,
        );

    test('read their state from the amounts, which win over it', () async {
      Future<CashuQuoteState> state(int paid, int issued) async => (await quote(
        {'state': 'UNPAID', 'amount_paid': paid, 'amount_issued': issued},
      )).state;
      expect(await state(0, 0), CashuQuoteState.unpaid);
      expect(await state(8, 0), CashuQuoteState.paid);
      expect(await state(8, 3), CashuQuoteState.paid);
      expect(await state(8, 8), CashuQuoteState.issued);
    });

    test('read the deprecated state without the amounts', () async {
      expect((await quote({'state': 'ISSUED'})).state, CashuQuoteState.issued);
      expect(quote({'state': 'OTHER'}), throwsFormatException);
      expect(quote({}), throwsFormatException);
    });

    test('can have no expiry, and survive storage', () async {
      final parsed = await quote({
        'expiry': null,
        'amount_paid': 8,
        'amount_issued': 3,
      });
      final stored = CashuQuote.fromJson(
        jsonDecode(jsonEncode(parsed.toJson())) as Map<String, dynamic>,
      );
      expect(stored.expiry, isNull);
      expect(stored.updatedAt, isNull);
      expect(stored.amountPaid, 8);
      expect(stored.amountIssued, 3);
    });

    test('have no amount onchain, and survive storage', () async {
      late Map<String, dynamic> sent;
      final mint = HttpCashuRepository(
        client: MockClient((request) async {
          if (request.method == 'POST') {
            sent = jsonDecode(request.body) as Map<String, dynamic>;
          }
          return http.Response(
            jsonEncode({
              'quote': 'quote-mint-0004',
              'request': 'bc1q...',
              'unit': 'sat',
              'method': 'onchain',
              'expiry': 1701704757,
              'pubkey': quoteKey.publicKey,
              'amount_paid': 8,
              'amount_issued': 3,
              'updated_at': 1701704657,
            }),
            200,
          );
        }),
      );
      final created = await mint.getMintQuote(
        mintUrl: mintUrl,
        unit: 'sat',
        method: 'onchain',
        quoteKey: quoteKey,
        quoteKeyCounter: 0,
      );
      expect(sent, {'unit': 'sat', 'pubkey': quoteKey.publicKey});

      final fetched = await mint.getMintQuoteByQuoteId(
        mintUrl: mintUrl,
        quoteId: 'quote-mint-0004',
        method: 'onchain',
      );
      final stored = CashuQuote.fromJson(
        jsonDecode(jsonEncode(created.toJson())) as Map<String, dynamic>,
      );
      for (final quote in [created, fetched, stored, stored.copyWith()]) {
        expect(quote.updatedAt, 1701704657);
        expect(quote.amount, isNull);
        expect(quote.request, 'bc1q...');
        expect(quote.state, CashuQuoteState.paid);
        expect(quote.amountPaid, 8);
        expect(quote.amountIssued, 3);
        expect(quote.pubkey, quoteKey.publicKey);
      }
      expect(stored.quoteKey?.privateKey, quoteKey.privateKey);
      expect(stored.quoteKeyCounter, 0);

      final withoutCounter = await mint.getMintQuote(
        mintUrl: mintUrl,
        unit: 'sat',
        method: 'onchain',
        quoteKey: quoteKey,
      );
      expect(withoutCounter.quoteKey, quoteKey);
      expect(withoutCounter.quoteKeyCounter, isNull);

      expect(fetched.quoteKey, isNull);
      expect(fetched.quoteKeyCounter, isNull);

      final refetched = CashuQuote.fromJson(
        jsonDecode(jsonEncode(fetched.toJson())) as Map<String, dynamic>,
      );
      expect(refetched.quoteKey, isNull);
      expect(refetched.pubkey, quoteKey.publicKey);
    });

    test('read the counter -1 that ndk_cashu stored as none', () async {
      final json = (await quote({'state': 'PAID'})).toJson();
      expect(
        CashuQuote.fromJson({...json, 'quoteKeyCounter': -1}).quoteKeyCounter,
        isNull,
      );
    });

    test('are checked the same way', () async {
      expect(
        await answering(
          {'amount_paid': 8, 'amount_issued': 8},
        ).checkMintQuoteState(mintUrl: mintUrl, quoteId: 'q', method: 'bolt11'),
        CashuQuoteState.issued,
      );
    });
  });

  test('mintTokens returns the signatures', () async {
    final signatures =
        await answering({
          'signatures': [signature],
        }).mintTokens(
          mintUrl: mintUrl,
          quote: 'q',
          blindedMessagesOutputs: outputs,
          method: 'bolt11',
          quoteKey: quoteKey,
        );
    expect(signatures.single.blindedSignature, '02aa');
  });

  test('restore returns the outputs and their signatures', () async {
    final (restored, signatures) = await answering({
      'outputs': [output],
      'signatures': [signature],
    }).restore(mintUrl: mintUrl, outputs: outputs);
    expect(restored.single.blindedMessage, '02bb');
    expect(signatures.single.blindedSignature, '02aa');
  });

  test('restore of outputs the mint never signed is empty', () async {
    final (restored, signatures) = await answering({
      'outputs': <Object>[],
      'signatures': <Object>[],
    }).restore(mintUrl: mintUrl, outputs: outputs);
    expect(restored, isEmpty);
    expect(signatures, isEmpty);
  });

  test('a keyset without a fee has none', () async {
    final keysets = await answering({
      'keysets': [
        {'id': '00ab', 'unit': 'sat', 'active': true},
      ],
    }).getKeysets(mintUrl: mintUrl);
    expect(keysets.single.inputFeePPK, 0);
  });

  group('the id of a keyset older than v3', () {
    const keys = {
      '1': '03a40f20667ed53513075dc51e715ff2046cad64eb68960632269ba7f0210e38bc',
      '2': '03fd4ce5a16b65576145949e6f99f445f8249fee17c606b688b504a849cdc452de',
      '4': '02648eccfa4c026960966276fa5a4cae46ce0fd432211a4f449bf84f13aa5f8303',
      '8': '02fdfd6796bfeac490cbee12f778f867f0a2c68f6508d17c649759ea0dc3547528',
    };
    CashuKeyset build(String id, {Map<String, String> keys = keys}) =>
        CashuKeyset.fromResponses(
          keysetResponse: CashuKeysetResponse.fromServerMap(
            map: {
              'id': id,
              'unit': 'sat',
              'active': true,
              'input_fee_ppk': 100,
              'final_expiry': 2059210353,
            },
            mintUrl: mintUrl,
          ),
          keysResponse: CashuKeysResponse.fromServerMap(
            map: {'id': id, 'unit': 'sat', 'keys': keys},
            mintUrl: mintUrl,
          ),
        );

    test('is checked against its keys', () {
      for (final id in [
        '00456a94ab4e1c46',
        '015ba18a8adcd02e715a58358eb618da4a4b3791151a4bee5e968bb88406ccf76a',
      ]) {
        expect(build(id).finalExpiry, 2059210353);
        expect(
          () => build(id, keys: {...keys, '8': keys['4']!}),
          throwsFormatException,
        );
      }
    });

    test('commits to the amounts too large for an int', () {
      const large = '9223372036854775808';
      final withLarge = {...keys, large: keys['1']!};
      expect(
        () => build('00456a94ab4e1c46', keys: withLarge),
        throwsFormatException,
      );
      final id = CashuTools.deriveKeysetId(
        version: '00',
        keys: {
          for (final MapEntry(:key, :value) in withLarge.entries)
            BigInt.parse(key): value,
        },
        unit: 'sat',
      )!;
      expect(build(id, keys: withLarge).id, id);
    });

    test('is not checked in base64', () {
      expect(build('I2yN+iRYfkzT').id, 'I2yN+iRYfkzT');
    });
  });

  test('an unknown proof state is not taken for unspent', () {
    expect(
      answering({
        'states': [
          {'Y': '02aa', 'state': 'OTHER'},
        ],
      }).checkTokenState(mintUrl: mintUrl, proofPubkeys: ['02aa']),
      throwsFormatException,
    );
  });

  test('proof states are those of the proofs asked, in order', () async {
    Future<List<CashuTokenStateResponse>> check(List<String> answered) =>
        answering({
          'states': [
            for (final y in answered) {'Y': y, 'state': 'UNSPENT'},
          ],
        }).checkTokenState(mintUrl: mintUrl, proofPubkeys: ['02aa', '02bb']);

    expect((await check(['02AA', '02bb'])).length, 2);
    await expectLater(check([]), throwsFormatException);
    await expectLater(check(['02aa']), throwsFormatException);
    await expectLater(check(['02aa', '02cc']), throwsFormatException);
    await expectLater(check(['02bb', '02aa']), throwsFormatException);
  });

  group('the same call sends the same request (NUT-19)', () {
    final bodies = <String>[];
    final mint = HttpCashuRepository(
      client: MockClient((request) async {
        bodies.add(request.body);
        return http.Response(
          jsonEncode({
            'state': 'PAID',
            'signatures': [signature],
          }),
          200,
        );
      }),
    );
    setUp(bodies.clear);

    Future<void> expectSameTwice(Future<Object> Function() call) async {
      await call();
      await call();
      expect(bodies, hasLength(2));
      expect(bodies.first, bodies.last);
    }

    final v3Id = '02${'ab' * 32}';
    final v3Outputs = [
      CashuBlindedMessage(id: v3Id, amount: 1, blindedMessage: 'aa' * 48),
    ];
    final bearer = CashuProof(
      keysetId: v3Id,
      amount: 1,
      secret: quoteKey.publicKey,
      unblindedSig: 'aa' * 48,
      spendInfo: CashuSpendInfo(privateKey: quoteKey.privateKey),
    );
    final lock = CashuLock.toConditions([
      CashuConditionLeaf.threshold(keys: [quoteKey.publicKey]),
    ]);
    final locked = CashuProof(
      keysetId: v3Id,
      amount: 1,
      secret: lock.secret,
      unblindedSig: 'aa' * 48,
      spendInfo: lock.spendInfo,
    );

    for (final (name, mintOutputs) in [
      ('an older', outputs),
      ('a v3', v3Outputs),
    ]) {
      test('to mint on $name keyset', () async {
        await expectSameTwice(
          () => mint.mintTokens(
            mintUrl: mintUrl,
            quote: 'q',
            blindedMessagesOutputs: mintOutputs,
            method: 'bolt11',
            quoteKey: quoteKey,
          ),
        );
      });
    }

    test('to swap v3 proofs, locked ones included', () async {
      await expectSameTwice(
        () => mint.swap(
          mintUrl: mintUrl,
          proofs: [bearer, locked],
          outputs: v3Outputs,
          privateKeys: [quoteKey.privateKey],
        ),
      );
    });

    test('to melt v3 proofs', () async {
      await expectSameTwice(
        () => mint.meltTokens(
          mintUrl: mintUrl,
          quoteId: 'q',
          proofs: [bearer],
          outputs: v3Outputs,
          quoteTotal: 1,
        ),
      );
    });
  });

  group('melt', () {
    const answer = {
      'quote': 'q',
      'request': 'lnbc1',
      'amount': 8,
      'unit': 'sat',
      'fee_reserve': 1,
      'state': 'PAID',
      'expiry': 1701704757,
      'payment_preimage': 'c5a1',
      'change': [signature],
    };
    Future<CashuMeltResponse> melt(HttpCashuRepository mint) => mint.meltTokens(
      mintUrl: mintUrl,
      quoteId: 'q',
      proofs: [],
      outputs: outputs,
    );

    test('returns the preimage and the change', () async {
      final response = await melt(answering(answer));
      expect(response.quoteId, 'q');
      expect(response.paymentPreimage, 'c5a1');
      expect(response.change.single.amount, 1);
    });

    test(
      'checking the quote gives them too, and they survive storage',
      () async {
        final quote = await answering(
          answer,
        ).checkMeltQuoteState(mintUrl: mintUrl, quoteId: 'q', method: 'bolt11');
        final stored = CashuQuoteMelt.fromJson(
          jsonDecode(jsonEncode(quote.toJson())) as Map<String, dynamic>,
        );
        for (final quote in [quote, stored]) {
          expect(quote.paid, isTrue);
          expect(quote.paymentPreimage, 'c5a1');
          expect(quote.change.single.blindedSignature, '02aa');
        }
      },
    );

    test('an onchain quote has fee options, which survive storage', () async {
      final quote =
          await answering({
            'quote': 'q',
            'amount': 100000,
            'unit': 'sat',
            'state': 'PENDING',
            'expiry': 1701704757,
            'request': 'bc1q',
            'fee_options': [
              {'fee_index': 0, 'fee_reserve': 5000, 'estimated_blocks': 1},
              {'fee_index': 1, 'fee_reserve': 2000, 'estimated_blocks': 6},
            ],
            'selected_fee_index': 1,
            'outpoint': '4d5e6f:0',
          }).getMeltQuote(
            mintUrl: mintUrl,
            request: 'bc1q',
            unit: 'sat',
            method: 'onchain',
            amount: 100000,
          );
      final stored = CashuQuoteMelt.fromJson(
        jsonDecode(jsonEncode(quote.toJson())) as Map<String, dynamic>,
      );
      for (final quote in [quote, stored]) {
        expect(quote.feeOptions.map((option) => option.estimatedBlocks), [
          1,
          6,
        ]);
        expect(quote.total(feeIndex: 1), 102000);
        expect(quote.total, throwsArgumentError);
        expect(() => quote.total(feeIndex: 2), throwsArgumentError);
        expect(quote.selectedFeeIndex, 1);
        expect(quote.outpoint, '4d5e6f:0');
      }
    });

    test('the total of another quote has its fee reserve', () async {
      final quote = await answering(
        answer,
      ).checkMeltQuoteState(mintUrl: mintUrl, quoteId: 'q', method: 'bolt11');
      expect(quote.total(), 9);
      expect(() => quote.total(feeIndex: 0), throwsArgumentError);
    });

    HttpCashuRepository slow({
      Duration networkTimeout = defaultCashuNetworkTimeout,
      Duration? meltTimeout,
    }) => HttpCashuRepository(
      networkTimeout: networkTimeout,
      client: MockClient(
        (_) => Future.delayed(
          const Duration(minutes: 5),
          () => http.Response(jsonEncode(answer), 200),
        ),
      ),
      meltTimeout: meltTimeout,
    );

    test('waits for a slow payment', () {
      fakeAsync((async) {
        CashuMeltResponse? response;
        melt(slow()).then((value) => response = value);
        async.elapse(const Duration(minutes: 6));
        expect(response?.state, CashuQuoteState.paid);
      });
    });

    test('gives up after meltTimeout, and the rest after networkTimeout', () {
      fakeAsync((async) {
        final mint = slow(
          networkTimeout: const Duration(seconds: 30),
          meltTimeout: const Duration(minutes: 1),
        );
        final errors = <String, Object>{};
        melt(mint).then(
          (_) {},
          onError: (Object e) {
            errors['melt'] = e;
          },
        );
        mint
            .getMintInfo(mintUrl: mintUrl)
            .then(
              (_) {},
              onError: (Object e) {
                errors['info'] = e;
              },
            );

        async.elapse(const Duration(seconds: 29));
        expect(errors, isEmpty);
        async.elapse(const Duration(seconds: 1));
        expect(errors.keys, ['info']);
        async.elapse(const Duration(minutes: 1));
        expect(errors.values, everyElement(isA<TimeoutException>()));
        expect(errors, hasLength(2));
      });
    });
  });

  group('a refusal', () {
    Future<CashuMintException> refusal(Object body) async {
      try {
        await answering(
          body,
          status: 400,
        ).swap(mintUrl: mintUrl, proofs: [], outputs: outputs);
      } on CashuMintException catch (error) {
        return error;
      }
      fail('nothing was thrown');
    }

    test('has the error of the mint', () async {
      final error = await refusal({'detail': 'spent', 'code': 11001});
      expect(error.error, CashuErrorCode.proofsAlreadySpent);
      expect(error.detail, 'spent');
      expect(error.statusCode, 400);
      expect(error.operation, 'swap');
    });

    test('keeps a code that is not in the NUTs', () async {
      final error = await refusal({'detail': 'oops', 'code': 1337});
      expect(error.code, 1337);
      expect(error.error, isNull);
    });

    test('can be a page that is not JSON', () async {
      final error = await refusal('<html>');
      expect(error.code, isNull);
      expect(error.detail, '<html>');
    });
  });

  test('a connection that fails is a ClientException', () {
    final mint = HttpCashuRepository(
      client: MockClient(
        (request) async =>
            throw http.ClientException('Connection closed', request.url),
      ),
    );
    expect(
      mint.swap(mintUrl: mintUrl, proofs: [], outputs: outputs),
      throwsA(isA<http.ClientException>()),
    );
  });

  test('an answer that is not the expected one is a FormatException', () {
    for (final body in ['<html>', '[]', '{}']) {
      expect(
        answering(body).getKeysets(mintUrl: mintUrl),
        throwsFormatException,
      );
    }
  });
}
