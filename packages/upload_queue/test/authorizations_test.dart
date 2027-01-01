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
    Future<Authorization> cover(String sha256, List<String> active) =>
        authorizations.cover(
          alice,
          blob(sha256),
          now: () => clock,
          others: () async => [for (final other in active) blob(other)],
          owes: (sha256, _) => active.contains(sha256),
          sign: (sha256s, _, _) async {
            signed.add([...sha256s]);
            return 'header ${signed.length}';
          },
        );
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
}
