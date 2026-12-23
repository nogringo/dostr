import 'dart:convert';

import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:dostr_zaps/dostr_zaps.dart';
import 'package:test/test.dart';

import 'mocks/fake_network.dart';

void main() {
  group('ZapReceipts', () {
    final key = Bip340.generateKeyPair();
    late FakeRelays relays;
    late ZapReceipts zapReceipts;
    late int requests;

    setUp(() {
      requests = 0;
      relays = FakeRelays();
      zapReceipts = ZapReceipts(
        query: relays.query,
        subscribe: relays.subscribe,
        eventVerifier: const Bip340EventVerifier(),
      );
    });

    const server = 'serverPubkey';

    /// A receipt of [server] for a zap of 2100 sats to [recipient], whose
    /// invoice is [bolt11]. The zap request is a new one, signed unless [sig] is
    /// given, and has the [tags] of the receipt unless [requestTags] is given.
    Nip01Event receipt({
      String pubkey = server,
      String recipient = 'recipient',
      String bolt11 = 'lnbc21u1p',
      String? sig,
      List<List<String>> tags = const [],
      List<List<String>>? requestTags,
    }) => Nip01Event(
      pubkey: pubkey,
      kind: ZapReceipt.kKind,
      tags: [
        ['p', recipient],
        ['bolt11', bolt11],
        [
          'description',
          Bip340.signEvent(
            event: ZapRequest(
              pubkey: key.publicKey,
              tags: [
                ['p', recipient],
                ['amount', '2100000'],
                ...requestTags ?? tags,
              ],
              content: '${requests++}',
            ),
            privateKey: key.privateKey,
          ).copyWith(sig: sig).toJsonString(),
        ],
        ...tags,
      ],
      content: '',
    );

    test('fetchZappedReceipts asks the receipts the server signed', () async {
      relays.events.add(
        receipt(
          tags: [
            ['e', 'eventId'],
          ],
        ),
      );

      final receipts = await zapReceipts
          .fetchZappedReceipts(
            pubkey: 'recipient',
            nostrPubkey: server,
            eventId: 'eventId',
          )
          .toList();

      expect(receipts.single.recipient, 'recipient');
      expect(receipts.single.amountSats, 2100);
      final query = relays.queries.single;
      expect(query.filter.kinds, [ZapReceipt.kKind]);
      expect(query.filter.authors, [server]);
      expect(query.filter.pTags, ['recipient']);
      expect(query.filter.eTags, ['eventId']);
      expect(query.filter.aTags, isNull);
      expect(query.timeout, const Duration(seconds: 10));
    });

    test('fetchZappedReceipts drops the receipts that are not valid', () async {
      relays.events.addAll([
        receipt(),
        receipt(pubkey: 'otherServer'),
        receipt(recipient: 'someoneElse'),
        receipt(bolt11: 'lnbc1u1p'),
        receipt(sig: '0' * 128),
      ]);

      final receipts = await zapReceipts
          .fetchZappedReceipts(pubkey: 'recipient', nostrPubkey: server)
          .toList();

      expect(receipts.single.amountMsats, 2100000);
    });

    test('gives a receipt that several relays hold once', () async {
      final event = receipt();
      relays.events.addAll([event, event]);

      final receipts = await zapReceipts
          .fetchZappedReceipts(pubkey: 'recipient', nostrPubkey: server)
          .toList();

      expect(receipts, hasLength(1));
    });

    test('gives one receipt per zap request', () async {
      final first = receipt();
      Nip01Event again({String? bolt11, String? sig}) => first.copyWith(
        tags: [
          for (final tag in first.tags)
            if (tag[0] == 'bolt11' && bolt11 != null)
              ['bolt11', bolt11]
            else if (tag[0] == 'description' && sig != null)
              [
                'description',
                Nip01Event.tryFromJson(
                  jsonDecode(tag[1]),
                )!.copyWith(sig: sig).toJsonString(),
              ]
            else
              tag,
        ],
        createdAt: first.createdAt + 1,
      );
      final otherRequest = receipt();
      final events = [
        again(sig: '0' * 128),
        first,
        again(),
        again(bolt11: 'lnbc21u1q'),
        otherRequest,
      ];
      expect(events.map((event) => event.id).toSet(), hasLength(5));
      relays.events.addAll(events);

      final receipts = await zapReceipts
          .fetchZappedReceipts(pubkey: 'recipient', nostrPubkey: server)
          .toList();
      expect(receipts.map((r) => r.id), [first.id, otherRequest.id]);

      final live = zapReceipts.subscribeToZapReceipts(
        pubkey: 'recipient',
        nostrPubkey: server,
      );
      final received = live.receipts.toList();
      events.forEach(relays.push);
      await live.close();
      expect((await received).map((r) => r.id), [first.id, otherRequest.id]);
    });

    test('drops a receipt whose zap request is for another event', () async {
      relays.events.add(
        receipt(
          tags: [
            ['e', 'eventId'],
          ],
          requestTags: [
            ['e', 'otherEventId'],
          ],
        ),
      );

      final receipts = await zapReceipts
          .fetchZappedReceipts(
            pubkey: 'recipient',
            nostrPubkey: server,
            eventId: 'eventId',
          )
          .toList();

      expect(receipts, isEmpty);
    });

    test('drops a receipt that names what is asked in a second tag', () async {
      relays.events.addAll([
        receipt(
          tags: [
            ['e', 'otherEventId'],
            ['e', 'eventId'],
            ['a', '30023:pubkey:d'],
          ],
        ),
        receipt(
          tags: [
            ['e', 'eventId'],
            ['a', '30023:pubkey:other'],
            ['a', '30023:pubkey:d'],
          ],
        ),
        receipt(
          recipient: 'someoneElse',
          tags: [
            ['p', 'recipient'],
            ['e', 'eventId'],
            ['a', '30023:pubkey:d'],
          ],
        ),
      ]);

      final receipts = await zapReceipts
          .fetchZappedReceipts(
            pubkey: 'recipient',
            nostrPubkey: server,
            eventId: 'eventId',
            addressableId: '30023:pubkey:d',
          )
          .toList();

      expect(receipts, isEmpty);
    });

    test('fetchZappedReceipts bounds the receipts', () async {
      await zapReceipts
          .fetchZappedReceipts(
            pubkey: 'recipient',
            nostrPubkey: server,
            since: 1,
            until: 2,
            limit: 3,
          )
          .toList();

      final filter = relays.queries.single.filter;
      expect((filter.since, filter.until, filter.limit), (1, 2, 3));
    });

    test('fetchZappedReceipts passes its timeout and addressable id', () async {
      await zapReceipts
          .fetchZappedReceipts(
            pubkey: 'recipient',
            nostrPubkey: server,
            addressableId: '30023:pubkey:d',
            timeout: const Duration(seconds: 3),
          )
          .toList();

      final query = relays.queries.single;
      expect(query.filter.aTags, ['30023:pubkey:d']);
      expect(query.filter.eTags, isNull);
      expect(query.timeout, const Duration(seconds: 3));
    });

    group('fetchZappedReceiptsOfEvents', () {
      const alice = ZapRecipient(pubkey: 'alice', nostrPubkey: server);
      const malloryOnSameServer = ZapRecipient(
        pubkey: 'mallory',
        nostrPubkey: server,
      );
      const mallory = ZapRecipient(
        pubkey: 'mallory',
        nostrPubkey: 'malloryServer',
      );

      Nip01Event zapOf(
        String eventId, {
        required String to,
        String from = server,
        List<List<String>> requestTags = const [],
      }) => receipt(
        pubkey: from,
        recipient: to,
        tags: [
          ['e', eventId],
        ],
        requestTags: [
          ['e', eventId],
          ...requestTags,
        ],
      );

      Future<List<(String?, String?)>> fetch(
        Map<String, List<ZapRecipient>> recipients,
      ) => zapReceipts
          .fetchZappedReceiptsOfEvents(recipients: recipients)
          .map((receipt) => (receipt.eventId, receipt.recipient))
          .toList();

      test('asks for the receipts of all the events at once', () async {
        relays.events.addAll([
          zapOf('note1', to: 'alice'),
          zapOf('note2', to: 'mallory', from: 'malloryServer'),
          zapOf('note3', to: 'alice'),
        ]);

        final receipts = await zapReceipts
            .fetchZappedReceiptsOfEvents(
              recipients: {
                'note1': [alice],
                'note2': [mallory],
                'note3': [alice],
                'withoutRecipient': [],
              },
              since: 0,
              until: 1 << 40,
              limit: 3,
              timeout: const Duration(seconds: 3),
            )
            .toList();

        expect(receipts.map((r) => r.eventId), ['note1', 'note2', 'note3']);
        final (:filter, :timeout) = relays.queries.single;
        expect(filter.kinds, [ZapReceipt.kKind]);
        expect(filter.authors, [server, 'malloryServer']);
        expect(filter.pTags, ['alice', 'mallory']);
        expect(filter.eTags, ['note1', 'note2', 'note3']);
        expect(filter.aTags, isNull);
        expect((filter.since, filter.until, filter.limit), (0, 1 << 40, 3));
        expect(timeout, const Duration(seconds: 3));
      });

      test(
        'drops the zaps that a server adds to the notes of others',
        () async {
          relays.events.addAll([
            zapOf('aliceNote', to: 'mallory', from: 'malloryServer'),
            zapOf('aliceNote', to: 'alice', from: 'malloryServer'),
            zapOf('aliceNote', to: 'alice'),
          ]);

          expect(
            await fetch({
              'aliceNote': [alice],
              'malloryNote': [mallory],
            }),
            [('aliceNote', 'alice')],
          );
          expect(
            relays.events.every(relays.queries.single.filter.matches),
            true,
          );
        },
      );

      test('drops a zap to someone else on the same server', () async {
        relays.events.addAll([
          zapOf('aliceNote', to: 'mallory'),
          zapOf('aliceNote', to: 'alice'),
        ]);

        expect(
          await fetch({
            'aliceNote': [alice],
            'malloryNote': [malloryOnSameServer],
          }),
          [('aliceNote', 'alice')],
        );
      });

      test('gives the zaps to each split of an event', () async {
        relays.events.addAll([
          zapOf('note', to: 'alice'),
          zapOf('note', to: 'mallory', from: 'malloryServer'),
        ]);

        expect(
          await fetch({
            'note': [alice, mallory],
          }),
          [('note', 'alice'), ('note', 'mallory')],
        );
      });

      test('gives one receipt per zap request', () async {
        final first = zapOf('note', to: 'alice');
        relays.events.addAll([
          first,
          first,
          first.copyWith(createdAt: first.createdAt + 1),
        ]);
        expect(relays.events.map((event) => event.id).toSet(), hasLength(2));

        expect(
          await fetch({
            'note': [alice],
          }),
          hasLength(1),
        );
      });

      test('compares the lnurl of the recipient', () async {
        relays.events.addAll([
          for (final lnurl in ['alice@domain.com', 'mallory@domain.com'])
            zapOf(
              'note',
              to: 'alice',
              requestTags: [
                ['lnurl', lnurl],
              ],
            ),
        ]);

        final receipts = await zapReceipts
            .fetchZappedReceiptsOfEvents(
              recipients: {
                'note': [
                  const ZapRecipient(
                    pubkey: 'alice',
                    nostrPubkey: server,
                    lnurl: 'alice@domain.com',
                  ),
                ],
              },
            )
            .toList();

        expect(receipts.single.lnurl, 'alice@domain.com');
      });

      test('asks nothing when no event has a recipient', () async {
        expect(await fetch({}), isEmpty);
        expect(await fetch({'note': []}), isEmpty);
        expect(relays.queries, isEmpty);
      });
    });

    test(
      'subscribeToZapReceipts streams valid receipts until closed',
      () async {
        final subscription = zapReceipts.subscribeToZapReceipts(
          pubkey: 'recipient',
          nostrPubkey: server,
        );
        final receipts = subscription.receipts.toList();

        relays.push(receipt(pubkey: 'otherServer'));
        relays.push(receipt(sig: '0' * 128));
        final event = receipt();
        relays.push(event);
        relays.push(event);
        await subscription.close();

        expect((await receipts).single.pubkey, server);
        expect(relays.subscriptions.single.kinds, [ZapReceipt.kKind]);
        expect(relays.subscriptions.single.authors, [server]);
        expect(relays.subscriptions.single.pTags, ['recipient']);
        expect(relays.closed, 1);
      },
    );

    test('subscribeToZapReceipts bounds the stored receipts', () {
      zapReceipts.subscribeToZapReceipts(
        pubkey: 'recipient',
        nostrPubkey: server,
        since: 1,
        limit: 2,
      );
      zapReceipts.subscribeToZapReceipts(
        pubkey: 'recipient',
        nostrPubkey: server,
      );

      expect(relays.subscriptions.map((f) => (f.since, f.until, f.limit)), [
        (1, null, 2),
        (null, null, null),
      ]);
    });

    test('reads with the only callback it is given', () async {
      relays.events.add(receipt());
      final reader = ZapReceipts(
        query: relays.query,
        eventVerifier: const Bip340EventVerifier(),
      );
      final listener = ZapReceipts(
        subscribe: relays.subscribe,
        eventVerifier: const Bip340EventVerifier(),
      );
      Stream<ZapReceipt> fetch(ZapReceipts receipts) => receipts
          .fetchZappedReceipts(pubkey: 'recipient', nostrPubkey: server);
      ZapReceiptsSubscription subscribe(ZapReceipts receipts) => receipts
          .subscribeToZapReceipts(pubkey: 'recipient', nostrPubkey: server);

      expect(await fetch(reader).toList(), hasLength(1));
      expect(() => subscribe(reader), throwsUnsupportedError);

      final live = subscribe(listener);
      final received = live.receipts.toList();
      relays.push(receipt());
      await live.close();
      expect(await received, hasLength(1));
      expect(() => fetch(listener), throwsUnsupportedError);
      expect(
        () => listener.fetchZappedReceiptsOfEvents(recipients: {}),
        throwsUnsupportedError,
      );
    });
  });
}
