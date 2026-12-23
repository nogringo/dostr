import 'dart:convert';

import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:dostr_relay_url/dostr_relay_url.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:dostr_zaps/dostr_zaps.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'mocks/mock_slow_signer.dart';

void main() {
  final relay1 = RelayUrl.parse('wss://relay1.example.com');
  final relay2 = RelayUrl.parse('wss://relay2.example.com');
  final key = Bip340.generateKeyPair();

  group('Zaps.fetchInvoice', () {
    const link = 'https://domain.com/.well-known/lnurlp/name';
    final nostrPubkey = 'b' * 64;
    late int linkRequests;
    late List<Uri> callbacks;
    late _CountingSigner signer;

    setUp(() {
      linkRequests = 0;
      callbacks = [];
      signer = _CountingSigner(Bip340Signer(key.privateKey));
    });

    /// Zaps 21 sats, whose invoice starts with `lnbc210n1`, through a server
    /// that answers [server] at [link].
    Future<InvoiceResponse> fetch({
      Map<String, dynamic> server = const {},
      int amountSats = 21,
      String? comment,
      List<RelayUrl>? relays,
      LnurlResponse? lnurlResponse,
    }) =>
        Zaps(
          lnurl: Lnurl(
            transport: HttpLnurlTransport(
              MockClient((request) async {
                if (request.url == Uri.parse(link)) {
                  linkRequests++;
                  return http.Response(
                    jsonEncode({
                      'callback': 'https://domain.com/callback',
                      'allowsNostr': true,
                      'nostrPubkey': nostrPubkey,
                      ...server,
                    }),
                    200,
                  );
                }
                callbacks.add(request.url);
                return http.Response(jsonEncode({'pr': 'lnbc210n1p'}), 200);
              }),
            ),
          ),
        ).fetchInvoice(
          lud16Link: link,
          amountSats: amountSats,
          signer: signer,
          pubkey: 'pubkey',
          relays: relays ?? [relay1, relay2],
          eventId: 'eventId',
          addressableId: '30023:pubkey:d',
          eventKind: 30023,
          comment: comment,
          lnurlResponse: lnurlResponse,
        );

    test('gives an invoice that carries a signed zap request', () async {
      final invoice = await fetch(comment: 'thanks!');

      expect(invoice.invoice, 'lnbc210n1p');
      expect(invoice.amountSats, 21);
      expect(invoice.isZap, isTrue);
      expect(invoice.nostrPubkey, nostrPubkey);

      final query = callbacks.single.queryParameters;
      expect(query['amount'], '21000');
      expect(query['lnurl'], Lnurl.encodeLink(link));
      final zapRequest = Nip01Event.tryFromJson(jsonDecode(query['nostr']!))!;
      expect(await const Bip340EventVerifier().verify(zapRequest), isTrue);
      expect(zapRequest.kind, ZapRequest.kZapRequestKind);
      expect(zapRequest.pubkey, key.publicKey);
      expect(zapRequest.content, 'thanks!');
      expect(zapRequest.tags, [
        ['relays', relay1, relay2],
        ['amount', '21000'],
        ['lnurl', Lnurl.encodeLink(link)],
        ['p', 'pubkey'],
        ['e', 'eventId'],
        ['a', '30023:pubkey:d'],
        ['k', '30023'],
      ]);
    });

    test('gives a plain invoice, unsigned, without zap support', () async {
      for (final server in [
        {'allowsNostr': false},
        {'nostrPubkey': null},
      ]) {
        final invoice = await fetch(server: server);
        expect(invoice.isZap, isFalse, reason: '$server');
      }
      expect(signer.signed, 0);
      for (final callback in callbacks) {
        expect(callback.queryParameters.keys, ['amount']);
      }
    });

    test('sends the comment to a server that takes comments', () async {
      await fetch(comment: 'thanks!', server: {'commentAllowed': 6});
      await fetch(comment: 'thanks!');

      expect(callbacks.map((uri) => uri.queryParameters['comment']), [
        'thanks',
        null,
      ]);
    });

    test('asks for no signature for an amount out of bounds', () async {
      final outOfRange = throwsA(isA<LnurlAmountOutOfRangeException>());
      await expectLater(fetch(server: {'minSendable': 21001}), outOfRange);
      await expectLater(fetch(server: {'maxSendable': 20999}), outOfRange);
      await expectLater(fetch(amountSats: -21), throwsArgumentError);

      expect(signer.signed, 0);
      expect(callbacks, isEmpty);
    });

    test('asks the server nothing without relays for the receipt', () async {
      await expectLater(fetch(relays: []), throwsArgumentError);

      expect(linkRequests, 0);
      expect(signer.signed, 0);
    });

    test('asks the server only for the invoice given its answer', () async {
      LnurlResponse answer({int? minSendable}) => LnurlResponse(
        callback: 'https://domain.com/given',
        allowsNostr: true,
        nostrPubkey: nostrPubkey,
        minSendable: minSendable,
      );

      final invoice = await fetch(lnurlResponse: answer());
      expect(invoice.isZap, isTrue);
      expect(callbacks.single.path, '/given');

      await expectLater(
        fetch(lnurlResponse: answer(minSendable: 21001)),
        throwsA(isA<LnurlAmountOutOfRangeException>()),
      );
      expect(signer.signed, 1);
      expect(linkRequests, 0);
    });

    test('asks no invoice to a server that is not LNURL-pay', () async {
      await expectLater(
        fetch(server: {'tag': 'withdrawRequest'}),
        throwsA(isA<LnurlRequestException>()),
      );

      expect(signer.signed, 0);
      expect(callbacks, isEmpty);
    });

    test('throws when the server cannot be reached', () async {
      final zaps = Zaps(
        lnurl: Lnurl(
          transport: HttpLnurlTransport(
            MockClient((_) async => http.Response('not found', 404)),
          ),
        ),
      );
      await expectLater(
        zaps.fetchInvoice(
          lud16Link: link,
          amountSats: 21,
          signer: signer,
          pubkey: 'pubkey',
          relays: [relay1],
        ),
        throwsA(isA<LnurlRequestException>()),
      );
      expect(signer.signed, 0);
    });
  });

  group('Zaps', () {
    test(
      'createZapRequest names the lnurl and the kind of the event',
      () async {
        const link = 'https://domain.com/.well-known/lnurlp/name';
        final zapRequest = await Zaps.createZapRequest(
          amountSats: 21,
          signer: Bip340Signer(key.privateKey),
          pubkey: 'pubkey',
          lud16Link: link,
          addressableId: '30023:pubkey:d',
          eventKind: 30023,
          relays: [relay1],
        );

        expect(zapRequest.getFirstTag('lnurl'), Lnurl.encodeLink(link));
        expect(zapRequest.getFirstTag('k'), '30023');
      },
    );

    test(
      'createZapRequest returns a valid ZapRequest for correct inputs',
      () async {
        final amount = 1000;
        final eventId = 'eventId';
        final comment = 'comment';
        final pubkey = 'pubkey';
        final relays = [relay1, relay2];
        ZapRequest zapRequest = await Zaps.createZapRequest(
          amountSats: amount,
          eventId: eventId,
          comment: comment,
          signer: Bip340Signer(key.privateKey),
          pubkey: pubkey,
          relays: relays,
        );

        expect(zapRequest, isNotNull);
        expect(
          zapRequest.tags,
          containsAll([
            ['amount', (amount * 1000).toString()],
            ['e', eventId],
            ['p', pubkey],
            ['relays', ...relays],
          ]),
        );
        expect(zapRequest.content, comment);
        expect(zapRequest.sig, isNotNull);
      },
    );

    test(
      'createZapRequest with a slow signer gives a valid id and signature',
      () async {
        ZapRequest zapRequest = await Zaps.createZapRequest(
          amountSats: 1000,
          eventId: 'eventId',
          comment: 'comment',
          signer: MockSlowSigner(
            innerSigner: Bip340Signer(key.privateKey),
            delay: const Duration(milliseconds: 1100),
          ),
          pubkey: 'pubkey',
          relays: [relay1],
        );

        expect(zapRequest.hasValidId, isTrue);
        expect(
          Bip340.verify(
            message: zapRequest.id,
            signature: zapRequest.sig!,
            publicKey: zapRequest.pubkey,
          ),
          isTrue,
        );
      },
    );

    test('createZapRequest throws for a negative amount', () async {
      expect(
        () async => await Zaps.createZapRequest(
          amountSats: -1000,
          eventId: 'eventId',
          comment: 'comment',
          signer: Bip340Signer(key.privateKey),
          pubkey: 'pubkey',
          relays: [relay1, relay2],
        ),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('createZapRequest throws without relays', () async {
      await expectLater(
        Zaps.createZapRequest(
          amountSats: 1000,
          signer: Bip340Signer(key.privateKey),
          pubkey: 'pubkey',
          relays: [],
        ),
        throwsArgumentError,
      );
    });

    test('ZapRequest.nip01Event keeps a zap request as it is', () {
      final event = ZapRequest(
        pubkey: key.publicKey,
        tags: [],
        content: '',
      ).copyWith(sig: 'f' * 128);

      final zapRequest = ZapRequest.nip01Event(event: event);

      expect(zapRequest.id, event.id);
      expect(zapRequest.sig, event.sig);
    });

    test('ZapRequest.nip01Event throws for another kind', () {
      final note = Nip01Event(
        pubkey: key.publicKey,
        kind: 1,
        tags: [],
        content: '',
      );

      expect(() => ZapRequest.nip01Event(event: note), throwsArgumentError);
    });
  });
}

class _CountingSigner extends MockSlowSigner {
  int signed = 0;

  _CountingSigner(NostrSigner innerSigner)
    : super(innerSigner: innerSigner, delay: Duration.zero);

  @override
  Future<Nip01Event> sign(Nip01Event event) {
    signed++;
    return super.sign(event);
  }
}
