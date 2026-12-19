import 'dart:async';

import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_core/protocol.dart';
import 'package:dostr_core/src/relay_manager_parts.dart';
import 'package:dostr_core/src/reqs/request_state.dart';
import 'package:test/test.dart';

class _Transport implements NostrTransport {
  final String url;
  bool open = true;
  bool closed = false;
  int closes = 0;
  Completer<void>? closeGate;
  final controller = StreamController<dynamic>.broadcast();
  final sent = <dynamic>[];
  _Transport(this.url);
  @override
  Future<void> ready = Future.value();
  @override
  bool get isOpen => open && !closed;
  @override
  Future<void> close() async {
    closes++;
    closed = true;
    await closeGate?.future;
  }

  /// The socket ends on the relay side.
  void drop() {
    open = false;
    controller.close();
  }

  @override
  StreamSubscription listen(
    void Function(dynamic) onData, {
    Function? onError,
    Function()? onDone,
  }) => controller.stream.listen(onData, onError: onError, onDone: onDone);
  @override
  void send(dynamic data) => sent.add(data);
  @override
  int? get closeCode => null;
  @override
  String? get closeReason => null;
}

class _Factory {
  final created = <_Transport>[];
  bool openNext = true;
  Completer<void>? readyGate;

  /// handed out again instead of a new transport, the way a factory that
  /// keeps its sockets does
  _Transport? reuse;
  int calls = 0;
  NostrTransport call(String url) {
    calls++;
    // bounded, so a retry loop fails the test instead of starving it
    final reused = reuse;
    if (reused != null && calls < 20) return reused;
    expect(
      created.where((t) => t.url == url).every((t) => t.closed),
      isTrue,
      reason: 'retire the old transport before its replacement',
    );
    final transport = _Transport(url)..open = openNext;
    if (readyGate != null) transport.ready = readyGate!.future;
    created.add(transport);
    return transport;
  }
}

/// Runs [body], and returns every timer started from there.
List<Timer> _timersOf(void Function() body) {
  final timers = <Timer>[];
  runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createTimer: (_, parent, zone, duration, callback) {
        final timer = parent.createTimer(zone, duration, callback);
        timers.add(timer);
        return timer;
      },
    ),
  );
  return timers;
}

