@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:dostr_flutter/dostr_flutter.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'helpers.dart';

void main() {
  late TestDostrFlutter dostr;

  setUp(() => dostr = TestDostrFlutter());
  tearDown(() {
    globalContext.delete('nostr'.toJS);
    return dostr.dispose();
  });

  Widget login() => localizedApp(
    SingleChildScrollView(
      child: NLogin(dostrFlutter: dostr.dostrFlutter, onLoggedIn: () {}),
    ),
  );

  /// Taps Connect with an extension that answers [publicKey].
  Future<void> connect(WidgetTester tester, Future<JSString> publicKey) async {
    globalContext['nostr'] = JSObject()
      ..['getPublicKey'] = (() => publicKey.toJS).toJS;
    await tester.pumpWidget(login());
    await tester.tap(find.text('Connect'));
  }

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
  }

  testWidgets('logs in with the pubkey of the extension', (tester) async {
    await connect(tester, Future.value(bobPubkey.toJS));
    await settle(tester);

    expect(dostr.accounts.loggedPubkey, bobPubkey);
  });

  testWidgets('logs nobody in once it is gone', (tester) async {
    final publicKey = Completer<JSString>();
    await connect(tester, publicKey.future);
    await tester.pumpWidget(const SizedBox());
    await settle(tester);

    publicKey.complete(bobPubkey.toJS);
    await settle(tester);

    expect(dostr.accounts.loggedPubkey, isNull);
  });

  testWidgets('stays there when the extension refuses', (tester) async {
    final publicKey = Completer<JSString>();
    await connect(tester, publicKey.future);

    publicKey.completeError(Exception('denied: no'));
    await settle(tester);

    expect(find.text('Connect'), findsOneWidget);
    expect(dostr.accounts.loggedPubkey, isNull);
  });

  testWidgets('offers to connect an extension that shows up late', (
    tester,
  ) async {
    await tester.pumpWidget(login());
    expect(find.text('Install'), findsOneWidget);

    globalContext['nostr'] = JSObject();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('Install'), findsNothing);
    expect(find.text('Connect'), findsOneWidget);
  });

  testWidgets('offers to install an extension that never shows up', (
    tester,
  ) async {
    await tester.pumpWidget(login());
    await tester.pump(const Duration(seconds: 2));

    expect(find.text('Install'), findsOneWidget);
  });
}
