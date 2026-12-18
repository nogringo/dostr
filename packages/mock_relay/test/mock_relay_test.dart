import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_mock_relay/dostr_mock_relay.dart';
import 'package:dostr_negentropy/dostr_negentropy.dart';
import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:dostr_nip44/dostr_nip44.dart';
import 'package:test/test.dart';

final String alicePrivateKey = 'a' * 64;
final String alice = Bip340.getPublicKey(alicePrivateKey);
final String bobPrivateKey = 'b' * 64;
final String bob = Bip340.getPublicKey(bobPrivateKey);

int now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

/// Signed by [alice], or by [bob] when [pubkey] is his.
Nip01Event note({
  String? pubkey,
  int kind = Nip01Event.kTextNoteKind,
  List<List<String>> tags = const [],
  String content = 'note',
  int createdAt = 1000,
}) => Bip340.signEvent(
  event: Nip01Event(
    pubkey: pubkey ?? alice,
    kind: kind,
    tags: tags,
    content: content,
    createdAt: createdAt,
  ),
  privateKey: pubkey == bob ? bobPrivateKey : alicePrivateKey,
);

Future<MockRelay> startRelay({Iterable<Nip01Event> events = const []}) =>
    start(MockRelay(), events: events);

Future<MockRelay> start(
  MockRelay relay, {
  Iterable<Nip01Event> events = const [],
}) async {
  await relay.start(events: events);
  addTearDown(relay.stop);
  return relay;
}

Nip01Event auth(List<List<String>> tags) =>
    note(kind: 22242, tags: tags, createdAt: now());

/// what an event of the signer holds, read as [alice]
Map<String, dynamic> signerMessage(Nip01Event event) =>
    jsonDecode(
          Nip44.decryptMessage(
            event.content,
            recipientPrivateKey: alicePrivateKey,
            senderPublicKey: event.pubkey,
          ),
        )
        as Map<String, dynamic>;

/// A bare websocket client, so these tests do not depend on dostr_core.
class Client {
  Client._(this._socket) {
    _socket.listen((data) {
      final message = jsonDecode(data as String) as List<dynamic>;
      messages.add(message);
      _incoming.add(message);
    }, onDone: _incoming.close);
  }

  static Future<Client> connect(MockRelay relay) async {
    final client = Client._(await WebSocket.connect(relay.url));
    addTearDown(client._socket.close);
    return client;
  }

  final WebSocket _socket;
  final List<List<dynamic>> messages = [];
  final _incoming = StreamController<List<dynamic>>.broadcast();
  var _nextId = 0;

  bool get closed => _socket.readyState == WebSocket.closed;

  void send(List<dynamic> message) => _socket.add(jsonEncode(message));

  Future<List<dynamic>> waitFor(bool Function(List<dynamic> message) test) {
    final found = messages.where(test).firstOrNull;
    if (found != null) return Future.value(found);
    return _incoming.stream.firstWhere(test).timeout(Duration(seconds: 2));
  }

  /// the events of [subscriptionId] received so far
  List<Nip01Event> eventsOf(String subscriptionId) => [
    for (final message in messages)
      if (message[0] == 'EVENT' && message[1] == subscriptionId)
        Nip01Event.fromJson(message[2]),
  ];

  Future<List<dynamic>> publish(Nip01Event event) {
    send(['EVENT', event.toJson()]);
    return waitFor((m) => m[0] == 'OK' && m[1] == event.id);
  }

  /// Opens a subscription and waits for its EOSE.
  Future<String> subscribe(Filter filter) async {
    final id = 'sub${_nextId++}';
    send(['REQ', id, filter.toJson()]);
    await waitFor((m) => m[0] == 'EOSE' && m[1] == id);
    return id;
  }

  Future<List<Nip01Event>> query(Filter filter) async =>
      eventsOf(await subscribe(filter));

  /// Everything the relay sent this socket before now has arrived.
  Future<void> roundTrip() => subscribe(Filter(ids: []));

  /// Answers the challenge the relay sent on connect with [auth], which gets
  /// the relay and challenge tags, and returns the OK.
  Future<List<dynamic>> authenticate(
    MockRelay relay,
    Nip01Event Function(List<List<String>> tags) auth,
  ) async {
    final challenge = await waitFor((m) => m[0] == 'AUTH');
    final event = auth([
      ['relay', relay.url],
      ['challenge', challenge[1] as String],
    ]);
    send(['AUTH', event.toJson()]);
    return waitFor((m) => m[0] == 'OK' && m[1] == event.id);
  }

  /// Sends a NIP-46 request as [alice] and returns the first [count] events
  /// the signer sends back.
  Future<List<Nip01Event>> signerEvents(
    String method, {
    List<dynamic> params = const [],
    int count = 1,
  }) async {
    final id = await subscribe(Filter(kinds: [24133], pTags: [alice]));
    await publish(
      note(
        kind: 24133,
        tags: [
          ['p', MockRemoteSigner.signerPublicKey],
        ],
        content: Nip44.encryptMessage(
          jsonEncode({'id': id, 'method': method, 'params': params}),
          senderPrivateKey: alicePrivateKey,
          recipientPublicKey: MockRemoteSigner.signerPublicKey,
        ),
      ),
    );
    await waitFor((_) => eventsOf(id).length >= count);
    return eventsOf(id).take(count).toList();
  }

  /// Sends a NIP-46 request as [alice] and returns the event that answers it
  /// with what it holds.
  Future<(Nip01Event, Map<String, dynamic>)> askSigner(
    String method, [
    List<dynamic> params = const [],
  ]) async {
    final answer = (await signerEvents(method, params: params)).single;
    return (answer, signerMessage(answer));
  }
}

