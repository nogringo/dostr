import 'dart:async';

import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_upload_queue/src/authorizations.dart';
import 'package:test/test.dart';

import 'support/fake_accounts.dart';

void main() {
  test('a blob that asked alone stays in the shared authorizations', () async {
    final server = BlossomServerUrl.tryParse('https://a')!;
    final authorizations = Authorizations();
    final signed = <List<String>>[];
    var clock = 1700000000000;

    Coverage blob(String sha256) =>
        (sha256: sha256, servers: {server}, targets: {server});
    Future<Authorization> cover(String sha256, List<String> active) async =>
        (await authorizations.cover(
          alice,
          blob(sha256),
          now: () => clock,
          others: () async => [for (final other in active) blob(other)],
          owes: (sha256, _) => active.contains(sha256),
          sign: (sha256s, _, _) async {
            signed.add([...sha256s]);
            return 'header ${signed.length}';
          },
          cancellation: Completer(),
        ))!;
    void refuse(String sha256, {required bool shared}) =>
        authorizations.answered(
          alice,
          sha256,
          server,
          accepted: false,
          shared: shared,
          now: clock,
        );

    await cover('1', ['1', '2']);
    clock += const Duration(hours: 11).inMilliseconds;
    refuse('2', shared: true);
    await cover('2', ['1', '2']);

    clock += const Duration(hours: 2).inMilliseconds;
    await cover('1', ['1', '2']);
    refuse('2', shared: false);
    expect((await cover('2', ['1', '2'])).shared, isTrue);
    expect(signed, [
      ['1', '2'],
      ['2'],
      ['1', '2'],
    ], reason: 'the last one is signed while 2 asks, the first being too old');
  });

  test('a signature that never comes holds the next one back for a while '
      'only', () async {
    final server = BlossomServerUrl.tryParse('https://a')!;
    const patience = Duration(milliseconds: 100);
    final authorizations = Authorizations(patience: patience);
    final signed = <List<String>>[];
    final active = <String>[];

    Coverage blob(String sha256) =>
        (sha256: sha256, servers: {server}, targets: {server});
    Future<Authorization?> cover(String sha256) {
      active.add(sha256);
      return authorizations.cover(
        alice,
        blob(sha256),
        now: () => 1700000000000,
        others: () async => [for (final other in active) blob(other)],
        owes: (_, _) => true,
        sign: (sha256s, _, _) {
          signed.add([...sha256s]);
          return Completer<String>().future;
        },
        cancellation: Completer(),
      );
    }

    await cover('1');
    final waited = Stopwatch()..start();
    final others = [cover('2'), cover('3')];
    await Future.delayed(patience ~/ 4);
    expect(signed, [
      ['1'],
    ]);
    await Future.wait(others);
    expect(waited.elapsed, greaterThanOrEqualTo(patience * 0.9));
    expect(signed, [
      ['1'],
      unorderedEquals(['2', '3']),
    ]);

    await Future.delayed(patience);
    waited.reset();
    await cover('4');
    expect(waited.elapsed, lessThan(patience), reason: 'both are overdue');
    expect(signed.last, ['4']);
  });
}
