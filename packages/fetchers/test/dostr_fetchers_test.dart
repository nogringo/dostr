import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_fetchers/dostr_fetchers.dart';
import 'package:dostr_fetchers/src/replaceable_asks.dart'
    show maxAuthorsPerFilter, maxFiltersPerReq;
import 'package:dostr_home_relays/dostr_home_relays.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

const alice =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const bob = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

Nip01Event relayList(
  List<List<String>> tags, {
  String pubkey = alice,
  int createdAt = 1000,
  int kind = 10002,
}) => Nip01Event(
  pubkey: pubkey,
  kind: kind,
  tags: tags,
  content: '',
  createdAt: createdAt,
).copyWith(sig: 'f' * 128);

Nip01Event metadata(
  String name, {
  String pubkey = alice,
  int createdAt = 1000,
  int kind = 0,
}) => Nip01Event(
  pubkey: pubkey,
  kind: kind,
  tags: [],
  content: jsonEncode({'name': name}),
  createdAt: createdAt,
).copyWith(sig: 'f' * 128);

final owner = Bip340Signer('1' * 64);

/// A `kind:10013` of [signer], [privateTags] encrypted to itself.
Future<Nip01Event> privateRelayList(
  List<List<String>> privateTags, {
  NostrSigner? signer,
  int createdAt = 1000,
}) async {
  final author = signer ?? owner;
  return Nip01Event(
    pubkey: author.publicKey,
    kind: 10013,
    tags: [],
    content: await author.encryptNip44(
      plaintext: jsonEncode(privateTags),
      recipientPubkey: author.publicKey,
    ),
    createdAt: createdAt,
  ).copyWith(sig: 'f' * 128);
}

class AcceptAll implements EventVerifier {
  @override
  Future<bool> verify(Nip01Event event) async => true;
}

/// Keeps the last event saved per kind, pubkey and d tag.
class MemoryCache implements ReplaceableEventCache {
  final Map<String, Nip01Event> events = {};

  static String _key(int kind, String pubkey, String? dTag) =>
      '$kind|$pubkey|${dTag ?? ''}';

  @override
  Future<Nip01Event?> load({
    required int kind,
    required String pubkey,
    String? dTag,
  }) async => events[_key(kind, pubkey, dTag)];

  @override
  Future<void> save(Nip01Event event) async =>
      events[_key(event.kind, event.pubkey, event.dTag)] = event;
}

/// Answers every REQ with all its [events], whatever the filter, then EOSE.
/// A REQ of more than [maxFilters] filters or asking for more than
/// [maxAuthors] authors gets a CLOSED with [refusal] instead.
class LocalRelay {
  final List<Nip01Event> events;
  final int? maxFilters;
  final int? maxAuthors;
  final String refusal;
  late final HttpServer _server;

  /// The filters of each REQ received.
  final List<List<Object?>> reqFilters = [];

  LocalRelay(
    this.events, {
    this.maxFilters,
    this.maxAuthors,
    this.refusal = 'bad req: too big',
  });

  RelayUrl get url => RelayUrl.parse('ws://127.0.0.1:${_server.port}');

  int get reqCount => reqFilters.length;

  /// The authors each REQ received asks for.
  List<List<Object?>> get reqAuthors => [
    for (final filters in reqFilters) _authorsOf(filters),
  ];

  /// How many authors each filter of each REQ received asks for.
  List<List<int>> get reqLotSizes => [
    for (final filters in reqFilters)
      [
        for (final filter in filters)
          ((filter as Map)['authors'] as List).length,
      ],
  ];

  static List<Object?> _authorsOf(List<Object?> filters) => [
    for (final filter in filters) ...?(filter as Map)['authors'] as List?,
  ];

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.transform(WebSocketTransformer()).listen((socket) {
      socket.listen((data) {
        final message = jsonDecode(data as String) as List;
        if (message[0] != 'REQ') return;
        final id = message[1];
        final filters = message.sublist(2);
        reqFilters.add(filters);
        if (filters.length > (maxFilters ?? filters.length) ||
            _authorsOf(filters).length > (maxAuthors ?? double.infinity)) {
          socket.add(jsonEncode(['CLOSED', id, refusal]));
          return;
        }
        for (final event in events) {
          socket.add(jsonEncode(['EVENT', id, event.toJson()]));
        }
        socket.add(jsonEncode(['EOSE', id]));
      });
    });
  }

  Future<void> stop() => _server.close(force: true);
}

