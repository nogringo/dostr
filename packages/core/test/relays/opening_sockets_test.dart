import 'dart:async';

import 'package:dostr_core/dostr_core.dart';
import 'package:test/test.dart';

/// A socket that opens when the test says.
class _Socket implements NostrTransport {
  _Socket(this.url) {
    _opening.future.ignore();
  }

  final RelayUrl url;
  final _opening = Completer<void>();
  final _messages = StreamController<dynamic>.broadcast();
  bool _open = false;

  void open() {
    _open = true;
    _opening.complete();
  }

  @override
  Future<void> get ready => _opening.future;

  @override
  bool get isOpen => _open;

  @override
  Future<void> close() async {
    _open = false;
    if (!_opening.isCompleted) _opening.completeError(StateError('closed'));
    if (!_messages.isClosed) await _messages.close();
  }

  @override
  StreamSubscription listen(
    void Function(dynamic) onData, {
    Function? onError,
    void Function()? onDone,
  }) => _messages.stream.listen(onData, onError: onError, onDone: onDone);

  @override
  void send(dynamic data) {}

  @override
  int? get closeCode => null;

  @override
  String? get closeReason => null;
}

void main() {
  late List<_Socket> sockets;

  setUp(() => sockets = []);

  RelayManager manager({int? maxOpeningSockets}) {
    final manager = RelayManager(
      nostrTransportFactory: (url) {
        final socket = _Socket(url);
        sockets.add(socket);
        return socket;
      },
      maxOpeningSockets: maxOpeningSockets,
    );
    addTearDown(manager.dispose);
    return manager;
  }

  RelayUrl relay(int i) => RelayUrl.parse('wss://relay$i.example');

  test('at most maxOpeningSockets sockets are opening at once', () async {
    final relays = manager(maxOpeningSockets: 2);
    final connecting = [
      for (var i = 0; i < 4; i++) relays.connectRelay(relay(i)),
    ];
    await pumpEventQueue();
    expect(sockets.map((socket) => socket.url), [relay(0), relay(1)]);

    sockets[1].open();
    await pumpEventQueue();
    expect(sockets.map((socket) => socket.url), [relay(0), relay(1), relay(2)]);

    sockets[0].open();
    await pumpEventQueue();
    expect(sockets, hasLength(4));

    sockets[2].open();
    sockets[3].open();
    final attempts = await Future.wait(connecting);
    expect(attempts.every((attempt) => attempt.connected), isTrue);
  });

  test('a socket that does not open gives its turn to the next', () async {
    final relays = manager(maxOpeningSockets: 1);
    final failing = relays.connectRelay(
      relay(0),
      connectTimeout: const Duration(milliseconds: 100),
    );
    final next = relays.connectRelay(relay(1));
    await pumpEventQueue();
    expect(sockets, hasLength(1));

    expect((await failing).connected, isFalse);
    await pumpEventQueue();
    expect(sockets.last.url, relay(1));

    sockets.last.open();
    expect((await next).connected, isTrue);
  });

  test(
    'waiting for a turn does not count toward the connect timeout',
    () async {
      final relays = manager(maxOpeningSockets: 1);
      const timeout = Duration(milliseconds: 500);
      final first = relays.connectRelay(relay(0), connectTimeout: timeout);
      final second = relays.connectRelay(relay(1), connectTimeout: timeout);

      await Future<void>.delayed(const Duration(milliseconds: 300));
      sockets.single.open();
      expect((await first).connected, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      sockets.last.open();

      expect((await second).connected, isTrue);
    },
  );

  test('a socket waiting for its turn does not open once suspended', () async {
    final relays = manager(maxOpeningSockets: 1);
    unawaited(relays.connectRelay(relay(0)));
    final waiting = relays.connectRelay(relay(1));
    await pumpEventQueue();

    await relays.suspend();

    expect((await waiting).connected, isFalse);
    expect(sockets, hasLength(1));
  });

  test('without a limit, every socket opens at once', () async {
    final relays = manager();
    for (var i = 0; i < 20; i++) {
      unawaited(relays.connectRelay(relay(i)));
    }
    await pumpEventQueue();

    expect(sockets, hasLength(20));
  });

  test('maxOpeningSockets must be positive', () {
    expect(() => manager(maxOpeningSockets: 0), throwsArgumentError);
  });
}
