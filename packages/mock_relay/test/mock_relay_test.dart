import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_mock_relay/dostr_mock_relay.dart';
import 'package:dostr_nip44/dostr_nip44.dart';
import 'package:dostr_nip77/dostr_nip77.dart';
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

Future<MockRelay> startRelay({Iterable<Nip01Event> events = const []}) async {
  final relay = MockRelay();
  await relay.start(events: events);
  addTearDown(relay.stop);
  return relay;
}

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

  /// Sends a NIP-46 request as [alice] and returns the event that answers it
  /// with what it holds.
  Future<(Nip01Event, Map<String, dynamic>)> askSigner(String method) async {
    final id = await subscribe(Filter(kinds: [24133], pTags: [alice]));
    await publish(
      note(
        kind: 24133,
        tags: [
          ['p', MockRemoteSigner.signerPublicKey],
        ],
        content: Nip44.encryptMessage(
          jsonEncode({'id': id, 'method': method, 'params': []}),
          senderPrivateKey: alicePrivateKey,
          recipientPublicKey: MockRemoteSigner.signerPublicKey,
        ),
      ),
    );
    final answer = Nip01Event.fromJson(
      (await waitFor((m) => m[0] == 'EVENT' && m[1] == id))[2],
    );
    final response = Nip44.decryptMessage(
      answer.content,
      recipientPrivateKey: alicePrivateKey,
      senderPublicKey: answer.pubkey,
    );
    return (answer, jsonDecode(response) as Map<String, dynamic>);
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
    final nothing = NegentropyEncoder.bytesToHex(
      NegentropyEncoder.createInitialMessage([]),
    );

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

        final (_, needIds, _) = NegentropyEncoder.reconcile(
          NegentropyEncoder.hexToBytes(answer[2] as String),
          [],
        );
        expect(needIds, [mine.id]);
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
        NegentropyEncoder.bytesToHex(
          NegentropyEncoder.createInitialMessage(items),
        ),
      ]);
      final answer = await client.waitFor((m) => m[0] == 'NEG-MSG');

      expect(NegentropyEncoder.hexToBytes(answer[2] as String), [
        NegentropyEncoder.protocolVersion,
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