void main() {
  late RelayManager relayManager;
  late RelayReqs reqs;
  final relays = <LocalRelay>[];

  Future<RelayUrl> startRelay(List<Nip01Event> events) async {
    final relay = LocalRelay(events);
    await relay.start();
    relays.add(relay);
    return relay.url;
  }

  /// A relay that accepts the connection and never answers.
  Future<RelayUrl> startSilentRelay({List<List<Object?>>? received}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.transform(WebSocketTransformer()).listen((socket) {
      if (received == null) return;
      socket.listen((data) => received.add(jsonDecode(data as String) as List));
    });
    addTearDown(() => server.close(force: true));
    return RelayUrl.parse('ws://127.0.0.1:${server.port}');
  }

  Future<LocalRelay> startCountedRelay(List<Nip01Event> events) async {
    final relay = LocalRelay(events);
    await relay.start();
    relays.add(relay);
    return relay;
  }

  setUp(() {
    relayManager = RelayManager(
      nostrTransportFactory: webSocketTransportFactory(pingInterval: null),
    );
    reqs = RelayReqs(relayManager: relayManager, eventVerifier: AcceptAll());
  });

  tearDown(() async {
    await relayManager.dispose();
    await Future.wait(relays.map((relay) => relay.stop()));
    relays.clear();
  });

  test('writeRelaysOf keeps the r tags not marked read, each once', () {
    final list = relayList([
      ['r', 'wss://both.example.com/'],
      ['r', 'wss://write.example.com', 'write'],
      ['r', 'wss://read.example.com', 'read'],
      ['r', 'wss://Both.example.com'],
      ['relay', 'wss://other.example.com'],
    ]);

    expect(writeRelaysOf(list), [
      'wss://both.example.com',
      'wss://write.example.com',
    ]);
  });

  test('readRelaysOf keeps the r tags not marked write, allRelaysOf all', () {
    final list = relayList([
      ['r', 'wss://both.example.com/'],
      ['r', 'wss://write.example.com', 'write'],
      ['r', 'wss://read.example.com', 'read'],
      ['r', 'wss://Both.example.com'],
      ['relay', 'wss://other.example.com'],
    ]);

    expect(readRelaysOf(list), [
      'wss://both.example.com',
      'wss://read.example.com',
    ]);
    expect(allRelaysOf(list), [
      'wss://both.example.com',
      'wss://write.example.com',
      'wss://read.example.com',
    ]);
  });

  group('Nip65Fetcher', () {
    test('keeps the newest list across relays', () async {
      final old = relayList([
        ['r', 'wss://old.example.com'],
      ], createdAt: 1000);
      final current = relayList([
        ['r', 'wss://new.example.com'],
      ], createdAt: 2000);
      final fetcher = Nip65Fetcher(
        reqs: reqs,
        relays: [
          await startRelay([old]),
          await startRelay([current]),
        ],
      );

      expect((await fetcher.fetch(alice))?.id, current.id);
    });

    test('keeps the lowest id on a tie', () async {
      final first = relayList([
        ['r', 'wss://a.example.com'],
      ]);
      final second = relayList([
        ['r', 'wss://b.example.com'],
      ]);
      final lowest = first.id.compareTo(second.id) < 0 ? first : second;
      final fetcher = Nip65Fetcher(
        reqs: reqs,
        relays: [
          await startRelay([first, second]),
        ],
      );

      expect((await fetcher.fetch(alice))?.id, lowest.id);
    });

    test('also asks the home relays of the pubkey', () async {
      final current = relayList([
        ['r', 'wss://home.example.com'],
      ]);
      final fetcher = Nip65Fetcher(
        reqs: reqs,
        relays: [],
        homeRelayList: HomeRelayList([
          await startRelay([current]),
        ]),
      );

      expect((await fetcher.fetch(alice))?.id, current.id);
    });

    test('ignores events that do not match the filter', () async {
      final fetcher = Nip65Fetcher(
        reqs: reqs,
        relays: [
          await startRelay([
            relayList([
              ['r', 'wss://bob.example.com'],
            ], pubkey: bob),
            relayList([
              ['r', 'wss://note.example.com'],
            ], kind: 1),
          ]),
        ],
      );

      expect(await fetcher.fetch(alice), isNull);
    });

    test('gives up on a relay that never answers', () async {
      final fetcher = Nip65Fetcher(
        reqs: reqs,
        relays: [await startSilentRelay()],
        timeout: const Duration(milliseconds: 200),
      );

      expect(await fetcher.fetch(alice), isNull);
    });

    test('watches each newer list, ending on the newest', () async {
      final newest = relayList([], createdAt: 3000);
      final fetcher = Nip65Fetcher(
        reqs: reqs,
        relays: [
          await startRelay([
            relayList([], createdAt: 2000),
            relayList([], createdAt: 1000),
            newest,
          ]),
        ],
      );

      final versions = await fetcher.watch(alice).toList();

      expect(versions.last.id, newest.id);
      for (var i = 1; i < versions.length; i++) {
        expect(versions[i].createdAt, greaterThan(versions[i - 1].createdAt));
      }
    });

    test('watches a list before a relay that never answers', () async {
      final current = relayList([]);
      final fetcher = Nip65Fetcher(
        reqs: reqs,
        relays: [
          await startRelay([current]),
          await startSilentRelay(),
        ],
        timeout: const Duration(minutes: 1),
      );

      expect((await fetcher.watch(alice).first).id, current.id);
    }, timeout: const Timeout(Duration(seconds: 5)));

    test('looks up a pubkey watched twice at the same time once', () async {
      final current = relayList([]);
      final relay = LocalRelay([current]);
      await relay.start();
      relays.add(relay);
      final fetcher = Nip65Fetcher(reqs: reqs, relays: [relay.url]);

      final lists = await Future.wait([
        fetcher.fetch(alice),
        fetcher.fetch(alice),
      ]);

      expect([for (final list in lists) list?.id], [current.id, current.id]);
      expect(relay.reqCount, 1);
    });

    test('reuses a lookup that finished less than maxAge ago', () async {
      final current = relayList([]);
      final relay = LocalRelay([current]);
      await relay.start();
      relays.add(relay);
      final fetcher = Nip65Fetcher(reqs: reqs, relays: [relay.url]);

      await fetcher.fetch(alice);

      expect((await fetcher.fetch(alice))?.id, current.id);
      expect(relay.reqCount, 1);
    });

    test('looks up again once maxAge passed', () async {
      final relay = LocalRelay([relayList([])]);
      await relay.start();
      relays.add(relay);
      final fetcher = Nip65Fetcher(
        reqs: reqs,
        relays: [relay.url],
        maxAge: Duration.zero,
      );

      await fetcher.fetch(alice);
      await fetcher.fetch(alice);

      expect(relay.reqCount, 2);
    });

    test('keeps looking up after its last watcher left', () async {
      final current = relayList([]);
      final relay = LocalRelay([current]);
      await relay.start();
      relays.add(relay);
      final fetcher = Nip65Fetcher(
        reqs: reqs,
        relays: [relay.url, await startSilentRelay()],
        timeout: const Duration(milliseconds: 500),
      );

      await fetcher.watch(alice).first;

      expect((await fetcher.fetch(alice))?.id, current.id);
      expect(relay.reqCount, 1);
    });
  });

  group('Nip65Fetcher lookup', () {
    test('tells a missing list from an unanswered lookup', () async {
      Future<EventLookup> lookupOn(List<RelayUrl> urls) => Nip65Fetcher(
        reqs: reqs,
        relays: urls,
        timeout: const Duration(milliseconds: 200),
      ).lookup(alice);
      final current = relayList([]);
      final silent = await startSilentRelay();

      final found = await lookupOn([
        await startRelay([current]),
      ]);
      final missing = await lookupOn([await startRelay([])]);
      final unanswered = await lookupOn([silent]);
      final unasked = await lookupOn([]);

      expect((found as EventFound).event.id, current.id);
      expect(missing, isA<EventNotFound>());
      expect((unanswered as EventUnavailable).reason, contains(silent));
      expect((unasked as EventUnavailable).reason, 'no relay asked');
    });

    group('with a cache and checks', () {
      late MemoryCache cache;
      late MemoryLookupCheckStore checks;

      setUp(() {
        cache = MemoryCache();
        checks = MemoryLookupCheckStore();
      });

      /// A new fetcher each time, as after a restart.
      Nip65Fetcher fetcherOn(List<RelayUrl> urls) => Nip65Fetcher(
        reqs: reqs,
        relays: urls,
        cache: cache,
        checks: checks,
        timeout: const Duration(milliseconds: 200),
      );

      Future<void> checked({required bool found, required Duration ago}) =>
          checks.write(
            LookupCheck(
              pubkey: alice,
              kind: 10002,
              checkedAt: DateTime.now().toUtc().subtract(ago),
              found: found,
            ),
          );

      test('starts on the cached list and caches newer ones', () async {
        final old = relayList([], createdAt: 1000);
        final current = relayList([], createdAt: 2000);
        await cache.save(old);

        final versions = await fetcherOn([
          await startRelay([current]),
        ]).watch(alice).toList();

        expect(
          [for (final version in versions) version.id],
          [old.id, current.id],
        );
        expect((await cache.load(kind: 10002, pubkey: alice))?.id, current.id);
      });

      test('reads a freshly checked list from the cache', () async {
        final relay = await startCountedRelay([relayList([])]);

        await fetcherOn([relay.url]).fetch(alice);

        expect(await fetcherOn([relay.url]).fetch(alice), isNotNull);
        expect(relay.reqCount, 1);
        expect((await checks.read(kind: 10002, pubkey: alice))?.found, isTrue);
      });

      test('a freshly checked missing list needs no relay', () async {
        final relay = await startCountedRelay([]);

        await fetcherOn([relay.url]).lookup(alice);

        expect(
          await fetcherOn([relay.url]).lookup(alice),
          isA<EventNotFound>(),
        );
        expect(relay.reqCount, 1);
      });

      test('asks the relays again once the check is stale', () async {
        final current = relayList([], createdAt: 2000);
        await cache.save(relayList([], createdAt: 1000));
        await checked(found: true, ago: const Duration(hours: 1));
        final relay = await startCountedRelay([current]);

        expect((await fetcherOn([relay.url]).fetch(alice))?.id, current.id);
        expect(relay.reqCount, 1);
      });

      test('a stale list holds while no relay answers', () async {
        final cached = relayList([]);
        await cache.save(cached);
        await checked(found: true, ago: const Duration(hours: 1));

        final lookup = await fetcherOn([
          await startSilentRelay(),
        ]).lookup(alice);

        expect((lookup as EventFound).event.id, cached.id);
      });

      test(
        'a stale missing list stays missing while no relay answers',
        () async {
          await checked(found: false, ago: const Duration(hours: 1));

          expect(
            await fetcherOn([await startSilentRelay()]).lookup(alice),
            isA<EventNotFound>(),
          );
        },
      );

      test(
        'a list never checked is unavailable while no relay answers',
        () async {
          expect(
            await fetcherOn([await startSilentRelay()]).lookup(alice),
            isA<EventUnavailable>(),
          );
          expect(await checks.read(kind: 10002, pubkey: alice), isNull);
        },
      );

      test('asks again for a list found but gone from the cache', () async {
        await checked(found: true, ago: Duration.zero);
        final relay = await startCountedRelay([relayList([])]);

        expect(await fetcherOn([relay.url]).fetch(alice), isNotNull);
        expect(relay.reqCount, 1);
      });

      test('sees a list cached since the check said there was none', () async {
        await checked(found: false, ago: Duration.zero);
        final cached = relayList([]);
        await cache.save(cached);
        final relay = await startCountedRelay([]);

        expect((await fetcherOn([relay.url]).fetch(alice))?.id, cached.id);
        expect(relay.reqCount, 0);
      });

      test('distrusts a check from the future', () async {
        await checked(found: false, ago: const Duration(hours: -1));
        final relay = await startCountedRelay([relayList([])]);

        expect(await fetcherOn([relay.url]).fetch(alice), isNotNull);
        expect(relay.reqCount, 1);
      });

      test('sees a list saved to the cache since the last lookup', () async {
        final relay = await startCountedRelay([relayList([], createdAt: 1000)]);
        final fetcher = fetcherOn([relay.url]);
        await fetcher.fetch(alice);

        final current = relayList([], createdAt: 2000);
        await cache.save(current);

        expect((await fetcher.fetch(alice))?.id, current.id);
        expect(relay.reqCount, 1);
      });
    });
  });

  group('MetadataFetcher', () {
    test('keeps the newest metadata across relays', () async {
      final old = metadata('old', createdAt: 1000);
      final current = metadata('new', createdAt: 2000);
      final fetcher = MetadataFetcher(
        reqs: reqs,
        relays: [
          await startRelay([old]),
          await startRelay([current]),
        ],
      );

      expect((await fetcher.fetch(alice))?.id, current.id);
    });

    Future<Nip65Fetcher> nip65Listing(List<List<String>> tags) async =>
        Nip65Fetcher(
          reqs: reqs,
          relays: [
            await startRelay([relayList(tags)]),
          ],
        );

    test('asks the write relays of the pubkey, not its read relays', () async {
      final onWrite = metadata('write', createdAt: 1000);
      final onRead = metadata('read', createdAt: 2000);
      final writeRelay = await startRelay([onWrite]);
      final readRelay = await startRelay([onRead]);
      final fetcher = MetadataFetcher(
        reqs: reqs,
        relays: [],
        nip65Fetcher: await nip65Listing([
          ['r', writeRelay, 'write'],
          ['r', readRelay, 'read'],
        ]),
      );

      expect((await fetcher.fetch(alice))?.id, onWrite.id);
    });

    test(
      'keeps newer metadata from the write relays than the indexers',
      () async {
        final onIndexer = metadata('old', createdAt: 1000);
        final onWrite = metadata('new', createdAt: 2000);
        final writeRelay = await startRelay([onWrite]);
        final fetcher = MetadataFetcher(
          reqs: reqs,
          relays: [
            await startRelay([onIndexer]),
          ],
          nip65Fetcher: await nip65Listing([
            ['r', writeRelay],
          ]),
        );

        expect((await fetcher.fetch(alice))?.id, onWrite.id);
      },
    );

    test('finds nothing for a pubkey without write relays', () async {
      final readRelay = await startRelay([metadata('read')]);
      final fetcher = MetadataFetcher(
        reqs: reqs,
        relays: [],
        nip65Fetcher: await nip65Listing([
          ['r', readRelay, 'read'],
        ]),
      );

      expect(await fetcher.fetch(alice), isNull);
    });

    test('asks the write relays as soon as a relay list arrives', () async {
      final current = metadata('alice');
      final writeRelay = await startRelay([current]);
      final fetcher = MetadataFetcher(
        reqs: reqs,
        relays: [],
        nip65Fetcher: Nip65Fetcher(
          reqs: reqs,
          relays: [
            await startRelay([
              relayList([
                ['r', writeRelay],
              ]),
            ]),
            await startSilentRelay(),
          ],
          timeout: const Duration(minutes: 1),
        ),
      );

      expect((await fetcher.watch(alice).first).id, current.id);
    }, timeout: const Timeout(Duration(seconds: 5)));

    test('asks a write relay that is also an indexer once', () async {
      final relay = LocalRelay([metadata('alice')]);
      await relay.start();
      relays.add(relay);
      final fetcher = MetadataFetcher(
        reqs: reqs,
        relays: [relay.url],
        nip65Fetcher: await nip65Listing([
          ['r', relay.url],
        ]),
      );

      await fetcher.fetch(alice);

      expect(relay.reqCount, 1);
    });

    test('ignores events that do not match the filter', () async {
      final fetcher = MetadataFetcher(
        reqs: reqs,
        relays: [
          await startRelay([
            metadata('bob', pubkey: bob),
            relayList([
              ['r', 'wss://a.example.com'],
            ]),
          ]),
        ],
      );

      expect(await fetcher.fetch(alice), isNull);
    });
  });

  group('OutboxFetcher lookups', () {
    test('looks up a pubkey watched and looked up at once once', () async {
      final current = metadata('alice');
      final relay = await startCountedRelay([current]);
      final fetcher = MetadataFetcher(reqs: reqs, relays: [relay.url]);

      final (profile, lookup) = await (
        fetcher.fetch(alice),
        fetcher.lookup(alice),
      ).wait;

      expect(profile?.id, current.id);
      expect((lookup as EventFound).event.id, current.id);
      expect(relay.reqCount, 1);
    });

    test('reuses a lookup that finished less than maxAge ago', () async {
      final current = metadata('alice');
      final relay = await startCountedRelay([current]);
      final fetcher = MetadataFetcher(reqs: reqs, relays: [relay.url]);

      await fetcher.fetch(alice);

      expect((await fetcher.fetch(alice))?.id, current.id);
      expect(relay.reqCount, 1);
    });

    test('looks up again once maxAge passed', () async {
      final relay = await startCountedRelay([metadata('alice')]);
      final fetcher = MetadataFetcher(
        reqs: reqs,
        relays: [relay.url],
        maxAge: Duration.zero,
      );

      await fetcher.fetch(alice);
      await fetcher.fetch(alice);

      expect(relay.reqCount, 2);
    });

    test('keeps a check for each d tag of a kind', () async {
      final checks = MemoryLookupCheckStore();
      final relay = await startRelay([
        relayList([
          ['d', 'b'],
        ], kind: 30000),
      ]);
      OutboxFetcher fetcherOf(String dTag) => OutboxFetcher(
        reqs: reqs,
        kind: 30000,
        dTag: dTag,
        relays: [relay],
        checks: checks,
      );

      expect(await fetcherOf('a').lookup(alice), isA<EventNotFound>());
      expect(await fetcherOf('b').lookup(alice), isA<EventFound>());
      expect(
        (await checks.read(kind: 30000, pubkey: alice, dTag: 'a'))?.found,
        isFalse,
      );
      expect(
        (await checks.read(kind: 30000, pubkey: alice, dTag: 'b'))?.found,
        isTrue,
      );
    });
  });

  group('batching', () {
    List<String> pubkeysOf(int count) => [
      for (var i = 0; i < count; i++) i.toRadixString(16).padLeft(64, '0'),
    ];

    test('asks the pubkeys looked up together in one REQ per relay', () async {
      final ofAlice = metadata('alice');
      final ofBob = metadata('bob', pubkey: bob);
      final relay = await startCountedRelay([ofAlice, ofBob]);
      final fetcher = MetadataFetcher(reqs: reqs, relays: [relay.url]);

      final profiles = await Future.wait([
        fetcher.fetch(alice),
        fetcher.fetch(bob),
      ]);

      expect(
        [for (final profile in profiles) profile?.id],
        [ofAlice.id, ofBob.id],
      );
      expect(relay.reqFilters, [
        [
          {
            'kinds': [0],
            'authors': [alice, bob],
            'limit': 2,
          },
        ],
      ]);
    });

    test('asks a write relay shared by pubkeys in one REQ', () async {
      final writeRelay = await startCountedRelay([]);
      final fetcher = MetadataFetcher(
        reqs: reqs,
        relays: [],
        nip65Fetcher: Nip65Fetcher(
          reqs: reqs,
          relays: [
            await startRelay([
              for (final pubkey in [alice, bob])
                relayList([
                  ['r', writeRelay.url],
                ], pubkey: pubkey),
            ]),
          ],
        ),
      );

      final lookups = await Future.wait([
        fetcher.lookup(alice),
        fetcher.lookup(bob),
      ]);

      expect(lookups, everyElement(isA<EventNotFound>()));
      expect(writeRelay.reqAuthors.single, hasLength(2));
    });

    test('puts up to $maxFiltersPerReq filters of $maxAuthorsPerFilter authors '
        'in a REQ', () async {
      final relay = await startCountedRelay([]);
      final fetcher = MetadataFetcher(reqs: reqs, relays: [relay.url]);

      await fetcher.lookupAll(
        pubkeysOf(maxFiltersPerReq * maxAuthorsPerFilter + 1),
      );

      expect(
        relay.reqLotSizes,
        unorderedEquals([
          List.filled(maxFiltersPerReq, maxAuthorsPerFilter),
          [1],
        ]),
      );
    });

    test('asks each lot alone on a relay that refuses the REQ', () async {
      final relay = LocalRelay([], maxFilters: 1);
      await relay.start();
      relays.add(relay);
      final fetcher = MetadataFetcher(reqs: reqs, relays: [relay.url]);

      final lookups = await fetcher.lookupAll(
        pubkeysOf(maxAuthorsPerFilter + 1),
      );

      expect(lookups.values, everyElement(isA<EventNotFound>()));
      expect(relay.reqLotSizes, [
        [maxAuthorsPerFilter, 1],
        [1],
        [maxAuthorsPerFilter - 1],
        [1],
      ]);
    });

    test('asks one pubkey alone on a relay that refuses any REQ', () async {
      final relay = LocalRelay(
        [],
        maxAuthors: 0,
        refusal: 'error: shutting down',
      );
      await relay.start();
      relays.add(relay);
      final fetcher = MetadataFetcher(reqs: reqs, relays: [relay.url]);

      final lookups = await fetcher.lookupAll(
        pubkeysOf(maxAuthorsPerFilter + 1),
      );

      expect(lookups.values, everyElement(isA<EventUnavailable>()));
      expect(relay.reqLotSizes, [
        [maxAuthorsPerFilter, 1],
        [1],
      ]);
    });

    test('asks each pubkey alone on a relay that refuses the REQ', () async {
      final relay = LocalRelay([
        metadata('alice'),
        metadata('bob', pubkey: bob),
      ], maxAuthors: 1);
      await relay.start();
      relays.add(relay);
      final fetcher = MetadataFetcher(reqs: reqs, relays: [relay.url]);

      final lookups = await Future.wait([
        fetcher.lookup(alice),
        fetcher.lookup(bob),
      ]);

      expect(lookups, everyElement(isA<EventFound>()));
      expect(
        [for (final authors in relay.reqAuthors) authors.length],
        [2, 1, 1],
      );
    });

    test('asks each pubkey alone on a relay the REQ is too long for', () async {
      final relay = await startCountedRelay([
        metadata('alice'),
        metadata('bob', pubkey: bob),
      ]);
      relayManager = RelayManager(
        nostrTransportFactory: webSocketTransportFactory(pingInterval: null),
        // a REQ for one pubkey is 145 bytes, for two 212
        messageLengthLimit: (_) => 180,
      );
      reqs = RelayReqs(relayManager: relayManager, eventVerifier: AcceptAll());
      final fetcher = MetadataFetcher(reqs: reqs, relays: [relay.url]);

      final lookups = await Future.wait([
        fetcher.lookup(alice),
        fetcher.lookup(bob),
      ]);

      expect(lookups, everyElement(isA<EventFound>()));
      expect([for (final authors in relay.reqAuthors) authors.length], [1, 1]);
    });

    for (final refusal in [
      'auth-required: we only serve our members',
      'restricted: not allowed',
      'rate-limited: slow down',
      'blocked: go away',
    ]) {
      test('asks no pubkey alone after "$refusal"', () async {
        final relay = LocalRelay(
          [metadata('alice'), metadata('bob', pubkey: bob)],
          maxAuthors: 1,
          refusal: refusal,
        );
        await relay.start();
        relays.add(relay);
        final fetcher = MetadataFetcher(reqs: reqs, relays: [relay.url]);

        final lookups = await Future.wait([
          fetcher.lookup(alice),
          fetcher.lookup(bob),
        ]);

        expect(lookups, everyElement(isA<EventUnavailable>()));
        expect(relay.reqCount, 1);
      });
    }
  });

  group('fetchAll', () {
    const neverEnds = Duration(minutes: 1);

    Map<String, String?> idsOf(Map<String, Nip01Event?> events) =>
        events.map((pubkey, event) => MapEntry(pubkey, event?.id));

    test('sends the REQ once each pubkey asked', () async {
      final ofAlice = relayList([]);
      final ofBob = relayList([], pubkey: bob);
      final relay = await startCountedRelay([ofAlice, ofBob]);
      final fetcher = Nip65Fetcher(
        reqs: reqs,
        relays: [relay.url],
        batchWindow: neverEnds,
      );

      final lists = await fetcher.fetchAll([alice, bob, alice]);

      expect(idsOf(lists), {alice: ofAlice.id, bob: ofBob.id});
      expect(relay.reqAuthors.single, hasLength(2));
    }, timeout: const Timeout(Duration(seconds: 5)));

    test('does not wait for a pubkey the cache answers', () async {
      final cache = MemoryCache();
      final checks = MemoryLookupCheckStore();
      final cached = relayList([]);
      await cache.save(cached);
      await checks.write(
        LookupCheck(
          pubkey: alice,
          kind: 10002,
          checkedAt: DateTime.now().toUtc(),
          found: true,
        ),
      );
      final ofBob = relayList([], pubkey: bob);
      final relay = await startCountedRelay([ofBob]);
      final fetcher = Nip65Fetcher(
        reqs: reqs,
        relays: [relay.url],
        cache: cache,
        checks: checks,
        batchWindow: neverEnds,
      );

      final lists = await fetcher.fetchAll([alice, bob]);

      expect(idsOf(lists), {alice: cached.id, bob: ofBob.id});
      expect(relay.reqAuthors, [
        [bob],
      ]);
    }, timeout: const Timeout(Duration(seconds: 5)));

    test('sends the REQs to the indexers and for the relay lists', () async {
      final ofAlice = metadata('alice');
      final ofBob = metadata('bob', pubkey: bob);
      final indexer = await startCountedRelay([ofAlice, ofBob]);
      final listRelay = await startCountedRelay([]);
      final fetcher = MetadataFetcher(
        reqs: reqs,
        relays: [indexer.url],
        nip65Fetcher: Nip65Fetcher(
          reqs: reqs,
          relays: [listRelay.url],
          batchWindow: neverEnds,
        ),
        batchWindow: neverEnds,
      );

      final profiles = await fetcher.fetchAll([alice, bob]);

      expect(idsOf(profiles), {alice: ofAlice.id, bob: ofBob.id});
      expect(indexer.reqAuthors.single, hasLength(2));
      expect(listRelay.reqAuthors.single, hasLength(2));
    }, timeout: const Timeout(Duration(seconds: 5)));
  });

  test('dmRelaysOf keeps the relay tags, each once, in order', () {
    final list = relayList([
      ['relay', 'wss://b.example.com/'],
      ['r', 'wss://r.example.com'],
      ['relay', 'wss://a.example.com'],
      ['relay', 'wss://B.example.com'],
    ], kind: 10050);

    expect(dmRelaysOf(list), ['wss://b.example.com', 'wss://a.example.com']);
  });

  group('DmRelaysFetcher', () {
    Nip01Event dmRelayList(String relay, {int createdAt = 1000}) => relayList(
      [
        ['relay', relay],
      ],
      kind: 10050,
      createdAt: createdAt,
    );

    test('keeps the newest list across write relays and indexers', () async {
      final onIndexer = dmRelayList('wss://old.example.com', createdAt: 1000);
      final onWrite = dmRelayList('wss://new.example.com', createdAt: 2000);
      final writeRelay = await startRelay([onWrite]);
      final fetcher = DmRelaysFetcher(
        reqs: reqs,
        relays: [
          await startRelay([onIndexer]),
        ],
        nip65Fetcher: Nip65Fetcher(
          reqs: reqs,
          relays: [
            await startRelay([
              relayList([
                ['r', writeRelay],
              ]),
            ]),
          ],
        ),
      );

      final list = await fetcher.fetch(alice);

      expect(list?.id, onWrite.id);
      expect(dmRelaysOf(list!), ['wss://new.example.com']);
    });

    test('ignores events that do not match the filter', () async {
      final fetcher = DmRelaysFetcher(
        reqs: reqs,
        relays: [
          await startRelay([
            relayList(
              [
                ['relay', 'wss://bob.example.com'],
              ],
              kind: 10050,
              pubkey: bob,
            ),
            metadata('alice'),
            relayList([
              ['relay', 'wss://a.example.com'],
            ]),
          ]),
        ],
      );

      expect(await fetcher.fetch(alice), isNull);
    });

    test('tells a missing list from an unanswered lookup', () async {
      const timeout = Duration(milliseconds: 200);
      Future<EventLookup> lookupOn(RelayUrl url) => DmRelaysFetcher(
        reqs: reqs,
        relays: [url],
        nip65Fetcher: Nip65Fetcher(reqs: reqs, relays: [url], timeout: timeout),
        timeout: timeout,
      ).lookup(alice);

      expect(await lookupOn(await startRelay([])), isA<EventNotFound>());
      expect(await lookupOn(await startSilentRelay()), isA<EventUnavailable>());
    });

    test('is unavailable while no relay answers for the relay list', () async {
      const timeout = Duration(milliseconds: 200);
      final checks = MemoryLookupCheckStore();

      final lookup = await DmRelaysFetcher(
        reqs: reqs,
        relays: [await startRelay([])],
        nip65Fetcher: Nip65Fetcher(
          reqs: reqs,
          relays: [await startSilentRelay()],
          timeout: timeout,
        ),
        checks: checks,
        timeout: timeout,
      ).lookup(alice);

      expect((lookup as EventUnavailable).reason, contains('relay list'));
      expect(await checks.read(kind: 10050, pubkey: alice), isNull);
    });

    test('reads a freshly checked list from the cache', () async {
      final cache = MemoryCache();
      final checks = MemoryLookupCheckStore();
      final relay = await startCountedRelay([
        dmRelayList('wss://dm.example.com'),
      ]);
      DmRelaysFetcher fetcher() => DmRelaysFetcher(
        reqs: reqs,
        relays: [relay.url],
        cache: cache,
        checks: checks,
      );

      await fetcher().fetch(alice);
      final list = await fetcher().fetch(alice);

      expect(dmRelaysOf(list!), ['wss://dm.example.com']);
      expect(relay.reqCount, 1);
    });
  });

  test(
    'blossomServersOf keeps the http(s) server tags, each once, in order',
    () {
      final list = relayList([
        ['server', 'https://B.example.com/'],
        ['r', 'https://r.example.com'],
        ['server', 'wss://relay.example.com'],
        ['server', 'not a url'],
        ['server', 'http://a.example.com:80/media/'],
        ['server', ' https://b.example.com '],
      ], kind: 10063);

      expect(blossomServersOf(list), [
        'https://b.example.com',
        'http://a.example.com/media',
      ]);
    },
  );

  group('PrivateRelaysFetcher', () {
    NostrSigner? ownerOnly(String pubkey) =>
        pubkey == owner.publicKey ? owner : null;

    test('decrypts the relay tags of the list, each once', () async {
      final list = await privateRelayList([
        ['relay', 'wss://private.example.com/'],
        ['relay', 'wss://Private.example.com'],
        ['r', 'wss://other.example.com'],
        ['relay', 'wss://drafts.example.com'],
      ]);
      final fetcher = PrivateRelaysFetcher(
        reqs: reqs,
        relays: [
          await startRelay([list]),
        ],
        signerOf: ownerOnly,
      );

      final found = await fetcher.fetch(owner.publicKey);

      expect(found?.id, list.id);
      expect(await fetcher.relaysOf(found!), [
        'wss://private.example.com',
        'wss://drafts.example.com',
      ]);
    });

    test('throws without a signer that decrypts the list', () async {
      final list = await privateRelayList([
        ['relay', 'wss://private.example.com'],
      ]);
      Future<List<RelayUrl>> relaysWith(NostrSigner? signer) =>
          PrivateRelaysFetcher(
            reqs: reqs,
            signerOf: (_) => signer,
          ).relaysOf(list);
      final fails = throwsA(isA<PrivateRelaysDecryptionException>());

      await expectLater(relaysWith(null), fails);
      await expectLater(
        relaysWith(Bip340Signer.readOnly(owner.publicKey)),
        fails,
      );
      await expectLater(relaysWith(Bip340Signer('2' * 64)), fails);
    });

    test('reads an empty content as no relay, without a signer', () async {
      final list = Nip01Event(
        pubkey: owner.publicKey,
        kind: 10013,
        tags: [],
        content: '',
        createdAt: 1000,
      ).copyWith(sig: 'f' * 128);

      final relays = await PrivateRelaysFetcher(
        reqs: reqs,
        signerOf: (_) => null,
      ).relaysOf(list);

      expect(relays, isEmpty);
    });

    test('privateRelaysOf finds none in content not a list of tags', () {
      expect(privateRelaysOf('not json'), isEmpty);
      expect(privateRelaysOf('{"relay": "wss://a.example.com"}'), isEmpty);
      expect(privateRelaysOf('[["relay"], ["relay", 1], "relay"]'), isEmpty);
    });
  });

  group('BlossomServersFetcher', () {
    Nip01Event serverList(String server, {int createdAt = 1000}) => relayList(
      [
        ['server', server],
      ],
      kind: 10063,
      createdAt: createdAt,
    );

    test('keeps the newest list across write relays and indexers', () async {
      final onIndexer = serverList('https://old.example.com', createdAt: 1000);
      final onWrite = serverList('https://new.example.com', createdAt: 2000);
      final writeRelay = await startRelay([onWrite]);
      final fetcher = BlossomServersFetcher(
        reqs: reqs,
        relays: [
          await startRelay([onIndexer]),
        ],
        nip65Fetcher: Nip65Fetcher(
          reqs: reqs,
          relays: [
            await startRelay([
              relayList([
                ['r', writeRelay],
              ]),
            ]),
          ],
        ),
      );

      final list = await fetcher.fetch(alice);

      expect(list?.id, onWrite.id);
      expect(blossomServersOf(list!), ['https://new.example.com']);
    });

    test('ignores events that do not match the filter', () async {
      final fetcher = BlossomServersFetcher(
        reqs: reqs,
        relays: [
          await startRelay([
            relayList(
              [
                ['server', 'https://bob.example.com'],
              ],
              kind: 10063,
              pubkey: bob,
            ),
            relayList([
              ['server', 'https://a.example.com'],
            ], kind: 10050),
          ]),
        ],
      );

      expect(await fetcher.fetch(alice), isNull);
    });
  });

  group('HomeRelayListFetcher', () {
    Nip01Event homeRelayList(String relay, {int createdAt = 1000}) => relayList(
      [
        ['d', 'home-relays'],
        ['relay', relay],
      ],
      kind: 36205,
      createdAt: createdAt,
    );

    test('keeps the newest list across write relays and indexers', () async {
      final onIndexer = homeRelayList('wss://old.example.com', createdAt: 1000);
      final onWrite = homeRelayList('wss://new.example.com', createdAt: 2000);
      final writeRelay = await startRelay([onWrite]);
      final fetcher = HomeRelayListFetcher(
        reqs: reqs,
        relays: [
          await startRelay([onIndexer]),
        ],
        nip65Fetcher: Nip65Fetcher(
          reqs: reqs,
          relays: [
            await startRelay([
              relayList([
                ['r', writeRelay],
              ]),
            ]),
          ],
        ),
      );

      final list = await fetcher.fetch(alice);

      expect(list?.id, onWrite.id);
      expect(HomeRelayList.fromEvent(list!).candidates, [
        'wss://new.example.com',
      ]);
    });

    test('ignores events that do not match the filter', () async {
      final fetcher = HomeRelayListFetcher(
        reqs: reqs,
        relays: [
          await startRelay([
            relayList(
              [
                ['d', 'home-relays'],
                ['relay', 'wss://bob.example.com'],
              ],
              kind: 36205,
              pubkey: bob,
            ),
            relayList([
              ['d', 'other'],
              ['relay', 'wss://other.example.com'],
            ], kind: 36205),
            relayList([
              ['relay', 'wss://a.example.com'],
            ], kind: 10050),
          ]),
        ],
      );

      expect(await fetcher.fetch(alice), isNull);
    });
  });

  group('fetcherUrlListFn', () {
    UrlListFn listsOn(
      RelayUrl url, {
      Duration timeout = const Duration(seconds: 5),
      NostrSigner? Function(String pubkey)? signerOf,
    }) {
      final nip65 = Nip65Fetcher(reqs: reqs, relays: [url], timeout: timeout);
      return fetcherUrlListFn(
        nip65: nip65,
        dmRelays: DmRelaysFetcher(
          reqs: reqs,
          relays: [url],
          nip65Fetcher: nip65,
          timeout: timeout,
        ),
        blossomServers: BlossomServersFetcher(
          reqs: reqs,
          relays: [url],
          nip65Fetcher: nip65,
          timeout: timeout,
        ),
        privateRelays: signerOf == null
            ? null
            : PrivateRelaysFetcher(
                reqs: reqs,
                relays: [url],
                nip65Fetcher: nip65,
                timeout: timeout,
                signerOf: signerOf,
              ),
      );
    }

    test('reads each list kind', () async {
      // the write relays of alice do not exist, bob has none to ask
      final lists = listsOn(
        await startRelay([
          relayList([
            ['r', 'wss://both.example.com'],
            ['r', 'wss://read.example.com', 'read'],
            ['r', 'wss://write.example.com', 'write'],
          ]),
          relayList(
            [
              ['relay', 'wss://dm.example.com'],
            ],
            kind: 10050,
            pubkey: bob,
          ),
          relayList(
            [
              ['server', 'https://cdn.example.com'],
            ],
            kind: 10063,
            pubkey: bob,
          ),
        ]),
      );
      Future<List<String>> urlsOf(String pubkey, UrlListKind kind) async =>
          (await lists(pubkey, kind) as UrlListFound).urls;

      expect(await urlsOf(alice, UrlListKind.outbox), [
        'wss://both.example.com',
        'wss://write.example.com',
      ]);
      expect(await urlsOf(alice, UrlListKind.inbox), [
        'wss://both.example.com',
        'wss://read.example.com',
      ]);
      expect(await urlsOf(alice, UrlListKind.nip65), [
        'wss://both.example.com',
        'wss://read.example.com',
        'wss://write.example.com',
      ]);
      expect(await urlsOf(bob, UrlListKind.dm), ['wss://dm.example.com']);
      expect(await urlsOf(bob, UrlListKind.blossom), [
        'https://cdn.example.com',
      ]);
    });

    test('falls back past a missing list, not an unanswered one', () async {
      const set = UrlSet.fallback([
        UrlSet.dm(bob),
        UrlSet.explicit(['wss://default.example.com']),
      ]);

      final answered = await resolveUrlSet(set, listsOn(await startRelay([])));
      final unanswered = await resolveUrlSet(
        set,
        listsOn(
          await startSilentRelay(),
          timeout: const Duration(milliseconds: 200),
        ),
      );

      expect((answered as UrlsResolved).urls, ['wss://default.example.com']);
      expect(unanswered, isA<UrlsUnavailable>());
    });

    test('decrypts a private relay list with its owner signer', () async {
      final list = await privateRelayList([
        ['relay', 'wss://private.example.com'],
      ]);
      final lists = listsOn(await startRelay([list]), signerOf: (_) => owner);

      expect(
        await lists(owner.publicKey, UrlListKind.private),
        const UrlListLookup.found(['wss://private.example.com']),
      );
    });

    test('is unavailable for a private list no signer decrypts', () async {
      final list = await privateRelayList([
        ['relay', 'wss://private.example.com'],
      ]);
      final lists = listsOn(await startRelay([list]), signerOf: (_) => null);

      final lookup = await lists(owner.publicKey, UrlListKind.private);

      expect((lookup as UrlListUnavailable).reason, contains('no signer'));
    });

    test('rejects Blossom server lists without blossomServers', () async {
      final url = await startRelay([]);
      final nip65 = Nip65Fetcher(reqs: reqs, relays: [url]);
      final lists = fetcherUrlListFn(
        nip65: nip65,
        dmRelays: DmRelaysFetcher(
          reqs: reqs,
          relays: [url],
          nip65Fetcher: nip65,
        ),
      );

      expect(lists(alice, UrlListKind.blossom), throwsUnsupportedError);
      expect(
        await lists(alice, UrlListKind.dm),
        const UrlListLookup.notFound(),
      );
    });

    test('rejects private relay lists without privateRelays', () async {
      final lists = listsOn(await startRelay([]));

      expect(lists(alice, UrlListKind.private), throwsUnsupportedError);
    });

    test('requires the fetchers to find write relays with nip65', () {
      final nip65 = Nip65Fetcher(reqs: reqs);

      expect(
        () => fetcherUrlListFn(
          nip65: nip65,
          dmRelays: DmRelaysFetcher(reqs: reqs),
          blossomServers: BlossomServersFetcher(
            reqs: reqs,
            nip65Fetcher: nip65,
          ),
        ),
        throwsArgumentError,
      );
      expect(
        () => fetcherUrlListFn(
          nip65: nip65,
          dmRelays: DmRelaysFetcher(reqs: reqs, nip65Fetcher: nip65),
          blossomServers: BlossomServersFetcher(
            reqs: reqs,
            nip65Fetcher: nip65,
          ),
          privateRelays: PrivateRelaysFetcher(
            reqs: reqs,
            signerOf: (_) => owner,
          ),
        ),
        throwsArgumentError,
      );
    });
  });

  group('fetcherUrlListWatchFn', () {
    const timeout = Duration(milliseconds: 500);

    UrlListWatchFn watchesOn({
      required List<RelayUrl> nip65Relays,
      required List<RelayUrl> relays,
      ReplaceableEventCache? cache,
      LookupCheckStore? checks,
      NostrSigner? Function(String pubkey)? signerOf,
    }) {
      final nip65 = Nip65Fetcher(
        reqs: reqs,
        relays: nip65Relays,
        timeout: timeout,
        cache: cache,
        checks: checks,
      );
      return fetcherUrlListWatchFn(
        nip65: nip65,
        dmRelays: DmRelaysFetcher(
          reqs: reqs,
          relays: relays,
          nip65Fetcher: nip65,
          timeout: timeout,
        ),
        blossomServers: BlossomServersFetcher(
          reqs: reqs,
          relays: relays,
          nip65Fetcher: nip65,
          timeout: timeout,
        ),
        privateRelays: signerOf == null
            ? null
            : PrivateRelaysFetcher(
                reqs: reqs,
                relays: relays,
                nip65Fetcher: nip65,
                timeout: timeout,
                signerOf: signerOf,
              ),
      );
    }

    test('reads each list kind', () async {
      final url = await startRelay([
        relayList([
          ['r', 'wss://both.example.com'],
          ['r', 'wss://read.example.com', 'read'],
          ['r', 'wss://write.example.com', 'write'],
        ]),
        relayList(
          [
            ['relay', 'wss://dm.example.com'],
          ],
          kind: 10050,
          pubkey: bob,
        ),
        relayList(
          [
            ['server', 'https://cdn.example.com'],
          ],
          kind: 10063,
          pubkey: bob,
        ),
      ]);
      final snapshot = await watchUrlSet(
        const UrlSet.union([
          UrlSet.outbox(alice),
          UrlSet.inbox(alice),
          UrlSet.nip65(alice),
          UrlSet.dm(bob),
          UrlSet.blossom(bob),
        ]),
        watchesOn(nip65Relays: [url], relays: [url]),
      ).last;

      expect(snapshot.done, isTrue);
      expect(snapshot.unavailable, isEmpty);
      expect(snapshot.urls, [
        'wss://both.example.com',
        'wss://write.example.com',
        'wss://both.example.com',
        'wss://read.example.com',
        'wss://both.example.com',
        'wss://read.example.com',
        'wss://write.example.com',
        'wss://dm.example.com',
        'https://cdn.example.com',
      ]);
    });

    test('gives a DM list before its relay list lookup ends', () async {
      final watch = watchesOn(
        nip65Relays: [await startSilentRelay()],
        relays: [
          await startRelay([
            relayList(
              [
                ['relay', 'wss://dm.example.com'],
              ],
              kind: 10050,
              pubkey: bob,
            ),
          ]),
        ],
      );

      final snapshots = await watchUrlSet(const UrlSet.dm(bob), watch).toList();

      final found = snapshots.firstWhere((s) => s.urls.isNotEmpty);
      expect(found.urls, ['wss://dm.example.com']);
      expect(found.done, isFalse);
      expect(
        snapshots.last.resolution,
        const UrlsResolved(['wss://dm.example.com']),
      );
    });

    test('gives each version of a list, the cached one first', () async {
      final cache = MemoryCache();
      await cache.save(
        relayList([
          ['r', 'wss://old.example.com'],
        ]),
      );
      final watch = watchesOn(
        nip65Relays: [
          await startRelay([
            relayList([
              ['r', 'wss://new.example.com'],
            ], createdAt: 2000),
          ]),
        ],
        relays: [],
        cache: cache,
      );

      final lookups = await watch(alice, UrlListKind.outbox).toList();

      expect(
        [for (final lookup in lookups) (lookup as UrlListFound).urls],
        [
          ['wss://old.example.com'],
          ['wss://new.example.com'],
        ],
      );
    });

    test('tells a missing list from an unanswered one', () async {
      Future<List<UrlListLookup>> lookupsOn(RelayUrl url) => watchesOn(
        nip65Relays: [url],
        relays: [],
      )(alice, UrlListKind.outbox).toList();

      expect(await lookupsOn(await startRelay([])), [isA<UrlListNotFound>()]);
      expect(await lookupsOn(await startSilentRelay()), [
        isA<UrlListUnavailable>(),
      ]);
    });

    test('asks once for a list that ended unavailable, with checks', () async {
      final relay = LocalRelay([], maxFilters: 0);
      await relay.start();
      relays.add(relay);
      final watch = watchesOn(
        nip65Relays: [relay.url],
        relays: [],
        checks: MemoryLookupCheckStore(),
      );

      final lookups = await watch(alice, UrlListKind.outbox).toList();

      expect(lookups, [isA<UrlListUnavailable>()]);
      expect(relay.reqCount, 1);
    });

    test('gives a private relay list once decrypted', () async {
      final url = await startRelay([
        await privateRelayList([
          ['relay', 'wss://private.example.com'],
        ]),
      ]);
      final watch = watchesOn(
        nip65Relays: [url],
        relays: [url],
        signerOf: (_) => owner,
      );

      expect(await watch(owner.publicKey, UrlListKind.private).toList(), [
        const UrlListLookup.found(['wss://private.example.com']),
      ]);
    });

    test('is unavailable for a private list no signer decrypts', () async {
      final url = await startRelay([
        await privateRelayList([
          ['relay', 'wss://private.example.com'],
        ]),
      ]);
      final watch = watchesOn(
        nip65Relays: [url],
        relays: [url],
        signerOf: (_) => null,
      );

      final lookups = await watch(
        owner.publicKey,
        UrlListKind.private,
      ).toList();

      expect(lookups, [isA<UrlListUnavailable>()]);
      expect(
        (lookups.single as UrlListUnavailable).reason,
        contains('no signer'),
      );
    });

    test('rejects Blossom server lists without blossomServers', () {
      final nip65 = Nip65Fetcher(reqs: reqs);
      final watch = fetcherUrlListWatchFn(
        nip65: nip65,
        dmRelays: DmRelaysFetcher(reqs: reqs, nip65Fetcher: nip65),
      );

      expect(watch(alice, UrlListKind.blossom), emitsError(isUnsupportedError));
    });

    test('rejects private relay lists without privateRelays', () async {
      final watch = watchesOn(nip65Relays: [], relays: []);

      expect(watch(alice, UrlListKind.private), emitsError(isUnsupportedError));
    });

    test('requires the fetchers to find write relays with nip65', () {
      final nip65 = Nip65Fetcher(reqs: reqs);

      expect(
        () => fetcherUrlListWatchFn(
          nip65: nip65,
          dmRelays: DmRelaysFetcher(reqs: reqs),
          blossomServers: BlossomServersFetcher(
            reqs: reqs,
            nip65Fetcher: nip65,
          ),
        ),
        throwsArgumentError,
      );
    });
  });

  group('EventFetcher', () {
    Nip01Event note(String content, {int kind = 1, String pubkey = alice}) =>
        Nip01Event(
          pubkey: pubkey,
          kind: kind,
          tags: [],
          content: content,
          createdAt: 1000,
        ).copyWith(sig: 'f' * 128);

    /// The lists the fetches watch, answered by hand, by `kind|pubkey`.
    final lists = <String, StreamController<UrlListLookup>>{};
    tearDown(lists.clear);

    EventFetcher fetcher({Duration timeout = const Duration(seconds: 5)}) =>
        EventFetcher(
          reqs: reqs,
          urlLists: (pubkey, kind) =>
              (lists['${kind.name}|$pubkey'] = StreamController()).stream,
          timeout: timeout,
        );

    List<String> contents(List<Nip01Event> events) => [
      for (final event in events) event.content,
    ];

    test('fetches the events matching the filter, each once', () async {
      final a = await startRelay([
        note('kept'),
        note('other kind', kind: 7),
        note('by bob', pubkey: bob),
      ]);
      final b = await startRelay([note('kept')]);

      final fetch = fetcher().fetch(
        Filter(kinds: [1], authors: [alice]),
        from: UrlSet.explicit([a, b]),
      );
      final streamed = fetch.events.toList();
      final result = await fetch.done;

      expect(contents(await streamed), ['kept']);
      expect(contents(result.events), ['kept']);
      expect(result.outcomes.keys, unorderedEquals([a, b]));
      expect(result.complete, isTrue);
    });

    test('asks a relay as soon as a list names it', () async {
      final url = await startRelay([note('hello')]);
      final fetch = fetcher().fetch(
        Filter(kinds: [1]),
        from: const UrlSet.outbox(alice),
      );
      final first = Completer<Nip01Event>();
      fetch.events.listen((event) {
        if (!first.isCompleted) first.complete(event);
      });
      var ended = false;
      unawaited(fetch.done.then((_) => ended = true));

      lists['outbox|$alice']!.add(UrlListLookup.found([url]));

      expect((await first.future).content, 'hello');
      expect(ended, isFalse);
      await lists['outbox|$alice']!.close();
      expect((await fetch.done).complete, isTrue);
    });

    test('gives each relay its own timeout, from when it is asked', () async {
      const timeout = Duration(milliseconds: 300);
      final url = await startRelay([note('late')]);
      final fetch = fetcher(timeout: timeout).fetch(
        Filter(kinds: [1]),
        from: UrlSet.fallback([
          const UrlSet.outbox(alice),
          UrlSet.explicit([url]),
        ]),
      );

      await Future<void>.delayed(timeout * 2);
      lists['outbox|$alice']!.add(const UrlListLookup.notFound());
      final result = await fetch.done;

      expect(contents(result.events), ['late']);
      expect(result.complete, isTrue);
    });

    test('is not complete while a list is unavailable', () async {
      final url = await startRelay([note('hello')]);
      final fetch = fetcher().fetch(
        Filter(kinds: [1]),
        from: UrlSet.union([
          const UrlSet.outbox(alice),
          UrlSet.explicit([url]),
        ]),
      );

      lists['outbox|$alice']!.add(const UrlListLookup.unavailable('offline'));
      final result = await fetch.done;

      expect(contents(result.events), ['hello']);
      expect(result.unavailable, [
        const UnavailableUrlList(alice, UrlListKind.outbox, 'offline'),
      ]);
      expect(result.complete, isFalse);
    });

    test('is not complete when a relay does not answer', () async {
      final silent = await startSilentRelay();
      final result = await fetcher(
        timeout: const Duration(milliseconds: 200),
      ).fetch(Filter(kinds: [1]), from: UrlSet.explicit([silent])).done;

      expect(result.outcomes[silent]?.status, RelayRequestStatus.timedOut);
      expect(result.complete, isFalse);
    });

    test('cancelling its events closes its REQs', () async {
      final received = <List<Object?>>[];
      final fetch = fetcher().fetch(
        Filter(kinds: [1]),
        from: UrlSet.explicit([await startSilentRelay(received: received)]),
      );
      final subscription = fetch.events.listen(null);
      await Future<void>.delayed(const Duration(milliseconds: 100));

      await subscription.cancel();
      final result = await fetch.done.timeout(const Duration(seconds: 1));
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(result.complete, isFalse);
      List<Object?> idsOf(String type) => [
        for (final message in received)
          if (message.first == type) message[1],
      ];
      expect(idsOf('REQ'), isNotEmpty);
      expect(idsOf('CLOSE'), idsOf('REQ'));
    });

    test('skips the urls that are not relays', () async {
      final url = await startRelay([]);
      final result = await fetcher()
          .fetch(
            Filter(kinds: [1]),
            from: UrlSet.explicit(['https://cdn.example.com', url]),
          )
          .done;

      expect(result.outcomes.keys, [url]);
      expect(result.complete, isTrue);
    });

    test('rejects Blossom servers', () {
      expect(
        () => fetcher().fetch(
          Filter(kinds: [1]),
          from: const UrlSet.blossom(alice),
        ),
        throwsArgumentError,
      );
    });

    test('ends with the error of a list', () async {
      final fetch = fetcher().fetch(
        Filter(kinds: [1]),
        from: const UrlSet.outbox(alice),
      );
      final streamed = fetch.events.toList();

      lists['outbox|$alice']!.addError(StateError('broken'));

      await expectLater(fetch.done, throwsStateError);
      await expectLater(streamed, throwsStateError);
    });

    test('gives a late listener the events that came before it', () async {
      final url = await startRelay([note('early')]);
      final fetch = fetcher().fetch(
        Filter(kinds: [1]),
        from: UrlSet.explicit([url]),
      );

      final result = await fetch.done;

      expect(contents(result.events), ['early']);
      expect(contents(await fetch.events.toList()), ['early']);
    });

    test('gives a late listener the error of a list', () async {
      final fetch = fetcher().fetch(
        Filter(kinds: [1]),
        from: const UrlSet.outbox(alice),
      );

      lists['outbox|$alice']!.addError(StateError('broken'));

      await expectLater(fetch.done, throwsStateError);
      await expectLater(fetch.events.toList(), throwsStateError);
    });

    test('fetches from the write relays the fetchers find', () async {
      final outbox = await startRelay([note('on her outbox')]);
      final indexer = await startRelay([
        relayList([
          ['r', outbox],
        ]),
      ]);
      final nip65 = Nip65Fetcher(reqs: reqs, relays: [indexer]);
      final fetcher = EventFetcher(
        reqs: reqs,
        urlLists: fetcherUrlListWatchFn(
          nip65: nip65,
          dmRelays: DmRelaysFetcher(reqs: reqs, nip65Fetcher: nip65),
          blossomServers: BlossomServersFetcher(
            reqs: reqs,
            nip65Fetcher: nip65,
          ),
        ),
      );

      final result = await fetcher
          .fetch(
            Filter(kinds: [1], authors: [alice]),
            from: const UrlSet.outbox(alice),
          )
          .done;

      expect(contents(result.events), ['on her outbox']);
      expect(result.outcomes.keys, [outbox]);
      expect(result.complete, isTrue);
    });
  });
}
