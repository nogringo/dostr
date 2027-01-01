import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_upload_queue/src/upload_slots.dart';
import 'package:test/test.dart';

void main() {
  final a = BlossomServerUrl.tryParse('https://a')!;
  final b = BlossomServerUrl.tryParse('https://b')!;

  test('each server has its own, given in turn, the resumed first', () async {
    final slots = UploadSlots(1);
    final given = <String>[];
    Future<void Function()> ask(
      String name,
      BlossomServerUrl server, {
      bool resumed = false,
    }) async {
      final release = await slots.acquire(server, resumed: resumed);
      given.add(name);
      return release;
    }

    final first = await ask('first', a);
    final second = ask('second', a);
    final third = ask('third', a);
    final resumed = ask('resumed', a, resumed: true);
    expect((slots.isFree(a), slots.isFree(b)), (false, true));
    await ask('other', b);
    expect(given, ['first', 'other']);

    first();
    (await resumed)();
    (await second)();
    (await third)();
    expect(given, ['first', 'other', 'resumed', 'second', 'third']);
    expect(slots.isFree(a), isTrue);
  });
}
