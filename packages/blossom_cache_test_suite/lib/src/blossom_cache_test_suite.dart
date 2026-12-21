import 'dart:async';
import 'dart:typed_data';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:clock/clock.dart';
import 'package:test/test.dart';

// sha256('hello'), sha256('world') and sha256 of no bytes.
const _helloSha =
    '2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824';
const _worldSha =
    '486ea46224d1bb4fb680f34f7c9ad96a8f24ec88be73ea8e5a6c65260e9cb8a7';
const _emptySha =
    'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';

final _hello = _text('hello');
final _world = _text('world');

Uint8List _text(String text) => Uint8List.fromList(text.codeUnits);

Uint8List _filled(int byte, int size) =>
    Uint8List(size)..fillRange(0, size, byte);

Stream<List<int>> _chunks(List<String> parts) =>
    Stream.fromIterable([for (final part in parts) part.codeUnits]);

Stream<List<int>> _reusingItsBuffer() async* {
  final buffer = Uint8List(2);
  yield buffer..setAll(0, 'he'.codeUnits);
  yield buffer..setAll(0, 'll'.codeUnits);
  yield 'o'.codeUnits;
}

Stream<List<int>> _failing() async* {
  yield 'he'.codeUnits;
  throw StateError('offline');
}

DateTime _time(int seconds) =>
    DateTime.utc(2026).add(Duration(seconds: seconds));

Future<T> _at<T>(int seconds, Future<T> Function() body) =>
    withClock(Clock.fixed(_time(seconds)), body);

Future<List<int>> _read(Stream<List<int>>? stream) async => [
  for (final chunk in await stream!.toList()) ...chunk,
];

Map<String, Object?> _fields(CachedBlob descriptor) => {
  'sha256': descriptor.sha256,
  'size': descriptor.size,
  'type': descriptor.type,
  'storedAt': descriptor.storedAt,
  'pinnedBy': descriptor.pinnedBy,
};

Matcher _mismatch({required String expected, required String actual}) =>
    throwsA(
      isA<BlossomCacheHashMismatchException>()
          .having((e) => e.expected, 'expected', expected)
          .having((e) => e.actual, 'actual', actual),
    );

