@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';

import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_flutter/dostr_flutter.dart';
import 'package:dostr_mock_relay/dostr_mock_relay.dart';
import 'package:dostr_nip46/dostr_nip46.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers.dart';

const loginAuthUrl = 'https://bunker.example/login';
const signAuthUrl = 'https://bunker.example/sign';

// without TestWidgetsFlutterBinding, which blocks the websocket to the relay
void main() {
  late MockRelay relay;
  late MockRemoteSigner remoteSigner;
  late TestDostrFlutter dostr;
  late List<String> bunkerAuthUrls;

  setUp(() async {
    relay = MockRelay();
    await relay.start();
    remoteSigner = MockRemoteSigner([relay]);
  });

  tearDown(() async {
    await dostr.dispose();
    await relay.stop();
  });

  void listen() {
    bunkerAuthUrls = [];
    dostr.dostrFlutter.bunkerAuthUrls.listen(bunkerAuthUrls.add);
  }

  Future<void> signNote() async {
    remoteSigner.authUrl = signAuthUrl;
    await dostr.accounts.getLoggedAccount()!.sign(
      Nip01Event(
        pubkey: MockRemoteSigner.userPublicKey,
        kind: 1,
        tags: [],
        content: 'hi',
      ),
    );
    await pumpEventQueue();
  }

  test('a restored bunker account passes its auth challenges on', () async {
    final connection = BunkerConnection(
      privateKey: alicePrivateKey,
      remotePubkey: MockRemoteSigner.signerPublicKey,
      relays: [relay.url],
    );
    dostr = TestDostrFlutter(
      storage: {
        defaultAccountsKey: jsonEncode({
          'loggedAccount': MockRemoteSigner.userPublicKey,
          'accounts': [
            {
              'kind': 'bunker',
              'pubkey': MockRemoteSigner.userPublicKey,
              'signerSeed': jsonEncode(connection),
            },
          ],
        }),
      },
    );
    listen();
    await dostr.dostrFlutter.restoreAccountsState();

    await signNote();

    expect(bunkerAuthUrls, [signAuthUrl]);
  });

  test('a bunker login passes on the auth challenges after the login, '
      'not to its authCallback', () async {
    dostr = TestDostrFlutter();
    listen();
    remoteSigner.authUrl = loginAuthUrl;
    final loginUrls = <String>[];

    await dostr.dostrFlutter.loginWithBunkerUrl(
      'bunker://${MockRemoteSigner.signerPublicKey}?relay=${relay.url}',
      authCallback: loginUrls.add,
    );
    await signNote();

    expect(loginUrls, contains(loginAuthUrl));
    expect(loginUrls, isNot(contains(signAuthUrl)));
    expect(bunkerAuthUrls, contains(signAuthUrl));
  });

  test('a bunker login cancelled while the bunker holds back the pubkey '
      'logs nobody in', () async {
    dostr = TestDostrFlutter();
    remoteSigner.answers['get_public_key'] = {
      'result': 'auth_url',
      'error': loginAuthUrl,
    };
    final challenged = Completer<void>();
    final cancel = Completer<void>();

    final loggingIn = dostr.dostrFlutter.loginWithBunkerUrl(
      'bunker://${MockRemoteSigner.signerPublicKey}?relay=${relay.url}',
      authCallback: (_) => challenged.complete(),
      cancel: cancel.future,
    );
    await challenged.future;
    cancel.complete();

    await expectLater(
      loggingIn,
      throwsA(isA<BunkerConnectCancelledException>()),
    );
    expect(dostr.accounts.getLoggedAccount(), isNull);
  });
}
