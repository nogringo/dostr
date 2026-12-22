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
      expect(stored.amountPaid, 8);
      expect(stored.amountIssued, 3);
    });

    test('are checked the same way', () async {
      expect(
        await answering(
          {'amount_paid': 8, 'amount_issued': 8},
        ).checkMintQuoteState(mintUrl: mintUrl, quoteID: 'q', method: 'bolt11'),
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
        ).checkMeltQuoteState(mintUrl: mintUrl, quoteID: 'q', method: 'bolt11');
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

    HttpCashuRepository slow({Duration? meltTimeout}) => HttpCashuRepository(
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
        final mint = slow(meltTimeout: const Duration(minutes: 1));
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

        async.elapse(HttpCashuRepository.networkTimeout);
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

  test('an answer that is not the expected one is a FormatException', () {
    for (final body in ['<html>', '[]', '{}']) {
      expect(
        answering(body).getKeysets(mintUrl: mintUrl),
        throwsFormatException,
      );
    }
  });
}
