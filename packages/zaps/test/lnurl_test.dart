import 'dart:convert';

import 'package:dostr_zaps/dostr_zaps.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  group('Lnurl', () {
    test('getLud16LinkFromLud16 returns correct URL', () {
      expect(
        Lnurl.getLud16LinkFromLud16('name@domain.com'),
        'https://domain.com/.well-known/lnurlp/name',
      );
    });

    test('getLud16LinkFromLud16 returns null for invalid input', () {
      expect(Lnurl.getLud16LinkFromLud16('invalid'), isNull);
    });

    test('getLnurlResponse returns LnurlResponse for valid link', () async {
      final link = 'https://domain.com/.well-known/lnurlp/name';
      final response = {
        'callback': 'https://domain.com/callback',
        'commentAllowed': 100,
      };
      final client = MockClient((request) async {
        if (request.url == Uri.parse(link) &&
            request.headers['Accept'] == 'application/json') {
          return http.Response(jsonEncode(response), 200);
        }
        return http.Response('unexpected request', 500);
      });
      final transport = HttpLnurlTransport(client);
      final Lnurl lnurl = Lnurl(transport: transport);

      var lnurlResponse = await lnurl.getLnurlResponse(link);
      expect(lnurlResponse.callback, response['callback']);
    });

    test('encodeLink gives the bech32 form of LUD-01', () {
      expect(
        Lnurl.encodeLink(
          'https://service.com/api?q=3fc3645b439ce8e7f2553a69e5267081d96dcd340693afabe04be7b0ccd178df',
        ),
        'LNURL1DP68GURN8GHJ7UM9WFMXJCM99E3K7MF0V9CXJ0M385EKVCENXC6R2C35XVUKXEFCV5MKVV34X5EKZD3EV56NYD3HXQURZEPEXEJXXEPNXSCRVWFNV9NXZCN9XQ6XYEFHVGCXXCMYXYMNSERXFQ5FNS'
            .toLowerCase(),
      );
    });

    group('getLnurlResponse throws', () {
      Future<LnurlResponse> answer(http.Response response) => Lnurl(
        transport: HttpLnurlTransport(MockClient((_) async => response)),
      ).getLnurlResponse('https://domain.com/link');

      final unreadable = throwsA(
        isA<LnurlRequestException>().having(
          (e) => e.host,
          'host',
          'domain.com',
        ),
      );

      test('a LnurlRequestException when there is no answer', () {
        final client = MockClient((_) => throw http.ClientException('offline'));
        expect(
          Lnurl(
            transport: HttpLnurlTransport(client),
          ).getLnurlResponse('https://domain.com/link'),
          unreadable,
        );
      });

      test('a LnurlRequestException for what is not LNURL-pay', () {
        expect(answer(http.Response('not found', 404)), unreadable);
        expect(answer(http.Response('<html>', 200)), unreadable);
        expect(answer(http.Response('[]', 200)), unreadable);
        expect(answer(http.Response('{}', 200)), unreadable);
      });

      test('a LnurlRefusedException with the reason of the server', () {
        final body = jsonEncode({'status': 'ERROR', 'reason': 'unknown user'});
        final refused = throwsA(
          isA<LnurlRefusedException>().having(
            (e) => e.reason,
            'reason',
            'unknown user',
          ),
        );
        expect(answer(http.Response(body, 200)), refused);
        expect(answer(http.Response(body, 404)), refused);
      });
    });
  });

  group('Lnurl.fetchInvoice', () {
    late List<Uri> callbacks;
    setUp(() => callbacks = []);

    final signed = ZapRequest(
      pubkey: 'a' * 64,
      tags: [
        ['lnurl', 'lnurl1abc'],
      ],
      content: '',
      sig: 'f' * 128,
    );

    /// Asks for 21 sats, whose invoice starts with `lnbc210n1`.
    Future<InvoiceResponse> fetch({
      Map<String, dynamic> answer = const {'pr': 'lnbc210n1p'},
      bool allowsNostr = true,
      String? nostrPubkey = 'serverPubkey',
      int? minSendable,
      int? maxSendable,
      int? commentAllowed,
      ZapRequest? zapRequest,
      String? comment,
    }) =>
        Lnurl(
          transport: HttpLnurlTransport(
            MockClient((request) async {
              callbacks.add(request.url);
              return http.Response(jsonEncode(answer), 200);
            }),
          ),
        ).fetchInvoice(
          lnurlResponse: LnurlResponse(
            callback: 'https://domain.com/callback',
            allowsNostr: allowsNostr,
            nostrPubkey: nostrPubkey,
            minSendable: minSendable,
            maxSendable: maxSendable,
            commentAllowed: commentAllowed,
          ),
          amountSats: 21,
          zapRequest: zapRequest,
          comment: comment,
        );

    test('sends the zap request and its lnurl', () async {
      final invoice = await fetch(zapRequest: signed);

      expect(invoice.isZap, isTrue);
      expect(invoice.nostrPubkey, 'serverPubkey');
      final query = callbacks.single.queryParameters;
      expect(query['nostr'], signed.toJsonString());
      expect(query['lnurl'], 'lnurl1abc');
    });

    test('says when the invoice is a plain one', () async {
      for (final invoice in [
        await fetch(),
        await fetch(zapRequest: signed, allowsNostr: false),
        await fetch(zapRequest: signed, nostrPubkey: null),
      ]) {
        expect(invoice.isZap, isFalse);
        expect(invoice.nostrPubkey, isNull);
      }
      for (final callback in callbacks) {
        expect(callback.queryParameters.keys, ['amount']);
      }
    });

    test('refuses a zap request that is not signed', () {
      final unsigned = ZapRequest(pubkey: 'a' * 64, tags: [], content: '');
      expect(fetch(zapRequest: unsigned), throwsArgumentError);
    });

    test('refuses an invoice of another amount', () {
      Matcher wrongAmount(int? actualMsats) => throwsA(
        isA<LnurlInvoiceAmountException>()
            .having((e) => e.expectedMsats, 'expectedMsats', 21000)
            .having((e) => e.actualMsats, 'actualMsats', actualMsats),
      );
      expect(fetch(answer: {'pr': 'lnbc21m1p'}), wrongAmount(2100000000));
      expect(fetch(answer: {'pr': 'lnbc1p'}), wrongAmount(null));
      expect(fetch(answer: {'pr': 'not an invoice'}), wrongAmount(null));
    });

    test('refuses an amount out of bounds without asking', () async {
      final outOfRange = throwsA(isA<LnurlAmountOutOfRangeException>());
      await expectLater(fetch(minSendable: 21001), outOfRange);
      await expectLater(fetch(maxSendable: 20999), outOfRange);
      expect(callbacks, isEmpty);

      await fetch(minSendable: 21000, maxSendable: 21000);
      expect(callbacks, hasLength(1));
    });

    test('gives the reason of the server', () {
      expect(
        fetch(answer: {'status': 'ERROR', 'reason': 'wallet offline'}),
        throwsA(
          isA<LnurlRefusedException>().having(
            (e) => e.reason,
            'reason',
            'wallet offline',
          ),
        ),
      );
    });

    test('throws a LnurlRequestException without an invoice', () {
      expect(fetch(answer: {}), throwsA(isA<LnurlRequestException>()));
    });

    test('cuts the comment without splitting a character', () async {
      await fetch(comment: 'ab😀', commentAllowed: 3);
      await fetch(comment: 'ab😀', commentAllowed: 4);
      await fetch(comment: 'ab😀', commentAllowed: 0);

      expect(callbacks.map((uri) => uri.queryParameters['comment']), [
        'ab',
        'ab😀',
        null,
      ]);
    });
  });

  group('LnurlResponse.fromJson', () {
    test('reads the NIP-57 fields', () {
      final response = LnurlResponse.fromJson({
        'callback': 'https://domain.com/callback',
        'minSendable': 1000,
        'maxSendable': 100000000,
        'commentAllowed': 255,
        'tag': 'payRequest',
        'allowsNostr': true,
        'nostrPubkey': 'serverPubkey',
      });

      expect(response.callback, 'https://domain.com/callback');
      expect(response.minSendable, 1000);
      expect(response.maxSendable, 100000000);
      expect(response.commentAllowed, 255);
      expect(response.tag, 'payRequest');
      expect(response.allowsNostr, isTrue);
      expect(response.nostrPubkey, 'serverPubkey');
    });

    test('reads a field of the wrong type as null', () {
      final response = LnurlResponse.fromJson({
        'callback': 'https://domain.com/callback',
        'commentAllowed': '255',
        'allowsNostr': 'true',
      });

      expect(response.commentAllowed, isNull);
      expect(response.allowsNostr, isFalse);
    });

    test('throws a FormatException without a callback', () {
      expect(
        () => LnurlResponse.fromJson({'status': 'ERROR'}),
        throwsFormatException,
      );
    });
  });
}
