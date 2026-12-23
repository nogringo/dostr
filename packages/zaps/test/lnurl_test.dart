import 'dart:async';
import 'dart:convert';

import 'package:dostr_zaps/dostr_zaps.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  group('Lnurl', () {
    test('linkFromLud16 returns correct URL', () {
      expect(
        Lnurl.linkFromLud16('name@domain.com'),
        'https://domain.com/.well-known/lnurlp/name',
      );
    });

    test('linkFromLud16 returns null for invalid input', () {
      for (final lud16 in [
        'invalid',
        '',
        'name@',
        '@domain.com',
        'a@b.com@c.com',
        'na me@domain.com',
        'na/me@domain.com',
        'name@domain',
        'name@domain.com/path',
        'name@domain.com:99999',
      ]) {
        expect(Lnurl.linkFromLud16(lud16), isNull, reason: lud16);
      }
    });

    test('linkFromLud16 ignores case and surrounding spaces', () {
      expect(
        Lnurl.linkFromLud16(' Na-m_e.1+Tag@Sub.Domain.com\n'),
        'https://sub.domain.com/.well-known/lnurlp/na-m_e.1+tag',
      );
    });

    test('linkFromLud16 gives an http link for an onion domain', () {
      expect(
        Lnurl.linkFromLud16('name@Domain.onion'),
        'http://domain.onion/.well-known/lnurlp/name',
      );
      expect(
        Lnurl.linkFromLud16('name@onion.com'),
        'https://onion.com/.well-known/lnurlp/name',
      );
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

      // a MockClient does not refuse these links, a real client does
      test('a LnurlRequestException for a link no client can ask', () async {
        final client = http.Client();
        addTearDown(client.close);
        final lnurl = Lnurl(transport: HttpLnurlTransport(client));
        for (final link in [
          'invalid',
          '',
          '/callback',
          'https:///callback',
          'https://domain.com:99999/callback',
        ]) {
          final unasked = throwsA(
            isA<LnurlRequestException>().having(
              (e) => e.cause,
              'cause',
              isA<FormatException>(),
            ),
          );
          await expectLater(
            lnurl.getLnurlResponse(link),
            unasked,
            reason: link,
          );
          await expectLater(
            lnurl.fetchInvoice(
              lnurlResponse: LnurlResponse(callback: link),
              amountSats: 21,
            ),
            unasked,
            reason: link,
          );
        }
      });

      test('a LnurlRequestException that tells the error status', () {
        // getalby.com answers an unknown user this way
        expect(
          answer(http.Response('{"status":404,"error":"Not Found"}', 404)),
          throwsA(
            isA<LnurlRequestException>().having(
              (e) => '${e.cause}',
              'cause',
              contains('status 404'),
            ),
          ),
        );
      });

      test('a LnurlRequestException for an answer past maxBytes', () async {
        const body = '{"callback":"https://domain.com/callback"}';
        Future<LnurlResponse> read(int maxBytes) => Lnurl(
          transport: HttpLnurlTransport(
            MockClient((_) async => http.Response(body, 200)),
            maxBytes: maxBytes,
          ),
        ).getLnurlResponse('https://domain.com/link');

        await expectLater(read(body.length - 1), unreadable);
        expect((await read(body.length)).callback, isNotEmpty);
      });

      group('a LnurlRequestException once the timeout runs out', () {
        final timedOut = throwsA(
          isA<LnurlRequestException>()
              .having((e) => e.host, 'host', 'domain.com')
              .having((e) => e.cause, 'cause', isA<TimeoutException>()),
        );

        Future<LnurlResponse> ask(http.Client client) => Lnurl(
          transport: HttpLnurlTransport(
            client,
            timeout: const Duration(milliseconds: 50),
          ),
        ).getLnurlResponse('https://domain.com/link');

        test('without an answer', () {
          expect(
            ask(MockClient((_) => Completer<http.Response>().future)),
            timedOut,
          );
        });

        test('with an answer that never ends', () {
          final body = StreamController<List<int>>();
          addTearDown(body.close);
          expect(
            ask(
              MockClient.streaming(
                (_, _) async => http.StreamedResponse(body.stream, 200),
              ),
            ),
            timedOut,
          );
        });

        test('and aborts the request', () async {
          final aborted = Completer<void>();
          final client = MockClient.streaming((request, _) {
            (request as http.Abortable).abortTrigger!.then(aborted.complete);
            return Completer<http.StreamedResponse>().future;
          });
          await expectLater(ask(client), timedOut);
          expect(aborted.isCompleted, isTrue);
        });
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

  test('Lnurl reads the errors of any transport', () async {
    final transport = _FakeTransport({
      'https://domain.com/refused': (
        statusCode: 200,
        body: '{"status":"ERROR","reason":"no user"}',
      ),
    });
    final lnurl = Lnurl(transport: transport);

    // asked over https whatever the link says
    await expectLater(
      lnurl.getLnurlResponse('http://domain.com/refused'),
      throwsA(
        isA<LnurlRefusedException>().having(
          (e) => e.reason,
          'reason',
          'no user',
        ),
      ),
    );
    await expectLater(
      lnurl.getLnurlResponse('https://domain.com/offline'),
      throwsA(
        isA<LnurlRequestException>()
            .having((e) => e.host, 'host', 'domain.com')
            .having((e) => e.cause, 'cause', transport.offline),
      ),
    );
  });

  test('Lnurl reads a valid answer whatever its status', () async {
    for (final statusCode in [200, 302, 404, 500]) {
      final lnurl = Lnurl(
        transport: _FakeTransport({
          'https://domain.com/link': (
            statusCode: statusCode,
            body: '{"tag":"payRequest","callback":"https://domain.com/cb"}',
          ),
          'https://domain.com/cb?amount=21000': (
            statusCode: statusCode,
            body: '{"pr":"lnbc210n1p"}',
          ),
        }),
      );
      final server = await lnurl.getLnurlResponse('https://domain.com/link');
      final invoice = await lnurl.fetchInvoice(
        lnurlResponse: server,
        amountSats: 21,
      );
      expect(invoice.invoice, 'lnbc210n1p', reason: '$statusCode');
    }
  });

  test('Lnurl asks over https, or http for an onion service', () async {
    for (final (link, asked) in [
      ('http://domain.com/a', 'https://domain.com/a'),
      ('https://domain.com/a', 'https://domain.com/a'),
      ('http://domain.onion/a', 'http://domain.onion/a'),
      ('http://DOMAIN.ONION:8080/a', 'http://domain.onion:8080/a'),
      ('https://domain.onion/a', 'https://domain.onion/a'),
      ('http://onion.com/a', 'https://onion.com/a'),
    ]) {
      final lnurl = Lnurl(
        transport: _FakeTransport({
          asked: (statusCode: 200, body: '{"callback":"$link"}'),
          '$asked?amount=21000': (statusCode: 200, body: '{"pr":"lnbc210n1p"}'),
        }),
      );
      final server = await lnurl.getLnurlResponse(link);
      final invoice = await lnurl.fetchInvoice(
        lnurlResponse: server,
        amountSats: 21,
      );
      expect(invoice.invoice, 'lnbc210n1p', reason: link);
    }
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

    test('refuses a zap request for another amount', () async {
      ZapRequest requestOf(String amount) => ZapRequest(
        pubkey: 'a' * 64,
        tags: [
          ['amount', amount],
        ],
        content: '',
        sig: 'f' * 128,
      );
      for (final amount in ['1000', '21', 'x']) {
        await expectLater(
          fetch(zapRequest: requestOf(amount)),
          throwsArgumentError,
          reason: amount,
        );
      }
      expect(callbacks, isEmpty);

      expect((await fetch(zapRequest: requestOf('21000'))).isZap, isTrue);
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
        'nostrPubkey': 'a' * 64,
      });

      expect(response.callback, 'https://domain.com/callback');
      expect(response.minSendable, 1000);
      expect(response.maxSendable, 100000000);
      expect(response.commentAllowed, 255);
      expect(response.tag, 'payRequest');
      expect(response.allowsNostr, isTrue);
      expect(response.nostrPubkey, 'a' * 64);
      expect(response.supportsZaps, isTrue);
    });

    test('reads a nostrPubkey that is not a hex pubkey as null', () {
      String? read(String nostrPubkey) => LnurlResponse.fromJson({
        'callback': 'https://domain.com/callback',
        'nostrPubkey': nostrPubkey,
      }).nostrPubkey;

      for (final invalid in ['', 'a' * 63, 'g' * 64, 'npub1${'a' * 59}']) {
        expect(read(invalid), isNull, reason: invalid);
      }
      expect(read('A' * 64), 'a' * 64);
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

    test('throws a FormatException for another kind of LNURL', () {
      expect(
        () => LnurlResponse.fromJson({
          'callback': 'https://domain.com/callback',
          'tag': 'withdrawRequest',
        }),
        throwsFormatException,
      );
    });

    test('throws a FormatException without a callback', () {
      expect(
        () => LnurlResponse.fromJson({'status': 'ERROR'}),
        throwsFormatException,
      );
    });
  });
}

class _FakeTransport implements LnurlTransport {
  final Map<String, ({int statusCode, String body})> answers;
  final offline = Exception('offline');

  _FakeTransport(this.answers);

  @override
  Future<({int statusCode, String body})> get(Uri url) async =>
      answers['$url'] ?? (throw offline);
}
