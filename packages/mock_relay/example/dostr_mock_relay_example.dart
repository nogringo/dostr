import 'dart:convert';
import 'dart:io';

import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_mock_relay/dostr_mock_relay.dart';
import 'package:dostr_nip01/dostr_nip01.dart';

Future<void> main() async {
  final keys = Bip340.generateKeyPair();
  final note = Bip340.signEvent(
    event: Nip01Event(
      pubkey: keys.publicKey,
      kind: 1,
      tags: [],
      content: 'hello',
    ),
    privateKey: keys.privateKey,
  );

  final relay = MockRelay(name: 'example');
  await relay.start(events: [note]);

  // any Nostr client does: this one is a bare websocket
  final socket = await WebSocket.connect(relay.url);
  socket.add(
    jsonEncode([
      'REQ',
      'notes',
      {
        'kinds': [1],
      },
    ]),
  );
  await for (final message in socket) {
    print('relay sent $message');
    if ((jsonDecode(message as String) as List).first == 'EOSE') break;
  }

  print('relay received ${relay.received('REQ')}');

  await socket.close();
  await relay.stop();
}