/// Runs the rules every [BlossomCache] must keep against one implementation:
/// the keys, the hash check and the times of [BlossomCache.put] and
/// [BlossomCache.putStream], the reads of [BlossomCache.get] and
/// [BlossomCache.getStream], the pins of each holder, [BlossomCache.delete],
/// [BlossomCache.deleteUnpinned], [BlossomCache.list], [BlossomCache.usage],
/// [BlossomCache.clearAllLocalData], calls that overlap, and the pins an
/// eviction must respect.
///
/// [createCache] returns an empty cache for each test. A cache that must be
/// closed registers it with `addTearDown`.
///
/// [reopenCache] closes the cache it is given and opens a new one on the same
/// storage, for the tests that check what a cache keeps once reopened. They
/// are skipped without it.
///
/// [createBoundedCache] returns an empty cache that evicts once its blobs take
/// more than `maxBytes`, before the call that went past it completes, for the
/// tests that check which blobs an eviction may remove. Which of those goes
/// first is up to the cache. They are skipped without it.
///
/// ```dart
/// runBlossomCacheTestSuite(
///   name: 'SqliteBlossomCache',
///   createCache: () => SqliteBlossomCache.open(path),
///   reopenCache: (cache) async {
///     await (cache as SqliteBlossomCache).close();
///     return SqliteBlossomCache.open(path);
///   },
///   createBoundedCache: (maxBytes) =>
///       SqliteBlossomCache.open(path, maxBytes: maxBytes),
/// );
/// ```
void runBlossomCacheTestSuite({
  required String name,
  required FutureOr<BlossomCache> Function() createCache,
  FutureOr<BlossomCache> Function(BlossomCache cache)? reopenCache,
  FutureOr<BlossomCache> Function(int maxBytes)? createBoundedCache,
}) {
  group(name, () {
    late BlossomCache cache;

    setUp(() async => cache = await createCache());

    group('keys', () {
      test('are refused unless 64 lowercase hex characters', () async {
        final stored = await cache.put(_hello);

        for (final key in [
          _helloSha.toUpperCase(),
          _helloSha.substring(1),
          'g' * 64,
        ]) {
          final calls = <(String, Future<Object?> Function())>[
            ('put', () => cache.put(_hello, sha256: key)),
            (
              'putStream',
              () => cache.putStream(_chunks(['hello']), sha256: key),
            ),
            ('get', () => cache.get(key)),
            ('getStream', () => cache.getStream(key)),
            ('head', () => cache.head(key)),
            ('delete', () => cache.delete(key)),
            ('pin', () => cache.pin(key)),
            ('unpin', () => cache.unpin(key)),
          ];
          for (final (method, call) in calls) {
            await expectLater(
              call,
              throwsArgumentError,
              reason: '$method($key)',
            );
          }
        }
        expect((await cache.list().toList()).map(_fields), [_fields(stored)]);
      });
    });

    group('put', () {
      test('stores the bytes under their sha256', () async {
        final descriptor = await cache.put(_hello);

        expect(descriptor.sha256, _helloSha);
        expect(await cache.get(_helloSha), _hello);
      });

      test('accepts the sha256 the bytes hash to', () async {
        final descriptor = await cache.put(_hello, sha256: _helloSha);

        expect(descriptor.sha256, _helloSha);
        expect(await cache.get(_helloSha), _hello);
      });

      test('refuses a sha256 the bytes do not hash to', () async {
        final stored = await cache.put(_world, pinBy: 'chat');

        await expectLater(
          cache.put(_hello, sha256: _worldSha, pinBy: 'profile'),
          _mismatch(expected: _worldSha, actual: _helloSha),
        );

        expect((await cache.list().toList()).map(_fields), [_fields(stored)]);
        expect(await cache.get(_worldSha), _world);
      });

      test('returns the descriptor head gives, timed now', () async {
        final descriptor = await _at(
          10,
          () => cache.put(_hello, type: 'text/plain', pinBy: 'chat'),
        );

        final expected = {
          'sha256': _helloSha,
          'size': 5,
          'type': 'text/plain',
          'storedAt': _time(10),
          'pinnedBy': {'chat'},
        };
        expect(_fields(descriptor), expected);
        expect(_fields((await cache.head(_helloSha))!), expected);
      });

      test('stores an empty blob', () async {
        final descriptor = await cache.put(Uint8List(0));

        expect(descriptor.sha256, _emptySha);
        expect(descriptor.size, 0);
        expect(await cache.get(_emptySha), isEmpty);
        expect(await _read(await cache.getStream(_emptySha)), isEmpty);
      });

      test('keeps its own copy of the bytes', () async {
        final bytes = _text('hello');
        await cache.put(bytes);

        bytes[0] = 0;

        expect(await cache.get(_helloSha), _hello);
      });

      test(
        'keeps the bytes of a blob put again and refreshes storedAt',
        () async {
          await _at(10, () => cache.put(_hello));
          await _at(20, () => cache.put(_hello));

          final descriptor = (await cache.head(_helloSha))!;
          expect(descriptor.size, 5);
          expect(descriptor.storedAt, _time(20));
          expect(await cache.get(_helloSha), _hello);
          expect(await cache.list().toList(), hasLength(1));
        },
      );

      test('replaces the type of a blob put again only with a type', () async {
        await cache.put(_hello, type: 'text/plain');

        await cache.put(_hello);
        expect((await cache.head(_helloSha))!.type, 'text/plain');

        await cache.put(_hello, type: 'text/markdown');
        expect((await cache.head(_helloSha))!.type, 'text/markdown');
      });

      test('keeps the holders of a blob put again and adds pinBy', () async {
        await cache.put(_hello, pinBy: 'chat');
        await cache.put(_hello);
        expect((await cache.head(_helloSha))!.pinnedBy, {'chat'});

        await cache.put(_hello, pinBy: 'profile');
        expect((await cache.head(_helloSha))!.pinnedBy, {'chat', 'profile'});
      });
    });

    group('putStream', () {
      test('stores every chunk and computes the sha256', () async {
        final descriptor = await _at(
          10,
          () => cache.putStream(_chunks(['he', 'llo']), type: 'text/plain'),
        );

        final expected = {
          'sha256': _helloSha,
          'size': 5,
          'type': 'text/plain',
          'storedAt': _time(10),
          'pinnedBy': <String>{},
        };
        expect(_fields(descriptor), expected);
        expect(_fields((await cache.head(_helloSha))!), expected);
        expect(await cache.get(_helloSha), _hello);
      });

      test(
        'accepts the sha256 the bytes hash to and keeps the holders',
        () async {
          await cache.put(_hello, pinBy: 'chat');

          final descriptor = await cache.putStream(
            _chunks(['he', 'llo']),
            sha256: _helloSha,
            pinBy: 'profile',
          );

          expect(descriptor.pinnedBy, {'chat', 'profile'});
          expect(await cache.get(_helloSha), _hello);
        },
      );

      test('refuses a sha256 the bytes do not hash to', () async {
        final stored = await cache.put(_world, pinBy: 'chat');

        await expectLater(
          cache.putStream(_chunks(['he', 'llo']), sha256: _worldSha),
          _mismatch(expected: _worldSha, actual: _helloSha),
        );

        expect((await cache.list().toList()).map(_fields), [_fields(stored)]);
        expect(await cache.get(_worldSha), _world);
      });

      test('takes a stream that reuses its buffer for each chunk', () async {
        await cache.putStream(_reusingItsBuffer(), sha256: _helloSha);

        expect(await cache.get(_helloSha), _hello);
      });

      test('sets storedAt once the stream is done', () async {
        var seconds = 10;
        Stream<List<int>> download() async* {
          yield 'he'.codeUnits;
          seconds = 20;
          yield 'llo'.codeUnits;
        }

        final descriptor = await withClock(
          Clock(() => _time(seconds)),
          () => cache.putStream(download()),
        );

        expect(descriptor.storedAt, _time(20));
      });

      test('shows the blob only once the stream is done', () async {
        final chunks = StreamController<List<int>>();
        final stored = cache.putStream(chunks.stream, sha256: _helloSha);

        chunks.add('he'.codeUnits);
        await pumpEventQueue();
        expect(await cache.head(_helloSha), isNull);
        expect(await cache.list().toList(), isEmpty);

        chunks.add('llo'.codeUnits);
        await chunks.close();
        await stored;
        expect(await cache.get(_helloSha), _hello);
      });

      test('stores nothing when the stream fails', () async {
        await expectLater(cache.putStream(_failing()), throwsStateError);
        await expectLater(
          cache.putStream(_failing(), sha256: _helloSha),
          throwsStateError,
        );

        expect(await cache.list().toList(), isEmpty);
      });

      test('leaves a blob as it was when the stream fails', () async {
        final stored = await _at(
          10,
          () => cache.put(_hello, type: 'text/plain', pinBy: 'chat'),
        );

        await _at(
          20,
          () => expectLater(
            cache.putStream(_failing(), sha256: _helloSha, pinBy: 'profile'),
            throwsStateError,
          ),
        );

        expect(_fields((await cache.head(_helloSha))!), _fields(stored));
        expect(await cache.get(_helloSha), _hello);
      });

      test('stores an empty stream', () async {
        final descriptor = await cache.putStream(const Stream.empty());

        expect(descriptor.sha256, _emptySha);
        expect(descriptor.size, 0);
        expect(await cache.get(_emptySha), isEmpty);
      });
    });

    group('get', () {
      test('returns null for a missing blob', () async {
        expect(await cache.get(_helloSha), isNull);
      });

      test('gives bytes whose change does not reach the blob', () async {
        await cache.put(_hello);

        final read = (await cache.get(_helloSha))!;
        try {
          read[0] = 0;
        } on UnsupportedError catch (_) {}

        expect(await cache.get(_helloSha), _hello);
      });

      test('leaves the descriptor as it was', () async {
        final put = await _at(10, () => cache.put(_hello, pinBy: 'chat'));

        await _at(20, () => cache.get(_helloSha));

        expect(_fields((await cache.head(_helloSha))!), _fields(put));
      });
    });

    group('getStream', () {
      test('reads the whole blob or a range', () async {
        await cache.put(_hello);

        expect(await _read(await cache.getStream(_helloSha)), _hello);
        expect(
          await _read(await cache.getStream(_helloSha, start: 1, end: 4)),
          'ell'.codeUnits,
        );
        expect(
          await _read(await cache.getStream(_helloSha, start: 3)),
          'lo'.codeUnits,
        );
        expect(
          await _read(await cache.getStream(_helloSha, start: 5)),
          isEmpty,
        );
      });

      test('returns null for a missing blob', () async {
        expect(await cache.getStream(_helloSha), isNull);
      });

      test('throws a RangeError for a range outside the blob', () async {
        await cache.put(_hello);

        await expectLater(
          cache.getStream(_helloSha, start: -1),
          throwsRangeError,
        );
        await expectLater(
          cache.getStream(_helloSha, start: 6),
          throwsRangeError,
        );
        await expectLater(cache.getStream(_helloSha, end: 6), throwsRangeError);
        await expectLater(
          cache.getStream(_helloSha, start: 2, end: 1),
          throwsRangeError,
        );
      });

      test('leaves the descriptor as it was', () async {
        final put = await _at(10, () => cache.put(_hello, pinBy: 'chat'));

        await _at(20, () async => _read(await cache.getStream(_helloSha)));

        expect(_fields((await cache.head(_helloSha))!), _fields(put));
      });

      test('gives every byte or an error once the blob is removed', () async {
        await cache.put(_hello);
        final stream = await cache.getStream(_helloSha);

        await cache.delete(_helloSha);

        final List<int> read;
        try {
          read = await _read(stream);
        } on Object {
          return;
        }
        expect(read, _hello);
      });
    });

    group('head', () {
      test('returns null for a missing blob', () async {
        expect(await cache.head(_helloSha), isNull);
      });
    });

    group('delete', () {
      test('removes the blob and tells whether it was there', () async {
        await cache.put(_hello);

        expect(await cache.delete(_helloSha), isTrue);
        expect(await cache.delete(_helloSha), isFalse);
        expect(await cache.get(_helloSha), isNull);
        expect(await cache.head(_helloSha), isNull);
        expect(await cache.list().toList(), isEmpty);
      });

      test('ignores the pins', () async {
        await cache.put(_hello, pinBy: 'chat');
        await cache.pin(_helloSha);

        expect(await cache.delete(_helloSha), isTrue);
        expect(await cache.head(_helloSha), isNull);
      });
    });

    group('deleteUnpinned', () {
      test('removes and counts the blobs no holder pins', () async {
        final pinned = await cache.put(_hello, pinBy: 'chat');
        await cache.put(_world);
        await cache.put(Uint8List(3), pinBy: 'drafts');
        await cache.unpinAll('drafts');

        expect(await cache.deleteUnpinned(), 2);

        expect((await cache.list().toList()).map(_fields), [_fields(pinned)]);
        expect(await cache.get(_helloSha), _hello);
        expect(await cache.get(_worldSha), isNull);
        expect(await cache.usage(), 5);
        expect(await cache.deleteUnpinned(), 0);
      });

      test('does nothing on an empty cache', () async {
        expect(await cache.deleteUnpinned(), 0);
      });
    });

    group('pins', () {
      test('pin and unpin tell whether they changed something', () async {
        await cache.put(_hello);

        expect(await cache.pin(_helloSha), isTrue);
        expect((await cache.head(_helloSha))!.pinnedBy, {
          BlossomCache.defaultHolder,
        });
        expect(await cache.pin(_helloSha), isFalse, reason: 'already pinned');

        expect(await cache.unpin(_helloSha), isTrue);
        expect((await cache.head(_helloSha))!.pinned, isFalse);
        expect(
          await cache.unpin(_helloSha),
          isFalse,
          reason: 'already unpinned',
        );
      });

      test('pin throws for a missing blob, unpin returns false', () async {
        await expectLater(cache.pin(_helloSha), throwsStateError);
        expect(await cache.unpin(_helloSha), isFalse);
        expect(await cache.head(_helloSha), isNull);
      });

      test('a blob stays pinned until every holder releases it', () async {
        await cache.put(_hello, pinBy: 'chat');

        expect(await cache.pin(_helloSha, by: 'profile'), isTrue);
        expect(await cache.pin(_helloSha, by: 'chat'), isFalse, reason: 'held');
        expect((await cache.head(_helloSha))!.pinnedBy, {'chat', 'profile'});

        expect(await cache.unpin(_helloSha, by: 'chat'), isTrue);
        expect((await cache.head(_helloSha))!.pinnedBy, {'profile'});
        expect(
          await cache.unpin(_helloSha, by: 'chat'),
          isFalse,
          reason: 'gone',
        );

        expect(await cache.unpin(_helloSha, by: 'profile'), isTrue);
        expect((await cache.head(_helloSha))!.pinned, isFalse);
      });

      test('unpinAll releases one holder and counts the blobs', () async {
        await cache.put(_hello, pinBy: 'alice');
        await cache.pin(_helloSha, by: 'bob');
        await cache.put(_world, pinBy: 'alice');

        expect(await cache.unpinAll('alice'), 2);
        expect((await cache.head(_helloSha))!.pinnedBy, {'bob'});
        expect((await cache.head(_worldSha))!.pinned, isFalse);
        expect(await cache.unpinAll('alice'), 0);
      });
    });

    group('list', () {
      test('is empty for an empty cache', () async {
        expect(await cache.list().toList(), isEmpty);
      });

      test('gives the descriptor of every blob, as head does', () async {
        await _at(
          10,
          () => cache.put(_hello, type: 'text/plain', pinBy: 'chat'),
        );
        await _at(20, () => cache.put(_world));

        expect(
          (await cache.list().toList()).map(_fields),
          unorderedEquals([
            {
              'sha256': _helloSha,
              'size': 5,
              'type': 'text/plain',
              'storedAt': _time(10),
              'pinnedBy': {'chat'},
            },
            {
              'sha256': _worldSha,
              'size': 5,
              'type': null,
              'storedAt': _time(20),
              'pinnedBy': <String>{},
            },
          ]),
        );
      });
    });

    group('usage', () {
      test('sums the sizes of the blobs', () async {
        expect(await cache.usage(), 0);

        await cache.put(_hello);
        await cache.putStream(_chunks(['wo', 'rld']));
        await cache.put(Uint8List(3));
        expect(await cache.usage(), 13);

        await cache.put(_hello, pinBy: 'chat');
        await expectLater(
          cache.put(_hello, sha256: _worldSha),
          _mismatch(expected: _worldSha, actual: _helloSha),
        );
        expect(await cache.usage(), 13);

        await cache.delete(_helloSha);
        expect(await cache.usage(), 8);

        await cache.clearAllLocalData();
        expect(await cache.usage(), 0);
      });
    });

    group('clearAllLocalData', () {
      test('removes every blob, pinned ones included', () async {
        await cache.put(_hello, pinBy: 'chat');
        await cache.put(_world);

        await cache.clearAllLocalData();

        expect(await cache.list().toList(), isEmpty);
        expect(await cache.get(_helloSha), isNull);
        expect(await cache.head(_worldSha), isNull);
      });

      test('does nothing on an empty cache', () async {
        await cache.clearAllLocalData();

        expect(await cache.list().toList(), isEmpty);
      });

      test('leaves the cache usable', () async {
        await cache.put(_hello, type: 'text/plain', pinBy: 'chat');
        await cache.clearAllLocalData();

        await cache.put(_hello);

        expect(await cache.get(_helloSha), _hello);
        final descriptor = (await cache.head(_helloSha))!;
        expect(descriptor.type, isNull);
        expect(descriptor.pinned, isFalse);
      });
    });

    group('concurrent calls', () {
      const holders = ['a', 'b', 'c', 'd', 'e', 'f', 'g', 'h'];

      test('pins of several holders all hold', () async {
        await cache.put(_hello);

        final pinned = await Future.wait([
          for (final holder in holders) cache.pin(_helloSha, by: holder),
        ]);

        expect(pinned, everyElement(isTrue));
        expect((await cache.head(_helloSha))!.pinnedBy, holders.toSet());
      });

      test('unpins of several holders all release', () async {
        await cache.put(_hello);
        for (final holder in holders) {
          await cache.pin(_helloSha, by: holder);
        }

        final released = await Future.wait([
          for (final holder in holders) cache.unpin(_helloSha, by: holder),
        ]);

        expect(released, everyElement(isTrue));
        expect((await cache.head(_helloSha))!.pinned, isFalse);
      });

      test('puts of a new blob store it once with every holder', () async {
        await Future.wait([
          cache.put(_hello, pinBy: 'a'),
          cache.putStream(_chunks(['he', 'llo']), pinBy: 'b'),
          cache.put(_hello, sha256: _helloSha, pinBy: 'c'),
          cache.putStream(_chunks(['hel', 'lo']), sha256: _helloSha),
        ]);

        expect((await cache.head(_helloSha))!.pinnedBy, {'a', 'b', 'c'});
        expect(await cache.list().toList(), hasLength(1));
        expect(await cache.usage(), 5);
        expect(await cache.get(_helloSha), _hello);
      });

      test('puts and pins of a stored blob keep every holder', () async {
        await cache.put(_hello, pinBy: 'chat');

        await Future.wait([
          cache.put(_hello, pinBy: 'a'),
          cache.pin(_helloSha, by: 'b'),
          cache.putStream(_chunks(['he', 'llo']), pinBy: 'c'),
          cache.pin(_helloSha, by: 'd'),
        ]);

        expect((await cache.head(_helloSha))!.pinnedBy, {
          'chat',
          'a',
          'b',
          'c',
          'd',
        });
        expect(await cache.get(_helloSha), _hello);
      });

      test('unpinAll and pins of other holders all apply', () async {
        await cache.put(_hello, pinBy: 'alice');
        await cache.put(_world, pinBy: 'alice');

        final (released, _, _) = await (
          cache.unpinAll('alice'),
          cache.pin(_helloSha, by: 'bob'),
          cache.pin(_worldSha, by: 'carol'),
        ).wait;

        expect(released, 2);
        expect((await cache.head(_helloSha))!.pinnedBy, {'bob'});
        expect((await cache.head(_worldSha))!.pinnedBy, {'carol'});
      });

      test('deleteUnpinned never removes a blob a pin protects', () async {
        Future<bool> pin() async {
          try {
            return await cache.pin(_helloSha);
          } on StateError {
            return false;
          }
        }

        for (final pinFirst in [true, false]) {
          await cache.put(_hello);

          final calls = [pin, cache.deleteUnpinned];
          final results = await Future.wait<Object>([
            for (final call in pinFirst ? calls : calls.reversed) call(),
          ]);

          final pinned = results.contains(true);
          expect(await cache.get(_helloSha), pinned ? _hello : isNull);
          expect(results, contains(pinned ? 0 : 1));
          await cache.clearAllLocalData();
        }
      });

      test('puts of different blobs all land', () async {
        final blobs = [for (var i = 0; i < 8; i++) _text('blob $i')];

        final stored = await Future.wait([
          for (final (i, blob) in blobs.indexed)
            i.isEven
                ? cache.put(blob, pinBy: 'chat')
                : cache.putStream(Stream.value(blob), pinBy: 'chat'),
        ]);

        expect(
          (await cache.list().toList()).map(_fields),
          unorderedEquals(stored.map(_fields)),
        );
        for (final blob in blobs) {
          expect(await cache.get(sha256Hex(blob)), blob);
        }
      });
    });

    group('once reopened', () {
      Future<void> reopen() async => cache = await reopenCache!(cache);

      test('keeps the blobs and their descriptors', () async {
        await _at(
          10,
          () => cache.put(_hello, type: 'text/plain', pinBy: 'chat'),
        );
        await _at(
          20,
          () => cache.putStream(
            _chunks(['wo', 'rld']),
            sha256: _worldSha,
            pinBy: 'profile',
          ),
        );
        await _at(30, () => cache.put(Uint8List(0)));
        await cache.pin(_helloSha, by: 'profile');
        final before = (await cache.list().toList()).map(_fields).toList();

        await reopen();

        expect(
          (await cache.list().toList()).map(_fields),
          unorderedEquals(before),
        );
        expect(await cache.usage(), 10);
        expect(await cache.get(_helloSha), _hello);
        expect(await _read(await cache.getStream(_worldSha)), _world);
        expect(await cache.get(_emptySha), isEmpty);
      });

      test('keeps what putting a blob again changed', () async {
        await _at(
          10,
          () => cache.put(_hello, type: 'text/plain', pinBy: 'chat'),
        );
        await _at(20, () => cache.put(_hello, pinBy: 'profile'));

        await reopen();

        expect(_fields((await cache.head(_helloSha))!), {
          'sha256': _helloSha,
          'size': 5,
          'type': 'text/plain',
          'storedAt': _time(20),
          'pinnedBy': {'chat', 'profile'},
        });
      });

      test('keeps what delete, unpin and unpinAll removed', () async {
        await cache.put(_hello, pinBy: 'chat');
        await cache.put(_world, pinBy: 'chat');
        await cache.pin(_worldSha, by: 'profile');
        await cache.pin(_worldSha, by: 'drafts');
        await cache.delete(_helloSha);
        await cache.unpin(_worldSha, by: 'chat');
        await cache.unpinAll('profile');

        await reopen();

        expect(await cache.head(_helloSha), isNull);
        expect((await cache.head(_worldSha))!.pinnedBy, {'drafts'});
      });

      test('keeps what deleteUnpinned removed', () async {
        await cache.put(_hello, pinBy: 'chat');
        await cache.put(_world);
        await cache.deleteUnpinned();

        await reopen();

        expect(await cache.get(_helloSha), _hello);
        expect(await cache.head(_worldSha), isNull);
        expect(await cache.usage(), 5);
      });

      test('stays empty after clearAllLocalData', () async {
        await cache.put(_hello, pinBy: 'chat');
        await cache.put(_world);
        await cache.clearAllLocalData();

        await reopen();

        expect(await cache.list().toList(), isEmpty);
      });
    }, skip: reopenCache == null ? 'no reopenCache given' : false);
  });

  // Out of the group above, whose setUp would create a second cache.
  group('$name eviction', () {
    const maxBytes = 1000;
    const size = maxBytes ~/ 2;
    late BlossomCache cache;

    setUp(() async => cache = await createBoundedCache!(maxBytes));

    final blobs = [for (var i = 0; i < 4; i++) _filled(i, size)];
    final fillers = [for (var i = 0; i < 20; i++) _filled(100 + i, size)];

    Future<void> overflow() async {
      for (final filler in fillers) {
        await cache.put(filler);
      }
    }

    Future<List<Uint8List>> evicted() async => [
      for (final blob in blobs)
        if (await cache.get(sha256Hex(blob)) == null) blob,
    ];

    test('removes blobs past maxBytes and takes them off usage', () async {
      await overflow();

      final left = await cache.list().toList();
      expect(left.length, lessThan(fillers.length));
      expect(await cache.usage(), left.length * size);
    });

    test('never removes a pinned blob', () async {
      await cache.put(blobs[0], type: 'text/plain');
      await cache.pin(sha256Hex(blobs[0]));
      await cache.put(blobs[1], pinBy: 'chat');
      await cache.putStream(Stream.value(blobs[2]), pinBy: 'chat');
      await cache.put(blobs[3], pinBy: 'chat');
      await cache.put(blobs[3]);
      final pinned = (await cache.list().toList()).map(_fields).toList();
      expect(pinned, hasLength(blobs.length));

      await overflow();

      expect(await evicted(), isEmpty);
      expect((await cache.list().toList()).map(_fields), containsAll(pinned));
      for (final blob in blobs) {
        expect(await cache.get(sha256Hex(blob)), blob);
      }
    });

    test('never sees a blob put with pinBy unpinned', () async {
      await Future.wait([
        for (final (i, blob) in blobs.indexed) ...[
          i.isEven
              ? cache.put(blob, pinBy: 'chat')
              : cache.putStream(Stream.value(blob), pinBy: 'chat'),
          for (final filler in fillers.skip(i * 5).take(5)) cache.put(filler),
        ],
      ]);

      expect(await evicted(), isEmpty);
    });

    test('never removes a blob an overlapping pin protects', () async {
      final sha = sha256Hex(blobs.first);
      Future<bool> pin() async {
        try {
          return await cache.pin(sha);
        } on StateError {
          return false;
        }
      }

      for (final pinFirst in [true, false]) {
        await cache.put(blobs.first);

        final calls = [pin, overflow];
        final results = await Future.wait<Object?>([
          for (final call in pinFirst ? calls : calls.reversed) call(),
        ]);

        final pinned = results.contains(true);
        expect(await cache.get(sha), pinned ? blobs.first : isNull);
        await cache.clearAllLocalData();
      }
    });

    final releases = <String, Future<void> Function(String holder)>{
      'unpin': (holder) async {
        for (final blob in blobs) {
          await cache.unpin(sha256Hex(blob), by: holder);
        }
      },
      'unpinAll': (holder) => cache.unpinAll(holder),
    };
    for (final MapEntry(key: method, value: release) in releases.entries) {
      test(
        'removes blobs only once $method releases the last holder',
        () async {
          for (final blob in blobs) {
            await cache.put(blob, pinBy: 'chat');
            await cache.pin(sha256Hex(blob), by: 'drafts');
          }

          await release('chat');
          await overflow();
          expect(await evicted(), isEmpty);

          await release('drafts');
          await overflow();
          expect(await evicted(), isNotEmpty);
        },
      );
    }
  }, skip: createBoundedCache == null ? 'no createBoundedCache given' : false);
}