void main() {
  const url = 'wss://relay.example';
  final key = RelayConnectionKey.anonymous(RelayUrl.parse(url));
  late RelayManagerParts parts;
  late _Factory factory;
  late RelayManager manager;
  late RequestState subscription;
  Future<bool> connect([String relayUrl = url]) async =>
      (await manager.connectRelay(
        RelayUrl.parse(relayUrl),
        connectTimeout: const Duration(seconds: 1),
      )).connected;
  int replays(_Transport transport) => transport.sent
      .where((data) => (data as String).startsWith('["REQ","live"'))
      .length;
  int allReplays() => factory.created.map(replays).fold(0, (a, b) => a + b);
  RelayRequestStatus status() => subscription.relayOutcomes[url]!.status;
  void start({bool allowReconnect = true}) {
    manager = RelayManager(
      nostrTransportFactory: factory.call,
      allowReconnect: allowReconnect,
    );
    parts = relayManagerParts(manager);
    subscription = RequestState('live', closeOnEose: false);
    subscription.addRequest(key, [
      Filter(kinds: [1]),
    ]).markOnItsWay();
    subscription.received.listen((_) {});
    parts.requests.inFlight[subscription.id] = subscription;
  }

  setUp(() {
    factory = _Factory();
    start();
  });
  tearDown(() async {
    await subscription.close();
    await manager.dispose();
    for (final transport in factory.created) {
      await transport.close();
      if (!transport.controller.isClosed) await transport.controller.close();
    }
  });

  test('replacement retires the old transport', () async {
    expect(await connect(), isTrue);
    final old = factory.created.single..open = false;
    expect(await connect(), isTrue);
    expect(old.closed, isTrue);
    expect(factory.created.where((t) => t.isOpen).length, 1);
    expect(parts.connections.relays.length, 1);
    await manager.closeAllConnections();
    expect(factory.created.where((t) => t.isOpen), isEmpty);
    expect(parts.connections.relays, isEmpty);
  });

  test(
    'concurrent replacement waits for one old close and creates one transport',
    () async {
      await connect();
      final old = factory.created.single..open = false;
      old.closeGate = Completer<void>();
      final first = connect();
      final second = connect();
      await pumpEventQueue();
      expect(factory.created.length, 1);
      expect(old.closes, 1);
      old.closeGate!.complete();
      expect(await Future.wait([first, second]), [true, true]);
      expect(factory.created.length, 2);
    },
  );

  test(
    'removal during retirement never creates an untracked replacement',
    () async {
      await connect();
      final old = factory.created.single..open = false;
      old.closeGate = Completer<void>();
      final replacing = connect();
      await pumpEventQueue();
      await manager.closeConnection(key);
      old.closeGate!.complete();
      expect(await replacing, isFalse);
      expect(factory.created.length, 1);
      expect(parts.connections.relays, isEmpty);
    },
  );

  test(
    'a retired transport ending late leaves the current one alone',
    () async {
      await connect();
      final old = factory.created.single..open = false;
      await connect();
      final current = parts.connections.relays[key]!;
      current.slots.wrote('live-request');
      old.controller.addError(StateError('late error'));
      old.drop();
      await pumpEventQueue();
      expect(current.slots.written, {'live-request'});
      expect(current.relayTransport, same(factory.created.last));
      expect(factory.created, hasLength(2));
      expect(allReplays(), 0);
    },
  );

  test(
    'close during pending handshake prevents late connect success',
    () async {
      factory.openNext = false;
      factory.readyGate = Completer<void>();
      final connecting = connect();
      await pumpEventQueue();
      final transport = factory.created.single;
      await manager.closeAllConnections();
      transport.open = true;
      factory.readyGate!.complete();
      expect(await connecting.timeout(const Duration(seconds: 2)), isFalse);
      expect(parts.connections.relays, isEmpty);
      expect(transport.closed, isTrue);
      await pumpEventQueue();
      expect(allReplays(), 0);
    },
  );

  test('a dropped socket is replaced and its subscriptions replayed', () async {
    await connect();

    factory.created.single.drop();
    await pumpEventQueue();

    expect(factory.created, hasLength(2));
    expect(factory.created.first.closed, isTrue);
    expect(replays(factory.created.last), 1);
    expect(manager.connectivities[key]?.isConnected ?? false, isTrue);
  });

  test('a socket ending with an error is replaced too', () async {
    await connect();

    factory.created.single.controller.addError(StateError('socket blew up'));
    await pumpEventQueue();

    expect(factory.created, hasLength(2));
    expect(replays(factory.created.last), 1);
  });

  test(
    'a dropped socket that cannot reconnect yet is retried after a wait',
    () async {
      await connect();
      factory.openNext = false;

      factory.created.single.drop();
      await pumpEventQueue();

      expect(factory.created, hasLength(2));
      expect(manager.connectivities[key]?.isConnected ?? false, isFalse);
      expect(status(), RelayRequestStatus.pending);

      factory.openNext = true;
      await Future<void>.delayed(const Duration(milliseconds: 700));

      expect(factory.created, hasLength(3));
      expect(manager.connectivities[key]?.isConnected ?? false, isTrue);
      expect(replays(factory.created.last), 1);
    },
  );

  test('a refused connect is tried again until connectTimeout', () async {
    factory.openNext = false;
    final connecting = connect();
    await pumpEventQueue();
    expect(factory.created, hasLength(1));

    factory.openNext = true;

    expect(await connecting, isTrue);
    expect(factory.created, hasLength(2));
    expect(factory.created.first.closed, isTrue);
  });

  test('a refused connect gives up once connectTimeout ran out', () async {
    factory.openNext = false;
    final elapsed = Stopwatch()..start();

    expect(await connect(), isFalse);

    expect(elapsed.elapsed, lessThan(const Duration(milliseconds: 1500)));
    expect(factory.created.where((t) => !t.closed), isEmpty);
  });

  group('the wait of a refused connect for its next try', () {
    late Future<bool> connecting;
    late List<Timer> timers;
    Iterable<Timer> pending() => timers.where((timer) => timer.isActive);

    setUp(() async {
      factory.openNext = false;
      factory.readyGate = Completer<void>();
      timers = _timersOf(() => connecting = connect());
      await pumpEventQueue();
    });

    Future<void> refuse() async {
      factory.readyGate!.complete();
      await pumpEventQueue();
    }

    test('ends with dispose', () async {
      await refuse();
      expect(pending(), hasLength(1));

      await manager.dispose();

      expect(pending(), isEmpty);
      expect(await connecting, isFalse);
      expect(factory.created, hasLength(1));
    });

    test('ends with its connection', () async {
      await refuse();

      await manager.closeConnection(key);

      expect(pending(), isEmpty);
      expect(await connecting, isFalse);
      expect(factory.created, hasLength(1));
    });

    test('does not start once disposed while the socket closes', () async {
      final closeGate = factory.created.single.closeGate = Completer<void>();
      await refuse();

      final disposing = manager.dispose();
      closeGate.complete();
      await disposing;
      await pumpEventQueue();

      expect(pending(), isEmpty);
      expect(await connecting, isFalse);
      expect(factory.created, hasLength(1));
    });

    test('ends with suspend, and resume tries again at once', () async {
      await refuse();

      await manager.suspend();
      expect(pending(), isEmpty);

      factory.openNext = true;
      await manager.resume();
      await pumpEventQueue();

      expect(manager.connectivities[key]?.isConnected, isTrue);
      expect(factory.created, hasLength(2));
      expect(replays(factory.created.last), 1);
    });
  });

  test('a socket ending while it opens waits for the backoff', () async {
    await connect();
    final dead = factory.created.single;
    factory.reuse = dead;

    dead.drop();
    await Future<void>.delayed(const Duration(milliseconds: 300));

    expect(factory.calls, 2, reason: 'retried without waiting');
  });

  test('a socket opened by someone else ends the wait at once', () async {
    await connect();
    factory.openNext = false;
    factory.created.single.drop();
    await pumpEventQueue();
    factory.openNext = true;

    expect(await connect(), isTrue);
    await pumpEventQueue();

    expect(factory.created, hasLength(3));
    expect(replays(factory.created.last), 1);
  });

  test('closing a connection stops bringing it back', () async {
    await connect();
    factory.openNext = false;
    factory.created.single.drop();
    await pumpEventQueue();

    await manager.closeConnection(key);
    factory.openNext = true;
    await Future<void>.delayed(const Duration(milliseconds: 700));

    expect(factory.created, hasLength(2));
    expect(parts.connections.relays, isEmpty);
  });

  test(
    'without reconnects, a dropped socket ends its requests as disconnected',
    () async {
      await manager.dispose();
      start(allowReconnect: false);
      await connect();

      factory.created.single.drop();
      await pumpEventQueue();

      expect(factory.created, hasLength(1));
      expect(status(), RelayRequestStatus.disconnected);
    },
  );

  test(
    'reconnectClosedConnections replaces a dead transport and replays',
    () async {
      await connect();
      factory.created.single.open = false;

      await manager.reconnectClosedConnections();
      await pumpEventQueue();

      expect(factory.created, hasLength(2));
      expect(factory.created.first.closed, isTrue);
      expect(replays(factory.created.last), 1);
      expect(manager.connectivities[key]?.isConnected ?? false, isTrue);
    },
  );

  test('reconnectClosedConnections reconnects every relay at once', () async {
    const other = 'wss://other.example';
    await connect();
    await connect(other);
    for (final transport in factory.created) {
      transport.open = false;
    }
    factory.openNext = false;
    factory.readyGate = Completer<void>();

    final reconnecting = manager.reconnectClosedConnections();
    await pumpEventQueue();

    final replacements = factory.created.skip(2).toList();
    expect(replacements.map((t) => t.url), unorderedEquals([url, other]));
    for (final transport in replacements) {
      transport.open = true;
    }
    factory.readyGate!.complete();
    await reconnecting;

    expect(manager.connectivities[key]?.isConnected ?? false, isTrue);
    expect(
      manager
              .connectivities[RelayConnectionKey.anonymous(
                RelayUrl.parse(other),
              )]
              ?.isConnected ??
          false,
      isTrue,
    );
  });

  test('a replay skips the requests the socket already carries', () async {
    await connect();
    final connectivity = parts.connections.relays[key]!;
    manager.send(key, [
      'REQ',
      'live',
      {
        'kinds': [1],
      },
    ]);
    await pumpEventQueue();

    parts.requests.replayOn(connectivity);
    await pumpEventQueue();

    expect(replays(factory.created.single), 1);
  });
}
