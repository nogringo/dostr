import 'package:dostr_core/dostr_core.dart' show RelayUrl;
import 'package:dostr_publish_queue/src/publish_slots.dart';
import 'package:test/test.dart';

void main() {
  final a = RelayUrl.parse('wss://a');
  final b = RelayUrl.parse('wss://b');

  test('each relay has its own, given in turn', () async {
    final slots = PublishSlots(1);
    final given = <String>[];
    Future<void Function()> ask(String name, RelayUrl relay) async {
      final release = await slots.acquire(relay);
      given.add(name);
      return release;
    }

    final first = await ask('first', a);
    final second = ask('second', a);
    final third = ask('third', a);
    expect(slots.tryAcquire(a), isNull);
    await ask('other', b);
    expect(given, ['first', 'other']);

    first();
    (await second)();
    (await third)();
    expect(given, ['first', 'other', 'second', 'third']);
    expect(slots.tryAcquire(a), isNotNull);
  });

  test('one given back twice frees a single one', () async {
    final slots = PublishSlots(1);
    final release = slots.tryAcquire(a)!;
    release();
    release();
    expect(slots.tryAcquire(a), isNotNull);
    expect(slots.tryAcquire(a), isNull);
  });
}