void main() {
  group('stored events', () {
    test('a REQ gets the stored events it matches, then EOSE', () async {
      final mine = note(content: 'mine');
      final relay = await startRelay(
        events: [
          mine,
          note(pubkey: bob),
        ],
      );
      final client = await Client.connect(relay);

      final received = await client.query(Filter(authors: [alice]));

      expect(received.map((e) => e.id), [mine.id]);
    });

    test('a tag filter only matches the events carrying the tag', () async {
      final tagged = note(
        tags: [
          ['r', 'a'],
        ],
      );
      final otherValue = note(
        tags: [
          ['r', 'b'],
        ],
      );
      final valueless = note(
        tags: [
          ['r'],
        ],
      );
      final relay = await startRelay(events: [tagged, otherValue, valueless]);
      final client = await Client.connect(relay);

      final received = await client.query(
        Filter(
          tags: {
            '#r': ['a'],
          },
        ),
      );

      expect(received.map((e) => e.id), [tagged.id]);
    });

    test('several tag filters must all match', () async {
      final both = note(
        tags: [
          ['p', bob],
          ['t', 'nostr'],
        ],
      );
      final onlyP = note(
        tags: [
          ['p', bob],
        ],
      );
      final relay = await startRelay(events: [both, onlyP]);
      final client = await Client.connect(relay);

      final received = await client.query(
        Filter(
          pTags: [bob],
          tags: {
            '#t': ['nostr'],
          },
        ),
      );

      expect(received.map((e) => e.id), [both.id]);
    });

    test('a newer replaceable event replaces the stored one', () async {
      final relay = await startRelay();
      final client = await Client.connect(relay);
      final older = note(kind: 10002, createdAt: 1000);
      final newer = note(kind: 10002, createdAt: 2000);

      await client.publish(older);
      await client.publish(newer);
      await client.publish(note(kind: 10002, createdAt: 500));

      final received = await client.query(Filter(kinds: [10002]));
      expect(received.map((e) => e.id), [newer.id]);
    });

    test('an addressable event replaces the one with its d tag', () async {
      final relay = await startRelay();
      final client = await Client.connect(relay);
      Nip01Event article(String d, int createdAt) => note(
        kind: 30023,
        tags: [
          ['d', d],
        ],
        createdAt: createdAt,
      );
      final draft = article('post', 1000);
      final finalVersion = article('post', 2000);
      final other = article('other', 1000);

      await client.publish(draft);
      await client.publish(finalVersion);
      await client.publish(other);

      final received = await client.query(Filter(kinds: [30023]));
      expect(
        received.map((e) => e.id),
        unorderedEquals([finalVersion.id, other.id]),
      );
    });

    test('a deletion removes the events of its author only', () async {
      final mine = note(content: 'mine');
      final hers = note(pubkey: bob, content: 'hers');
      final relay = await startRelay(events: [mine, hers]);
      final client = await Client.connect(relay);

      await client.publish(
        note(
          kind: 5,
          tags: [
            ['e', mine.id],
            ['e', hers.id],
          ],
        ),
      );

      final received = await client.query(
        Filter(kinds: [Nip01Event.kTextNoteKind]),
      );
      expect(received.map((e) => e.id), [hers.id]);
    });

    test('the recipient of a gift wrap deletes it', () async {
      final wrap = Nip01Event(
        pubkey: 'c' * 64,
        kind: 1059,
        tags: [
          ['p', alice],
        ],
        content: '',
      );
      final relay = await startRelay(events: [wrap]);
      final client = await Client.connect(relay);

      await client.publish(
        note(
          kind: 5,
          tags: [
            ['e', wrap.id],
          ],
        ),
      );

      expect(await client.query(Filter(kinds: [1059])), isEmpty);
    });

    test('a deleted event sent again is refused', () async {
      final mine = note();
      final relay = await startRelay(events: [mine]);
      final client = await Client.connect(relay);
      await client.publish(
        note(
          kind: 5,
          tags: [
            ['e', mine.id],
          ],
        ),
      );

      final ok = await client.publish(mine);

      expect(ok.sublist(2), [false, 'deleted: user requested deletion']);
      expect(await client.query(Filter(ids: [mine.id])), isEmpty);
    });

    test('an a tag deletes the versions up to the deletion', () async {
      const tags = [
        ['d', 'post'],
      ];
      final old = note(kind: 30023, tags: tags, createdAt: 1000);
      final relay = await startRelay(events: [old]);
      final client = await Client.connect(relay);
      await client.publish(
        note(
          kind: 5,
          tags: [
            ['a', '30023:$alice:post'],
          ],
          createdAt: 2000,
        ),
      );
      final articles = Filter(kinds: [30023]);

      expect(await client.query(articles), isEmpty);
      expect((await client.publish(old))[2], isFalse);

      final rewritten = note(kind: 30023, tags: tags, createdAt: 3000);
      expect((await client.publish(rewritten))[2], isTrue);
      expect((await client.query(articles)).map((e) => e.id), [rewritten.id]);
    });

    test('a duplicate EVENT is acknowledged and not delivered again', () async {
      final relay = await startRelay();
      final reader = await Client.connect(relay);
      final writer = await Client.connect(relay);
      final id = await reader.subscribe(Filter(authors: [alice]));
      final event = note();

      await writer.publish(event);
      final duplicate = await writer.publish(event);
      await reader.roundTrip();

      expect(duplicate[2], isTrue);
      expect(reader.eventsOf(id), hasLength(1));
    });

    test('a duplicate EVENT gets no OK while answerEvents is false', () async {
      final relay = MockRelay(answerEvents: false);
      await relay.start();
      addTearDown(relay.stop);
      final client = await Client.connect(relay);
      final event = note();

      client.send(['EVENT', event.toJson()]);
      client.send(['EVENT', event.toJson()]);
      await client.roundTrip();

      expect(relay.events, hasLength(1));
      expect(client.messages.where((m) => m[0] == 'OK'), isEmpty);
    });

    test('an event a test gives again is not stored again', () async {
      final event = note();
      final relay = await startRelay(events: [event]);
      final client = await Client.connect(relay);
      final id = await client.subscribe(Filter(authors: [alice]));

      relay.publish(event);
      await client.roundTrip();
      expect(client.eventsOf(id), hasLength(1));

      await relay.stop();
      await relay.start(events: [event]);
      expect(relay.events, hasLength(1));
    });

    test('a limit keeps the lower ids of one created_at', () async {
      final events = [for (var i = 0; i < 10; i++) note(content: 'note $i')];
      final relay = await startRelay(events: events);
      final client = await Client.connect(relay);

      final received = await client.query(Filter(limit: 3));

      final ids = events.map((e) => e.id).toList()..sort();
      expect(received.map((e) => e.id), ids.take(3));
    });
  });

  group('a REQ written by hand', () {
    // JSON text, so a filter here does not go through Filter.toJson
    final first = note(content: 'first', createdAt: 1000);
    final reply = note(
      pubkey: bob,
      content: 'reply',
      createdAt: 2000,
      tags: [
        ['e', first.id],
        ['p', alice],
      ],
    );
    final profile = note(kind: 0, content: '{}', createdAt: 3000);

    /// the EVENTs that answer a REQ of [filters], as the relay wrote them
    Future<List<Map<String, dynamic>>> ask(String filters) async {
      final relay = await startRelay(events: [first, reply, profile]);
      final client = await Client.connect(relay);
      client._socket.add('["REQ","hand",$filters]');
      await client.waitFor((m) => m[0] == 'EOSE');
      return [
        for (final message in client.messages)
          if (message[0] == 'EVENT') message[2] as Map<String, dynamic>,
      ];
    }

    Future<List<String>> idsFor(String filters) async => [
      for (final event in await ask(filters)) event['id'] as String,
    ];

    test('ids, authors and kinds take the events they list', () async {
      expect(await idsFor('{"ids":["${reply.id}"]}'), [reply.id]);
      expect(await idsFor('{"authors":["$bob"]}'), [reply.id]);
      expect(await idsFor('{"kinds":[0]}'), [profile.id]);
      expect(await idsFor('{"authors":["$alice"],"kinds":[1]}'), [first.id]);
    });

    test('#e and #p take the events tagged with a value they list', () async {
      expect(await idsFor('{"#e":["${first.id}"]}'), [reply.id]);
      expect(await idsFor('{"#p":["$alice"]}'), [reply.id]);
      expect(await idsFor('{"#p":["$bob"]}'), isEmpty);
    });

    test('since and until take their own second', () async {
      expect(await idsFor('{"since":2000}'), [profile.id, reply.id]);
      expect(await idsFor('{"until":2000}'), [reply.id, first.id]);
      expect(await idsFor('{"since":1001,"until":1999}'), isEmpty);
    });

    test('limit keeps the newest', () async {
      expect(await idsFor('{"limit":2}'), [profile.id, reply.id]);
      expect(await idsFor('{"limit":0}'), isEmpty);
    });

    test('several filters give an event they both match once', () async {
      expect(
        await idsFor('{"kinds":[1]},{"authors":["$bob"]}'),
        unorderedEquals([first.id, reply.id]),
      );
    });

    test('an event goes out with the seven NIP-01 fields', () async {
      expect(await ask('{"authors":["$bob"]}'), [
        {
          'id': reply.id,
          'pubkey': bob,
          'created_at': 2000,
          'kind': 1,
          'tags': [
            ['e', first.id],
            ['p', alice],
          ],
          'content': 'reply',
          'sig': reply.sig,
        },
      ]);
    });
  });

  group('expiration', () {
    const expired = [
      ['expiration', '1'],
    ];

    test('an EVENT past its expiration is refused', () async {
      final relay = await startRelay();
      final client = await Client.connect(relay);

      final ok = await client.publish(note(tags: expired));

      expect(ok.sublist(2), [false, 'invalid: event expired']);
      expect(relay.events, isEmpty);
    });

    test('a stored event that expired is no longer served', () async {
      final relay = await startRelay();
      relay.events.add(note(tags: expired));
      final client = await Client.connect(relay);

      expect(await client.query(Filter(authors: [alice])), isEmpty);
    });

    test('a deletion that expired no longer refuses its target', () async {
      final mine = note();
      final relay = await startRelay();
      relay.events.add(
        note(
          kind: 5,
          tags: [
            ['e', mine.id],
            ...expired,
          ],
        ),
      );
      final client = await Client.connect(relay);

      expect((await client.publish(mine))[2], isTrue);
    });
  });

  group('what a client sends', () {
    test('an EVENT signed for another payload is refused', () async {
      final relay = await startRelay();
      final client = await Client.connect(relay);
      final forged = note().copyWith(sig: note(content: 'other').sig);

      final ok = await client.publish(forged);

      expect(ok.sublist(2), [false, 'invalid: bad signature']);
      expect(relay.events, isEmpty);
    });

    test('an unsigned EVENT is refused', () async {
      final relay = await startRelay();
      final client = await Client.connect(relay);

      final ok = await client.publish(
        Nip01Event(pubkey: alice, kind: 1, content: 'unsigned'),
      );

      expect(ok.sublist(2), [false, 'invalid: bad signature']);
    });

    test('an EVENT under an id that is not its hash is refused', () async {
      final relay = await startRelay();
      final client = await Client.connect(relay);
      final renamed = Nip01Event.fromJson({...note().toJson(), 'id': '0' * 64});

      final ok = await client.publish(renamed);

      expect(ok.sublist(2), [false, 'invalid: bad event id']);
      expect(relay.events, isEmpty);
    });

    test('an AUTH its author signed authenticates the socket', () async {
      final relay = MockRelay(requireAuthForRequests: true);
      await relay.start();
      addTearDown(relay.stop);
      final client = await Client.connect(relay);

      final ok = await client.authenticate(
        relay,
        (tags) => note(kind: 22242, tags: tags, createdAt: now()),
      );

      expect(ok[2], isTrue);
      expect(relay.connectionsAuthenticatedAs(alice), 1);
    });

    test('an AUTH dated an hour ago does not', () async {
      final relay = MockRelay(requireAuthForRequests: true);
      await relay.start();
      addTearDown(relay.stop);
      final client = await Client.connect(relay);

      final ok = await client.authenticate(
        relay,
        (tags) => note(kind: 22242, tags: tags, createdAt: now() - 3600),
      );

      expect(ok.sublist(2), [false, 'invalid: bad AUTH']);
      expect(relay.connectionsAuthenticatedAs(alice), 0);
    });

    test('a message the relay cannot read gets a NOTICE', () async {
      final relay = await startRelay();
      final client = await Client.connect(relay);

      client.send(['REQ']);
      client.send(['EVENT', <String, dynamic>{}]);
      client.send(['REQ', 'sub']);
      client.send(['REQ', 'sub', 'not a filter']);
      client.send(['COUNT', 'sub', <String, dynamic>{}]);
      client._socket.add('not json');
      client._socket.add([1, 2, 3]);
      await client.roundTrip();

      expect(client.messages.where((m) => m[0] == 'NOTICE'), hasLength(7));
      expect(relay.received('EVENT'), isEmpty);
      expect(relay.received('REQ'), hasLength(1), reason: 'the round trip');
    });

    test('an AUTH signed by someone else does not', () async {
      final relay = MockRelay(requireAuthForRequests: true);
      await relay.start();
      addTearDown(relay.stop);
      final client = await Client.connect(relay);

      final ok = await client.authenticate(relay, (tags) {
        final hers = note(pubkey: bob, kind: 22242, tags: tags);
        return Nip01Event(
          pubkey: alice,
          kind: hers.kind,
          tags: hers.tags,
          content: hers.content,
          createdAt: hers.createdAt,
          sig: hers.sig,
        );
      });

      expect(ok.sublist(2), [false, 'invalid: bad signature']);
      expect(relay.connectionsAuthenticatedAs(alice), 0);
    });

    test(
      'verifySignature replaces the BIP-340 check, not the id one',
      () async {
        final fakeSig = 'f' * 128;
        final relay = MockRelay(
          verifySignature: (event) => event.sig == fakeSig,
        );
        await relay.start();
        addTearDown(relay.stop);
        final client = await Client.connect(relay);
        final fake = Nip01Event(
          pubkey: 'c' * 64,
          kind: 1,
          content: 'fake',
          sig: fakeSig,
        );

        final accepted = await client.publish(fake);
        final refused = await client.publish(
          Nip01Event.fromJson({...fake.toJson(), 'id': '0' * 64}),
        );

        expect(accepted[2], isTrue);
        expect(refused.sublist(2), [false, 'invalid: bad event id']);
      },
    );
  });

  group('authentication', () {
    const refusal = 'auth-required: authenticate first';

    test('a REQ before AUTH is closed, and answered after', () async {
      final mine = note();
      final relay = await start(
        MockRelay(requireAuthForRequests: true),
        events: [mine],
      );
      final client = await Client.connect(relay);

      client.send(['REQ', 'early', Filter().toJson()]);
      final closed = await client.waitFor((m) => m[0] == 'CLOSED');
      await client.authenticate(relay, auth);
      final received = await client.query(Filter());

      expect(closed.sublist(1), ['early', refusal]);
      expect(received.map((e) => e.id), [mine.id]);
      expect(
        client.messages.where((m) => m[0] == 'AUTH'),
        hasLength(1),
        reason: 'the challenge came on connect, not again with the refusal',
      );
      expect(relay.acceptedAuths, 1);
    });

    test('an EVENT before AUTH is refused, and stored after', () async {
      final relay = await start(MockRelay(requireAuthForEvents: true));
      final client = await Client.connect(relay);
      final early = note(content: 'early');
      final late = note(content: 'late');

      final refused = await client.publish(early);
      await client.authenticate(relay, auth);
      final accepted = await client.publish(late);

      expect(refused.sublist(2), [false, refusal]);
      expect(accepted[2], isTrue);
      expect(relay.events.map((e) => e.id), [late.id]);
      expect(relay.receivedEvents.map((e) => e.id), [early.id, late.id]);
    });

    test('the challenge comes with each refusal when not on connect', () async {
      final relay = await start(
        MockRelay(requireAuthForRequests: true, challengeOnConnect: false),
      );
      final client = await Client.connect(relay);

      client.send(['REQ', 'a', Filter().toJson()]);
      await client.waitFor((m) => m[0] == 'CLOSED' && m[1] == 'a');
      expect(client.messages.map((m) => m[0]), ['AUTH', 'CLOSED']);
      client.send(['REQ', 'b', Filter().toJson()]);
      await client.waitFor((m) => m[0] == 'CLOSED' && m[1] == 'b');

      expect(client.messages.map((m) => m[0]), [
        'AUTH',
        'CLOSED',
        'AUTH',
        'CLOSED',
      ]);
      expect((await client.authenticate(relay, auth))[2], isTrue);
    });

    test('challengeOnConnect challenges without requiring anything', () async {
      final relay = await start(
        MockRelay(challengeOnConnect: true),
        events: [note()],
      );
      final client = await Client.connect(relay);

      expect(await client.query(Filter()), hasLength(1));
      expect((await client.authenticate(relay, auth))[2], isTrue);
      expect(relay.connectionsAuthenticatedAs(alice), 1);
    });

    test('a socket cannot answer the challenge of another one', () async {
      final relay = await start(MockRelay(challengeOnConnect: true));
      final first = await Client.connect(relay);
      final second = await Client.connect(relay);
      final challenge = (await first.waitFor((m) => m[0] == 'AUTH'))[1];
      final stolen = auth([
        ['relay', relay.url],
        ['challenge', challenge as String],
      ]);

      second.send(['AUTH', stolen.toJson()]);
      final ok = await second.waitFor((m) => m[0] == 'OK');

      expect(
        (await second.waitFor((m) => m[0] == 'AUTH'))[1],
        isNot(challenge),
      );
      expect(ok.sublist(2), [false, 'invalid: bad AUTH']);
    });

    test('an AUTH for another relay does not authenticate', () async {
      final relay = await start(MockRelay(challengeOnConnect: true));
      final client = await Client.connect(relay);

      final ok = await client.authenticate(
        relay,
        (tags) => auth([
          ['relay', 'ws://127.0.0.1:1'],
          tags[1],
        ]),
      );

      expect(ok.sublist(2), [false, 'invalid: bad AUTH']);
      expect(relay.acceptedAuths, 0);
    });

    test('an AUTH for the url of the relay written another way does', () async {
      final relay = await start(MockRelay(challengeOnConnect: true));
      final client = await Client.connect(relay);

      final ok = await client.authenticate(
        relay,
        (tags) => auth([
          ['relay', '${relay.url.replaceFirst('ws', 'WS')}/'],
          tags[1],
        ]),
      );

      expect(ok[2], isTrue);
      expect(relay.acceptedAuths, 1);
    });

    test('an AUTH gets no OK while answerAuth is false', () async {
      final relay = await start(
        MockRelay(challengeOnConnect: true, answerAuth: false),
      );
      final client = await Client.connect(relay);
      final challenge = await client.waitFor((m) => m[0] == 'AUTH');

      client.send([
        'AUTH',
        auth([
          ['relay', relay.url],
          ['challenge', challenge[1] as String],
        ]).toJson(),
      ]);
      await client.roundTrip();

      expect(client.messages.where((m) => m[0] == 'OK'), isEmpty);
      expect(relay.received('AUTH'), hasLength(1));
      expect(relay.connectionsAuthenticatedAs(alice), 0);
    });
  });

  group('what a test makes it refuse or leave unanswered', () {
    test('rejectEventsWith refuses every EVENT with its message', () async {
      final relay = await start(
        MockRelay(rejectEventsWith: 'blocked: not on the list'),
      );
      final accepted = <String>[];
      relay.onEvent = (event) => accepted.add(event.id);
      final client = await Client.connect(relay);

      final ok = await client.publish(note());

      expect(ok.sublist(2), [false, 'blocked: not on the list']);
      expect(relay.events, isEmpty);
      expect(accepted, isEmpty);
      expect(relay.receivedEvents, hasLength(1));
    });

    test('closeRequestsWith closes every REQ with its message', () async {
      final relay = await start(
        MockRelay(closeRequestsWith: 'error: shutting down'),
        events: [note()],
      );
      final client = await Client.connect(relay);

      client.send(['REQ', 'sub', Filter().toJson()]);
      final closed = await client.waitFor((m) => m[0] == 'CLOSED');

      expect(closed.sublist(1), ['sub', 'error: shutting down']);
      expect(client.eventsOf('sub'), isEmpty);
      expect(relay.activeSubscriptionCount, 0);
    });

    test('a REQ gets nothing while answerRequests is false', () async {
      final relay = await start(
        MockRelay(answerRequests: false),
        events: [note()],
      );
      final client = await Client.connect(relay);

      client.send([
        'REQ',
        'sub',
        Filter(authors: [alice]).toJson(),
      ]);
      // a round trip that waits for no EOSE
      await client.publish(note(pubkey: bob));

      expect(client.messages.map((m) => m[0]), ['OK']);
      expect(relay.received('REQ'), hasLength(1));
    });

    test('a REQ past maxSubscriptions gets a NOTICE', () async {
      final relay = await start(MockRelay(maxSubscriptions: 2));
      final client = await Client.connect(relay);
      await client.subscribe(Filter());
      await client.subscribe(Filter());

      client.send(['REQ', 'third', Filter().toJson()]);
      final notice = await client.waitFor((m) => m[0] == 'NOTICE');

      expect(notice, ['NOTICE', 'ERROR: too many concurrent REQs']);
      expect(relay.refusedRequests, 1);
      expect(relay.activeSubscriptionCount, 2);
    });

    test('an open id sent again, or a closed one, takes no room', () async {
      final relay = await start(MockRelay(maxSubscriptions: 2));
      final client = await Client.connect(relay);
      final first = await client.subscribe(Filter());
      final second = await client.subscribe(Filter());

      client.send([
        'REQ',
        first,
        Filter(authors: [alice]).toJson(),
      ]);
      client.send(['CLOSE', second]);
      await client.subscribe(Filter());

      expect(relay.refusedRequests, 0);
      expect(relay.activeSubscriptionCount, 2);
      expect(relay.openClients.single.mostSubscriptions, 2);
    });

    test('onMessage answers in place of the relay when it says so', () async {
      final relay = await startRelay(events: [note()]);
      relay.onMessage = (client, message) {
        if (message[0] != 'REQ' || message[1] != 'mine') return false;
        client.send(['CLOSED', 'mine', 'error: not today']);
        return true;
      };
      final client = await Client.connect(relay);

      client.send(['REQ', 'mine', Filter().toJson()]);
      final closed = await client.waitFor((m) => m[0] == 'CLOSED');
      final received = await client.query(Filter());

      expect(closed[2], 'error: not today');
      expect(client.eventsOf('mine'), isEmpty);
      expect(received, hasLength(1), reason: 'the relay answered the others');
      expect(relay.received('REQ'), hasLength(2));
    });

    test(
      'onMessage gets what the relay cannot read, before its NOTICE',
      () async {
        final relay = await startRelay();
        final seen = <Object?>[];
        relay.onMessage = (client, message) {
          seen.add(message[0]);
          return message[0] == 'COUNT';
        };
        final client = await Client.connect(relay);

        client.send(['COUNT', 'sub', <String, dynamic>{}]);
        client.send(['PING']);
        await client.roundTrip();

        expect(seen, ['COUNT', 'PING', 'REQ']);
        expect(client.messages.where((m) => m[0] == 'NOTICE'), [
          ['NOTICE', 'ERROR: bad msg: ["PING"]'],
        ]);
      },
    );
  });

  group('live subscriptions', () {
    test('an accepted EVENT reaches the matching subscriptions', () async {
      final relay = await startRelay();
      final reader = await Client.connect(relay);
      final writer = await Client.connect(relay);
      final mine = await reader.subscribe(Filter(authors: [alice]));
      final hers = await reader.subscribe(Filter(authors: [bob]));
      final event = note();

      await writer.publish(event);
      await reader.waitFor((m) => m[0] == 'EVENT' && m[1] == mine);

      expect(reader.eventsOf(mine).map((e) => e.id), [event.id]);
      expect(reader.eventsOf(hers), isEmpty);
    });

    test('an ephemeral event reaches them but is not stored', () async {
      final relay = await startRelay();
      final reader = await Client.connect(relay);
      final writer = await Client.connect(relay);
      final id = await reader.subscribe(Filter(kinds: [21133]));
      final ephemeral = note(kind: 21133);

      await writer.publish(ephemeral);
      await reader.waitFor((m) => m[0] == 'EVENT' && m[1] == id);

      expect(relay.events, isEmpty);
      expect(await writer.query(Filter(kinds: [21133])), isEmpty);
    });

    test('a replaceable event older than the stored one is refused', () async {
      final relay = await startRelay();
      final accepted = <String>[];
      relay.onEvent = (event) => accepted.add(event.id);
      final reader = await Client.connect(relay);
      final writer = await Client.connect(relay);
      final id = await reader.subscribe(Filter(kinds: [10000]));
      final current = note(kind: 10000, createdAt: 2000);

      await writer.publish(current);
      await reader.waitFor((m) => m[0] == 'EVENT' && m[1] == id);
      final ok = await writer.publish(note(kind: 10000, createdAt: 1000));
      await reader.roundTrip();

      expect(ok.sublist(2), [false, 'replaced: have newer event']);
      expect(reader.eventsOf(id).map((e) => e.id), [current.id]);
      expect(accepted, [current.id]);
    });
  });

  group('maxMessageLength', () {
    final filter = Filter(authors: [alice], search: 'café');
    final req = jsonEncode(['REQ', 'sub0', filter.toJson()]);

    test('a message one UTF-8 byte too long closes the socket', () async {
      final relay = MockRelay(maxMessageLength: utf8.encode(req).length - 1);
      await relay.start(events: [note()]);
      addTearDown(relay.stop);
      final client = await Client.connect(relay);

      client._socket.add(req);
      await client._incoming.stream.drain<void>();

      expect(client._socket.closeCode, WebSocketStatus.messageTooBig);
      expect(relay.oversizedMessages, 1);
      expect(relay.received('REQ'), isEmpty);
    });

    test('a message of exactly that length is answered', () async {
      final relay = MockRelay(maxMessageLength: utf8.encode(req).length);
      await relay.start(events: [note()]);
      addTearDown(relay.stop);
      final client = await Client.connect(relay);

      expect(await client.query(filter), hasLength(1));
      expect(relay.oversizedMessages, 0);
    });

    test('the NIP-11 document publishes it', () {
      final relay = MockRelay(maxSubscriptions: 20, maxMessageLength: 1000);

      expect(relay.relayInfo, {
        'limitation': {'max_subscriptions': 20, 'max_message_length': 1000},
      });
    });
  });

  group('negentropy', () {
    final nothing = Negentropy.bytesToHex(Negentropy([]).initiate());

    test(
      'a NEG-OPEN reconciles the stored events its filter matches',
      () async {
        final mine = note(content: 'mine');
        final relay = await startRelay(
          events: [
            mine,
            note(pubkey: bob),
          ],
        );
        final client = await Client.connect(relay);

        client.send([
          'NEG-OPEN',
          'neg',
          Filter(authors: [alice]).toJson(),
          nothing,
        ]);
        final answer = await client.waitFor((m) => m[0] == 'NEG-MSG');

        final result = Negentropy(
          [],
        ).reconcile(Negentropy.hexToBytes(answer[2] as String));
        expect(result.needIds, [mine.id]);
      },
    );

    test('ranges that all match get the version byte alone', () async {
      // enough events for the initial message to carry fingerprints
      final events = [
        for (var i = 0; i < 40; i++) note(content: 'note $i', createdAt: i),
      ];
      final items = [
        for (final event in events)
          NegentropyItem.fromHex(timestamp: event.createdAt, idHex: event.id),
      ];
      final relay = await startRelay(events: events);
      final client = await Client.connect(relay);

      client.send([
        'NEG-OPEN',
        'neg',
        Filter().toJson(),
        Negentropy.bytesToHex(Negentropy(items).initiate()),
      ]);
      final answer = await client.waitFor((m) => m[0] == 'NEG-MSG');

      expect(Negentropy.hexToBytes(answer[2] as String), [
        Negentropy.protocolVersion,
      ]);
    });

    test('a NEG-MSG after the NEG-CLOSE gets a NEG-ERR', () async {
      final relay = await startRelay(events: [note()]);
      final client = await Client.connect(relay);

      client.send(['NEG-OPEN', 'neg', Filter().toJson(), nothing]);
      await client.waitFor((m) => m[0] == 'NEG-MSG');
      client.send(['NEG-CLOSE', 'neg']);
      client.send(['NEG-MSG', 'neg', nothing]);

      final error = await client.waitFor((m) => m[0] == 'NEG-ERR');
      expect(error[1], 'neg');
      expect(error[2], startsWith('closed: '));
    });

    test(
      'a NEG-OPEN of another protocol version gets the version byte',
      () async {
        final relay = await startRelay();
        final client = await Client.connect(relay);

        client.send(['NEG-OPEN', 'neg', Filter().toJson(), '62']);

        final answer = await client.waitFor((m) => m[0] == 'NEG-MSG');
        expect(answer[2], '61');
      },
    );

    test('a payload it cannot read gets a NEG-ERR', () async {
      final relay = await startRelay();
      final client = await Client.connect(relay);

      client.send(['NEG-OPEN', 'neg', Filter().toJson(), '00']);

      final error = await client.waitFor((m) => m[0] == 'NEG-ERR');
      expect(error[1], 'neg');
    });

    for (final withClosed in [false, true]) {
      final verb = withClosed ? 'CLOSED' : 'NEG-ERR';

      test(
        'a NEG-OPEN before AUTH gets a $verb, and an answer after',
        () async {
          final relay = await start(
            MockRelay(
              requireAuthForNegentropy: true,
              refuseNegentropyWithClosed: withClosed,
            ),
          );
          final client = await Client.connect(relay);

          client.send(['NEG-OPEN', 'early', Filter().toJson(), nothing]);
          final refusal = await client.waitFor((m) => m[1] == 'early');
          await client.authenticate(relay, auth);
          client.send(['NEG-OPEN', 'late', Filter().toJson(), nothing]);
          final answer = await client.waitFor((m) => m[1] == 'late');

          expect(refusal, [verb, 'early', 'auth-required: authenticate first']);
          expect(answer[0], 'NEG-MSG');
          expect(relay.received('NEG-OPEN'), hasLength(2));
        },
      );
    }

    test('silenceNegentropyAfter stops the answers in the middle', () async {
      final relay = await start(
        MockRelay(silenceNegentropyAfter: 1),
        events: [note()],
      );
      final client = await Client.connect(relay);

      client.send(['NEG-OPEN', 'neg', Filter().toJson(), nothing]);
      await client.waitFor((m) => m[0] == 'NEG-MSG');
      client.send(['NEG-MSG', 'neg', nothing]);
      await client.roundTrip();

      expect(client.messages.where((m) => m[0].startsWith('NEG-')), [
        ['NEG-MSG', 'neg', isA<String>()],
      ]);
      expect(relay.negentropyAnswers, 1);
    });
  });

  group('MockRemoteSigner', () {
    test('answers under its own key for a user with another one', () async {
      final relay = await startRelay();
      MockRemoteSigner([relay]);
      final client = await Client.connect(relay);

      final (answer, response) = await client.askSigner('get_public_key');

      expect(answer.pubkey, MockRemoteSigner.signerPublicKey);
      expect(response['result'], MockRemoteSigner.userPublicKey);
      expect(
        MockRemoteSigner.userPublicKey,
        isNot(MockRemoteSigner.signerPublicKey),
      );
    });

    test('keeps answering when a test sets onEvent', () async {
      final relay = await startRelay();
      MockRemoteSigner([relay]);
      final seen = <int>[];
      relay.onEvent = (event) => seen.add(event.kind);
      final client = await Client.connect(relay);

      final (_, response) = await client.askSigner('ping');

      expect(response['result'], 'pong');
      expect(seen, [24133]);
    });

    test('ignores a request it cannot decrypt', () async {
      final relay = await startRelay();
      MockRemoteSigner([relay]);
      final client = await Client.connect(relay);

      await client.publish(
        note(
          kind: 24133,
          tags: [
            ['p', MockRemoteSigner.signerPublicKey],
          ],
          content: 'not a ciphertext',
        ),
      );
      final (_, response) = await client.askSigner('ping');

      expect(response['result'], 'pong');
    });

    test(
      'keeps the methods it was asked and the params of a connect',
      () async {
        final relay = await startRelay();
        final signer = MockRemoteSigner([relay]);
        final client = await Client.connect(relay);

        final (_, connected) = await client.askSigner('connect', [
          MockRemoteSigner.signerPublicKey,
          'secret',
        ]);
        final (_, loggedOut) = await client.askSigner('logout');

        expect(connected['result'], 'ack');
        expect(loggedOut['result'], 'ack');
        expect(signer.lastConnectParams, [
          MockRemoteSigner.signerPublicKey,
          'secret',
        ]);
        expect(signer.receivedMethods, ['connect', 'logout']);
      },
    );

    test('signs for its user what it is asked to', () async {
      final relay = await startRelay();
      MockRemoteSigner([relay]);
      final client = await Client.connect(relay);

      final (_, response) = await client.askSigner('sign_event', [
        '{"kind":1,"tags":[["t","nostr"]],"content":"asked","created_at":1000}',
      ]);

      final signed = Nip01Event.fromJson(jsonDecode(response['result']));
      expect(signed.toJson(), {
        'id': signed.payloadId,
        'pubkey': MockRemoteSigner.userPublicKey,
        'created_at': 1000,
        'kind': 1,
        'tags': [
          ['t', 'nostr'],
        ],
        'content': 'asked',
        'sig': signed.sig,
      });
      expect(
        Bip340.verify(
          message: signed.id,
          signature: signed.sig!,
          publicKey: MockRemoteSigner.userPublicKey,
        ),
        isTrue,
      );
    });

    test('signs another content and date when a test says so', () async {
      final relay = await startRelay();
      MockRemoteSigner([relay])
        ..signEventContentOverride = 'forged'
        ..signEventCreatedAtOffsetSeconds = 60;
      final client = await Client.connect(relay);

      final (_, response) = await client.askSigner('sign_event', [
        '{"kind":1,"tags":[],"content":"asked","created_at":1000}',
      ]);

      final signed = Nip01Event.fromJson(jsonDecode(response['result']));
      expect(signed.content, 'forged');
      expect(signed.createdAt, 1060);
      expect(signed.hasValidId, isTrue);
    });

    test('encrypts and decrypts for its user', () async {
      final relay = await startRelay();
      MockRemoteSigner([relay]);
      final client = await Client.connect(relay);
      const user = MockRemoteSigner.userPublicKey;

      final (_, nip44) = await client.askSigner('nip44_encrypt', [
        bob,
        'hello',
      ]);
      final (_, nip04) = await client.askSigner('nip04_encrypt', [
        bob,
        'hello',
      ]);
      final (_, from44) = await client.askSigner('nip44_decrypt', [
        bob,
        Nip44.encryptMessage(
          'hi',
          senderPrivateKey: bobPrivateKey,
          recipientPublicKey: user,
        ),
      ]);
      final (_, from04) = await client.askSigner('nip04_decrypt', [
        bob,
        Nip04.encrypt(
          'hi',
          senderPrivateKey: bobPrivateKey,
          recipientPublicKey: user,
        ),
      ]);

      expect(
        Nip44.decryptMessage(
          nip44['result'],
          recipientPrivateKey: bobPrivateKey,
          senderPublicKey: user,
        ),
        'hello',
      );
      expect(
        Nip04.decrypt(
          nip04['result'],
          recipientPrivateKey: bobPrivateKey,
          senderPublicKey: user,
        ),
        'hello',
      );
      expect(from44['result'], 'hi');
      expect(from04['result'], 'hi');
    });

    test('answers an error for what it cannot do or does not know', () async {
      final relay = await startRelay();
      MockRemoteSigner([relay]);
      final client = await Client.connect(relay);

      final (_, unreadable) = await client.askSigner('nip44_decrypt', [
        bob,
        'not a ciphertext',
      ]);
      final (_, unknown) = await client.askSigner('get_relays');

      expect(unreadable['error'], isNotEmpty);
      expect(unreadable.containsKey('result'), isFalse);
      expect(unknown['error'], 'Unknown method: get_relays');
    });

    test('answers what a test gives it for a method', () async {
      final relay = await startRelay();
      final signer = MockRemoteSigner([relay])
        ..answers['get_public_key'] = {'error': 'denied'};
      final client = await Client.connect(relay);

      final (_, response) = await client.askSigner('get_public_key');

      expect(response['error'], 'denied');
      expect(response.containsKey('result'), isFalse);
      expect(signer.receivedMethods, ['get_public_key']);
    });

    test('switch_relays answers null, or the relays a test gives', () async {
      final relay = await startRelay();
      final signer = MockRemoteSigner([relay]);
      final client = await Client.connect(relay);

      final (_, unchanged) = await client.askSigner('switch_relays');
      signer.switchRelaysResult = ['wss://relay.primal.net'];
      final (_, switched) = await client.askSigner('switch_relays');

      expect(unchanged.containsKey('result'), isTrue);
      expect(unchanged['result'], isNull);
      expect(jsonDecode(switched['result']), ['wss://relay.primal.net']);
    });

    test('authUrl sends an auth challenge before the answer', () async {
      final relay = await startRelay();
      MockRemoteSigner([relay]).authUrl = 'https://signer.example/approve';
      final client = await Client.connect(relay);

      final events = await client.signerEvents('ping', count: 2);

      final [challenge, answer] = events.map(signerMessage).toList();
      expect(challenge, {
        'id': answer['id'],
        'result': 'auth_url',
        'error': 'https://signer.example/approve',
      });
      expect(answer['result'], 'pong');
    });

    test(
      'contentsBeforeAnswer go out as they are, before the answer',
      () async {
        final relay = await startRelay();
        MockRemoteSigner([relay]).contentsBeforeAnswer = ['not a ciphertext'];
        final client = await Client.connect(relay);

        final [noise, answer] = await client.signerEvents('ping', count: 2);

        expect(noise.content, 'not a ciphertext');
        expect(noise.pubkey, MockRemoteSigner.signerPublicKey);
        expect(signerMessage(answer)['result'], 'pong');
      },
    );

    test('acceptNostrConnect answers an invitation with its secret', () async {
      final relay = await startRelay();
      final signer = MockRemoteSigner([relay]);
      final client = await Client.connect(relay);
      final id = await client.subscribe(Filter(kinds: [24133], pTags: [alice]));

      await signer.acceptNostrConnect(
        relay,
        'nostrconnect://$alice?relay=${Uri.encodeComponent(relay.url)}'
        '&secret=s3cret',
      );
      await client.waitFor((m) => m[0] == 'EVENT' && m[1] == id);

      final answer = client.eventsOf(id).single;
      expect(answer.pubkey, MockRemoteSigner.signerPublicKey);
      expect(signerMessage(answer), {'id': 'nostrconnect', 'result': 's3cret'});
    });
  });

  group('connections', () {
    const delay = Duration(milliseconds: 200);
    // a timer may fire a little early
    const atLeast = Duration(milliseconds: 150);

    test('delayResponse holds every answer', () async {
      final relay = MockRelay();
      await relay.start(delayResponse: delay);
      addTearDown(relay.stop);
      final client = await Client.connect(relay);

      final watch = Stopwatch()..start();
      await client.roundTrip();

      expect(watch.elapsed, greaterThan(atLeast));
    });

    test('delayConnection holds every handshake', () async {
      final relay = MockRelay();
      await relay.start(delayConnection: delay);
      addTearDown(relay.stop);

      final watch = Stopwatch()..start();
      await Client.connect(relay);

      expect(watch.elapsed, greaterThan(atLeast));
    });

    test('dropConnections closes the sockets and keeps accepting', () async {
      final relay = await startRelay();
      final dropped = await Client.connect(relay);
      await dropped.roundTrip();

      await relay.dropConnections();
      await dropped._incoming.stream.drain<void>();
      final next = await Client.connect(relay);
      await next.roundTrip();

      expect(dropped.closed, isTrue);
      expect(relay.clients, hasLength(2));
      expect(relay.openClients, hasLength(1));
    });

    test('sendToAll reaches every open socket', () async {
      final relay = await startRelay();
      final clients = [
        await Client.connect(relay),
        await Client.connect(relay),
      ];
      for (final client in clients) {
        await client.roundTrip();
      }

      relay.sendToAll(['NOTICE', 'going down']);

      for (final client in clients) {
        expect(await client.waitFor((m) => m[0] == 'NOTICE'), [
          'NOTICE',
          'going down',
        ]);
      }
    });

    test('a GET that accepts nostr+json gets the NIP-11 document', () async {
      final relay = await start(MockRelay(name: 'mock', maxSubscriptions: 20));
      final http = HttpClient();
      addTearDown(http.close);
      final uri = Uri.parse(relay.url).replace(scheme: 'http');

      final request = await http.getUrl(uri);
      request.headers.set(HttpHeaders.acceptHeader, 'application/nostr+json');
      final response = await request.close();
      final document = jsonDecode(await utf8.decodeStream(response));
      final plain = await (await http.getUrl(uri)).close();
      await plain.drain<void>();

      expect(response.headers.contentType?.mimeType, 'application/nostr+json');
      expect(document, {
        'name': 'mock',
        'limitation': {'max_subscriptions': 20},
      });
      expect(plain.statusCode, HttpStatus.badRequest);
    });
  });

  group('lifecycle', () {
    test('stop closes the client websockets', () async {
      final relay = MockRelay();
      await relay.start();
      final client = await Client.connect(relay);

      await relay.stop();
      await client._incoming.stream.drain<void>();

      expect(client.closed, isTrue);
    });

    test('stop during a delayed handshake refuses the socket', () async {
      final relay = MockRelay();
      await relay.start(delayConnection: Duration(milliseconds: 100));
      final connecting = WebSocket.connect(relay.url);
      await Future<void>.delayed(Duration(milliseconds: 20));

      await relay.stop();

      await expectLater(connecting, throwsA(anything));
      await Future<void>.delayed(Duration(milliseconds: 150));
      expect(relay.clients, isEmpty);
    });

    test('the url is known before start and kept across restarts', () async {
      final relay = MockRelay();
      final url = relay.url;
      await relay.start();
      await relay.stop();
      await relay.start(events: [note()]);
      addTearDown(relay.stop);

      final client = await Client.connect(relay);

      expect(relay.url, url);
      expect(await client.query(Filter(authors: [alice])), hasLength(1));
    });

    test('start throws when the port of its url is taken', () async {
      final relay = MockRelay();
      final url = relay.url;
      final other = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        Uri.parse(url).port,
      );
      addTearDown(other.close);

      await expectLater(relay.start(), throwsA(isA<SocketException>()));
      expect(relay.url, url, reason: 'it did not move to another port');
    });

    test('the port of a url is free and not one an OS gives', () async {
      final taken = <int>{};
      for (var port = 20000; port < 32768; port += 199) {
        try {
          addTearDown(
            (await ServerSocket.bind(InternetAddress.loopbackIPv4, port)).close,
          );
          taken.add(port);
        } on SocketException {
          // something else listens there, which a relay avoids as well
        }
      }

      final ports = {
        for (var i = 0; i < 4000; i++) Uri.parse(MockRelay().url).port,
      };

      expect(ports.intersection(taken), isEmpty);
      expect(ports.every((port) => port >= 20000 && port < 32768), isTrue);
    });
  });
}
