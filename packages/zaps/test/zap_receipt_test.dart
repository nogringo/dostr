import 'dart:convert';

import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:dostr_zaps/dostr_zaps.dart';
import 'package:test/test.dart';

const server = 'serverPubkey';
const recipient = 'recipientPubkey';
const sender = 'senderPubkey';
const lnurl =
    'lnurl1dp68gurn8ghj7um5v93kketj9ehx2amn9uh8wetvdskkkmn0wahz7mrww4excup0dajx2mrv92x9xp';

/// A request for 1500 sats from [sender] to [recipient], unless told otherwise.
String zapRequest({
  String to = recipient,
  int kind = ZapRequest.kZapRequestKind,
  List<List<String>> tags = const [
    ['amount', '1500000'],
    ['lnurl', lnurl],
  ],
}) => jsonEncode({
  'pubkey': sender,
  'kind': kind,
  'sig': 'sig',
  'created_at': 1234567880,
  'content': 'thanks!',
  'tags': [
    ['p', to],
    ...tags,
  ],
});

/// A receipt signed by [server] for an invoice of 1500 sats, unless told
/// otherwise.
Nip01Event receipt({
  String pubkey = server,
  int kind = ZapReceipt.kKind,
  String bolt11 = 'lnbc15u1p3xnhl2pp5',
  String? description,
  List<List<String>> tags = const [],
}) => Nip01Event(
  pubkey: pubkey,
  kind: kind,
  tags: [
    ['p', recipient],
    ['bolt11', bolt11],
    ['description', description ?? zapRequest()],
    ...tags,
  ],
  content: '',
  createdAt: 1234567890,
);

