@TestOn('browser')
library;

import 'dart:async';

import 'package:dostr_core/dostr_core.dart';
import 'package:test/test.dart';

class _RefusedSocket implements NostrTransport {
  final _messages = StreamController<dynamic>();

  @override
  Future<void> get ready => Future.error(StateError('refused'));

  @override
  bool get isOpen => false;

  @override
  Future<void> close() async {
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
  test('the defaults are those of a browser', () {
    expect(defaultWebSocketConnectTimeout, const Duration(seconds: 8));
    expect(defaultReconnectMaximumDelay, const Duration(seconds: 30));
    expect(defaultMaxOpeningSockets, 8);
  });

  test('a refused socket is not tried again', () async {
    var sockets = 0;
    final relays = RelayManager(
      nostrTransportFactory: (_) {
        sockets++;
        return _RefusedSocket();
      },
    );
    addTearDown(relays.dispose);

    final attempt = await relays.connectRelay(
      RelayUrl.parse('wss://relay.example'),
    );

    expect(attempt.connected, isFalse);
    expect(sockets, 1);
  });
}