void main() {
  group('ZapReceipt.fromEvent', () {
    test('reads the receipt and its zap request', () {
      final event = receipt(
        tags: [
          ['preimage', 'preimage'],
          ['e', 'eventId'],
          ['a', '30023:pubkey:d'],
        ],
      );
      final zapReceipt = ZapReceipt.fromEvent(event);

      expect(zapReceipt.id, event.id);
      expect(zapReceipt.addressableId, '30023:pubkey:d');
      expect(zapReceipt.pubkey, server);
      expect(zapReceipt.paidAt, 1234567890);
      expect(zapReceipt.bolt11, 'lnbc15u1p3xnhl2pp5');
      expect(zapReceipt.amountMsats, 1500000);
      expect(zapReceipt.amountSats, 1500);
      expect(zapReceipt.preimage, 'preimage');
      expect(zapReceipt.recipient, recipient);
      expect(zapReceipt.eventId, 'eventId');
      expect(zapReceipt.anon, isNull);
      expect(zapReceipt.zapRequest!.kind, ZapRequest.kZapRequestKind);
      expect(zapReceipt.sender, sender);
      expect(zapReceipt.comment, 'thanks!');
      expect(zapReceipt.lnurl, lnurl);
    });

    test('reads the anon tag of the zap request, not its own', () {
      String? anon(List<List<String>> tags) => ZapReceipt.fromEvent(
        receipt(
          description: zapRequest(tags: tags),
          tags: [
            ['anon', 'receipt'],
          ],
        ),
      ).anon;

      expect(
        anon([
          ['anon', 'encrypted'],
        ]),
        'encrypted',
      );
      expect(
        anon([
          ['anon'],
        ]),
        '',
      );
      expect(anon([[]]), isNull);
    });

    test('throws an ArgumentError for another kind', () {
      expect(
        () => ZapReceipt.fromEvent(receipt(kind: 1)),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('has no zap request when the description is not one', () {
      for (final description in ['not json', '[]', '{}', zapRequest(kind: 1)]) {
        final zapReceipt = ZapReceipt.fromEvent(
          receipt(description: description),
        );

        expect(zapReceipt.zapRequest, isNull, reason: description);
        expect(zapReceipt.sender, isNull);
      }
    });

    test('ignores tags without a value', () {
      final zapReceipt = ZapReceipt.fromEvent(
        Nip01Event(
          pubkey: server,
          kind: ZapReceipt.kKind,
          tags: [
            ['p'],
            ['bolt11'],
            ['description'],
          ],
          content: '',
        ),
      );

      expect(zapReceipt.recipient, isNull);
      expect(zapReceipt.bolt11, isNull);
      expect(zapReceipt.amountMsats, isNull);
      expect(zapReceipt.zapRequest, isNull);
    });
  });

  group('ZapReceipt.isValid', () {
    bool isValid(Nip01Event event, {String? recipientLnurl = lnurl}) =>
        ZapReceipt.fromEvent(
          event,
        ).isValid(nostrPubkey: server, recipientLnurl: recipientLnurl);

    test('accepts a receipt that matches its zap request', () {
      expect(isValid(receipt()), isTrue);
    });

    test('compares the lnurl ignoring case', () {
      expect(isValid(receipt(), recipientLnurl: lnurl.toUpperCase()), isTrue);
    });

    test('compares the links, however the lnurl is written', () {
      const link = 'https://domain.com/.well-known/lnurlp/name';
      final forms = [
        Lnurl.encodeLink(link),
        Lnurl.encodeLink('https://Domain.com/.well-known/lnurlp/Name'),
        'name@domain.com',
        ' Name@Domain.com',
        link,
      ];
      bool isValidWith(String requested, String expected) => isValid(
        receipt(
          description: zapRequest(
            tags: [
              ['lnurl', requested],
            ],
          ),
        ),
        recipientLnurl: expected,
      );

      for (final form in forms) {
        expect(isValidWith(form, forms.first), isTrue, reason: form);
        expect(isValidWith(forms.first, form), isTrue, reason: form);
        expect(isValidWith(form, lnurl), isFalse, reason: form);
        expect(isValidWith(form, 'other@domain.com'), isFalse, reason: form);
      }
    });

    test('refuses a lnurl that cannot be read', () {
      final encoded = Lnurl.encodeLink('https://domain.com');
      for (final broken in [
        '',
        'lnurl1',
        'lnurl1qqqqqq',
        'lnurl1bio',
        '${encoded.substring(0, encoded.length - 1)}b',
      ]) {
        final description = zapRequest(
          tags: [
            ['lnurl', broken],
          ],
        );
        expect(
          isValid(receipt(description: description), recipientLnurl: encoded),
          isFalse,
          reason: broken,
        );
      }
    });

    test('accepts a zap request without amount or lnurl', () {
      expect(isValid(receipt(description: zapRequest(tags: []))), isTrue);
      expect(isValid(receipt(), recipientLnurl: null), isTrue);
    });

    test('refuses a receipt that another key signed', () {
      expect(isValid(receipt(pubkey: 'otherPubkey')), isFalse);
    });

    test('refuses an invoice of another amount', () {
      expect(isValid(receipt(bolt11: 'lnbc20u1p3xnhl2pp5')), isFalse);
    });

    test('refuses an amount that differs by less than a sat', () {
      final description = zapRequest(
        tags: [
          ['amount', '1500400'],
        ],
      );

      expect(isValid(receipt(description: description)), isFalse);
    });

    test('refuses an invoice without amount', () {
      expect(isValid(receipt(bolt11: 'lnbc1p3xnhl2pp5')), isFalse);
    });

    test('refuses the lnurl of someone else', () {
      expect(isValid(receipt(), recipientLnurl: 'lnurl1other'), isFalse);
    });

    test('refuses a receipt without zap request', () {
      expect(isValid(receipt(description: 'not json')), isFalse);
    });

    test('refuses an event that is not the one of the zap request', () {
      for (final (name, id) in [('e', 'eventId'), ('a', '30023:pubkey:d')]) {
        bool isValidFor(List<List<String>> requestTags) => isValid(
          receipt(
            description: zapRequest(tags: requestTags),
            tags: [
              [name, id],
            ],
          ),
        );

        expect(
          isValidFor([
            [name, id],
          ]),
          isTrue,
          reason: name,
        );
        expect(
          isValidFor([
            [name, 'other'],
          ]),
          isFalse,
          reason: name,
        );
        expect(isValidFor([]), isFalse, reason: name);
      }
    });

    test('accepts a receipt that leaves out the event', () {
      final description = zapRequest(
        tags: [
          ['e', 'eventId'],
          ['a', '30023:pubkey:d'],
        ],
      );
      expect(isValid(receipt(description: description)), isTrue);
    });

    test('refuses a zap request to someone else', () {
      expect(
        isValid(receipt(description: zapRequest(to: 'otherPubkey'))),
        isFalse,
      );
    });
  });

  group('ZapReceipt.verify', () {
    final key = Bip340.generateKeyPair();

    Future<bool> verify({String? sig, String nostrPubkey = server}) {
      final request = Bip340.signEvent(
        event: ZapRequest(
          pubkey: key.publicKey,
          tags: [
            ['p', recipient],
          ],
          content: '',
        ),
        privateKey: key.privateKey,
      ).copyWith(sig: sig);
      return ZapReceipt.fromEvent(
        receipt(description: request.toJsonString()),
      ).verify(
        eventVerifier: const Bip340EventVerifier(),
        nostrPubkey: nostrPubkey,
      );
    }

    test('accepts a valid receipt whose sender signed', () async {
      expect(await verify(), isTrue);
    });

    test('refuses a zap request its sender did not sign', () async {
      expect(await verify(sig: '0' * 128), isFalse);
    });

    test('refuses a receipt that is not valid', () async {
      expect(await verify(nostrPubkey: 'otherPubkey'), isFalse);
    });
  });
}
