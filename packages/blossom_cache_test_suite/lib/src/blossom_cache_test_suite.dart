import 'dart:async';
import 'dart:typed_data';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:clock/clock.dart';
import 'package:test/test.dart';

// sha256('hello'), sha256('world') and sha256 of no bytes.
const _sha1 =
    '2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824';
const _sha2 =
    '486ea46224d1bb4fb680f34f7c9ad96a8f24ec88be73ea8e5a6c65260e9cb8a7';
const _emptySha =
    'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';

Uint8List _bytes(List<int> values) => Uint8List.fromList(values);

DateTime _time(int seconds) =>
    DateTime.utc(2026).add(Duration(seconds: seconds));

Future<T> _at<T>(int seconds, Future<T> Function() body) =>
    withClock(Clock.fixed(_time(seconds)), body);

Future<List<int>> _read(Stream<List<int>>? stream) async => [
  for (final chunk in await stream!.toList()) ...chunk,
];

Map<String, Object?> _fields(BlobDescriptor descriptor) => {
  'sha256': descriptor.sha256,
  'size': descriptor.size,
  'type': descriptor.type,
  'uploadedAt': descriptor.uploadedAt.toUtc(),
  'lastAccessedAt': descriptor.lastAccessedAt.toUtc(),
  'pinnedBy': descriptor.pinnedBy,
};

/// Runs the rules every [BlossomCache] must keep against one implementation:
/// the keys and times of [BlossomCache.put], [BlossomCache.get] and their
/// streamed forms, the pins of each holder, [BlossomCache.delete],
/// [BlossomCache.list] and [BlossomCache.clearAllLocalData].
///
/// [createCache] returns an empty cache for each test. A cache that must be
/// closed registers it with `addTearDown`.
///
/// [reopenCache] closes the cache it is given and opens a new one on the same
/// storage, for the tests that check what a cache keeps once reopened. They
/// are skipped without it.
///
/// ```dart
/// runBlossomCacheTestSuite(
///   name: 'SqliteBlossomCache',
///   createCache: () => SqliteBlossomCache.open(path),
///   reopenCache: (cache) async {
///     await (cache as SqliteBlossomCache).close();
///     return SqliteBlossomCache.open(path);
///   },
/// );
/// ```
void runBlossomCacheTestSuite({
  required String name,
  required FutureOr<BlossomCache> Function() createCache,
  FutureOr<BlossomCache> Function(BlossomCache cache)? reopenCache,
}) {
  group(name, () {
    late BlossomCache cache;

    setUp(() async => cache = await createCache());

    group('put', () {
      test(
        'stores the bytes under the given sha256 without verifying it',
        () async {
          await cache.put(_bytes([1, 2, 3]), sha256: _sha1);

          expect(await cache.get(_sha1), [1, 2, 3]);
          expect(await cache.head(sha256Hex(_bytes([1, 2, 3]))), isNull);
        },
      );

      test('computes the sha256 when none is given', () async {
        final descriptor = await cache.put(_bytes('hello'.codeUnits));

        expect(descriptor.sha256, _sha1);
        expect(await cache.get(_sha1), 'hello'.codeUnits);
      });

      test('returns the descriptor head gives, timed now', () async {
        final descriptor = await _at(
          10,
          () => cache.put(
            _bytes([1, 2, 3]),
            sha256: _sha1,
            type: 'image/png',
            pinBy: 'chat',
          ),
        );

        final expected = {
          'sha256': _sha1,
          'size': 3,
          'type': 'image/png',
          'uploadedAt': _time(10),
          'lastAccessedAt': _time(10),
          'pinnedBy': {'chat'},
        };
        expect(_fields(descriptor), expected);
        expect(_fields((await cache.head(_sha1))!), expected);
      });

      test('stores an empty blob', () async {
        final descriptor = await cache.put(Uint8List(0));

        expect(descriptor.sha256, _emptySha);
        expect(descriptor.size, 0);
        expect(await cache.get(_emptySha), isEmpty);
        expect(await _read(await cache.getStream(_emptySha)), isEmpty);
      });

      test('replaces the bytes of a key and refreshes uploadedAt', () async {
        await _at(10, () => cache.put(_bytes([1]), sha256: _sha1));
        await _at(20, () => cache.put(_bytes([1, 2]), sha256: _sha1));

        final descriptor = (await cache.head(_sha1))!;
        expect(descriptor.size, 2);
        expect(descriptor.uploadedAt.toUtc(), _time(20));
        expect(await cache.get(_sha1), [1, 2]);
        expect(await cache.list(), hasLength(1));
      });

      test('keeps the holders of a key and adds pinBy', () async {
        await cache.put(_bytes([1]), sha256: _sha1, pinBy: 'chat');
        await cache.put(_bytes([1, 2]), sha256: _sha1);
        expect((await cache.head(_sha1))!.pinnedBy, {'chat'});

        await cache.put(_bytes([1, 2]), sha256: _sha1, pinBy: 'profile');
        expect((await cache.head(_sha1))!.pinnedBy, {'chat', 'profile'});
      });
    });

    group('putStream', () {
      test('stores every chunk and computes the sha256', () async {
        final chunks = Stream.fromIterable(['he'.codeUnits, 'llo'.codeUnits]);

        final descriptor = await _at(
          10,
          () => cache.putStream(chunks, type: 'text/plain'),
        );

        final expected = {
          'sha256': _sha1,
          'size': 5,
          'type': 'text/plain',
          'uploadedAt': _time(10),
          'lastAccessedAt': _time(10),
          'pinnedBy': <String>{},
        };
        expect(_fields(descriptor), expected);
        expect(_fields((await cache.head(_sha1))!), expected);
        expect(await cache.get(_sha1), 'hello'.codeUnits);
      });

      test('uses the given sha256 and keeps the holders', () async {
        await cache.put(_bytes([1]), sha256: _sha2, pinBy: 'chat');

        final descriptor = await cache.putStream(
          Stream.fromIterable([
            [1],
            [2],
          ]),
          sha256: _sha2,
          pinBy: 'profile',
        );

        expect(descriptor.pinnedBy, {'chat', 'profile'});
        expect(await cache.get(_sha2), [1, 2]);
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
        expect(await cache.get(_sha1), isNull);
      });

      test('updates lastAccessedAt and nothing else', () async {
        await _at(10, () => cache.put(_bytes([1, 2, 3]), sha256: _sha1));

        await _at(20, () => cache.get(_sha1));

        final descriptor = (await cache.head(_sha1))!;
        expect(descriptor.lastAccessedAt.toUtc(), _time(20));
        expect(descriptor.uploadedAt.toUtc(), _time(10));
      });
    });

    group('getStream', () {
      test('reads the whole blob or a range', () async {
        await cache.put(_bytes([1, 2, 3, 4, 5]), sha256: _sha1);

        expect(await _read(await cache.getStream(_sha1)), [1, 2, 3, 4, 5]);
        expect(await _read(await cache.getStream(_sha1, start: 1, end: 4)), [
          2,
          3,
          4,
        ]);
        expect(await _read(await cache.getStream(_sha1, start: 3)), [4, 5]);
        expect(await _read(await cache.getStream(_sha1, start: 5)), isEmpty);
      });

      test('returns null for a missing blob', () async {
        expect(await cache.getStream(_sha1), isNull);
      });

      test('throws a RangeError for a range outside the blob', () async {
        await cache.put(_bytes([1, 2, 3]), sha256: _sha1);

        await expectLater(cache.getStream(_sha1, start: -1), throwsRangeError);
        await expectLater(cache.getStream(_sha1, start: 4), throwsRangeError);
        await expectLater(cache.getStream(_sha1, end: 4), throwsRangeError);
        await expectLater(
          cache.getStream(_sha1, start: 2, end: 1),
          throwsRangeError,
        );
      });

      test('updates lastAccessedAt', () async {
        await _at(10, () => cache.put(_bytes([1, 2, 3]), sha256: _sha1));

        await _at(20, () async => _read(await cache.getStream(_sha1)));

        final descriptor = (await cache.head(_sha1))!;
        expect(descriptor.lastAccessedAt.toUtc(), _time(20));
      });
    });

    group('head', () {
      test('returns null for a missing blob', () async {
        expect(await cache.head(_sha1), isNull);
      });

      test('leaves lastAccessedAt as it was, as do the pins', () async {
        await _at(10, () => cache.put(_bytes([1, 2, 3]), sha256: _sha1));

        await _at(20, () async {
          await cache.head(_sha1);
          await cache.pin(_sha1, by: 'chat');
          await cache.pin(_sha1, by: 'profile');
          await cache.unpin(_sha1, by: 'chat');
          await cache.unpinAll('profile');
        });

        final descriptor = (await cache.head(_sha1))!;
        expect(descriptor.lastAccessedAt.toUtc(), _time(10));
      });
    });

    group('delete', () {
      test('removes the blob and tells whether it was there', () async {
        await cache.put(_bytes([9]), sha256: _sha1);

        expect(await cache.delete(_sha1), isTrue);
        expect(await cache.delete(_sha1), isFalse);
        expect(await cache.get(_sha1), isNull);
        expect(await cache.head(_sha1), isNull);
        expect(await cache.list(), isEmpty);
      });

      test('ignores the pins', () async {
        await cache.put(_bytes([1]), sha256: _sha1, pinBy: 'chat');
        await cache.pin(_sha1);

        expect(await cache.delete(_sha1), isTrue);
        expect(await cache.head(_sha1), isNull);
      });
    });

    group('pins', () {
      test('pin and unpin tell whether they changed something', () async {
        await cache.put(_bytes([1]), sha256: _sha1);

        expect(await cache.pin(_sha1), isTrue);
        expect((await cache.head(_sha1))!.pinnedBy, {
          BlossomCache.defaultHolder,
        });
        expect(await cache.pin(_sha1), isFalse, reason: 'already pinned');

        expect(await cache.unpin(_sha1), isTrue);
        expect((await cache.head(_sha1))!.pinned, isFalse);
        expect(await cache.unpin(_sha1), isFalse, reason: 'already unpinned');
      });

      test('pin and unpin return false for a missing blob', () async {
        expect(await cache.pin(_sha1), isFalse);
        expect(await cache.unpin(_sha1), isFalse);
        expect(await cache.head(_sha1), isNull);
      });

      test('a blob stays pinned until every holder releases it', () async {
        await cache.put(_bytes([1]), sha256: _sha1, pinBy: 'chat');

        expect(await cache.pin(_sha1, by: 'profile'), isTrue);
        expect(await cache.pin(_sha1, by: 'chat'), isFalse, reason: 'held');
        expect((await cache.head(_sha1))!.pinnedBy, {'chat', 'profile'});

        expect(await cache.unpin(_sha1, by: 'chat'), isTrue);
        expect((await cache.head(_sha1))!.pinnedBy, {'profile'});
        expect(await cache.unpin(_sha1, by: 'chat'), isFalse, reason: 'gone');

        expect(await cache.unpin(_sha1, by: 'profile'), isTrue);
        expect((await cache.head(_sha1))!.pinned, isFalse);
      });

      test('unpinAll releases one holder and counts the blobs', () async {
        await cache.put(_bytes([1]), sha256: _sha1, pinBy: 'alice');
        await cache.pin(_sha1, by: 'bob');
        await cache.put(_bytes([2]), sha256: _sha2, pinBy: 'alice');

        expect(await cache.unpinAll('alice'), 2);
        expect((await cache.head(_sha1))!.pinnedBy, {'bob'});
        expect((await cache.head(_sha2))!.pinned, isFalse);
        expect(await cache.unpinAll('alice'), 0);
      });
    });

    group('list', () {
      test('is empty for an empty cache', () async {
        expect(await cache.list(), isEmpty);
      });

      test('gives the descriptor of every blob, as head does', () async {
        await _at(
          10,
          () => cache.put(
            _bytes([1]),
            sha256: _sha1,
            type: 'text/plain',
            pinBy: 'chat',
          ),
        );
        await _at(20, () => cache.put(_bytes([2, 2]), sha256: _sha2));
        await _at(30, () => cache.get(_sha2));

        expect(
          (await cache.list()).map(_fields),
          unorderedEquals([
            {
              'sha256': _sha1,
              'size': 1,
              'type': 'text/plain',
              'uploadedAt': _time(10),
              'lastAccessedAt': _time(10),
              'pinnedBy': {'chat'},
            },
            {
              'sha256': _sha2,
              'size': 2,
              'type': null,
              'uploadedAt': _time(20),
              'lastAccessedAt': _time(30),
              'pinnedBy': <String>{},
            },
          ]),
        );
      });
    });

    group('clearAllLocalData', () {
      test('removes every blob, pinned ones included', () async {
        await cache.put(_bytes([1, 2, 3]), sha256: _sha1, pinBy: 'chat');
        await cache.put(_bytes([4, 5]), sha256: _sha2);

        await cache.clearAllLocalData();

        expect(await cache.list(), isEmpty);
        expect(await cache.get(_sha1), isNull);
        expect(await cache.head(_sha2), isNull);
      });

      test('does nothing on an empty cache', () async {
        await cache.clearAllLocalData();

        expect(await cache.list(), isEmpty);
      });

      test('leaves the cache usable', () async {
        await cache.put(_bytes([1]), sha256: _sha1);
        await cache.clearAllLocalData();

        await cache.put(_bytes([7]), sha256: _sha1);

        expect(await cache.get(_sha1), [7]);
      });
    });

    group('once reopened', () {
      Future<void> reopen() async => cache = await reopenCache!(cache);

      test('keeps the blobs and their descriptors', () async {
        await _at(
          10,
          () => cache.put(
            _bytes([1, 2, 3]),
            sha256: _sha1,
            type: 'image/png',
            pinBy: 'chat',
          ),
        );
        await _at(
          20,
          () => cache.putStream(
            Stream.fromIterable([
              [4],
              [5, 6],
            ]),
            sha256: _sha2,
            pinBy: 'profile',
          ),
        );
        await _at(30, () => cache.put(Uint8List(0)));
        await _at(40, () => cache.get(_sha1));
        await cache.pin(_sha1, by: 'profile');
        final before = (await cache.list()).map(_fields).toList();

        await reopen();

        expect((await cache.list()).map(_fields), unorderedEquals(before));
        expect(await cache.get(_sha1), [1, 2, 3]);
        expect(await _read(await cache.getStream(_sha2)), [4, 5, 6]);
        expect(await cache.get(_emptySha), isEmpty);
      });

      test('keeps the bytes that replaced others', () async {
        await _at(10, () => cache.put(_bytes([1]), sha256: _sha1));
        await _at(20, () => cache.put(_bytes([1, 2]), sha256: _sha1));

        await reopen();

        expect(await cache.get(_sha1), [1, 2]);
        expect((await cache.head(_sha1))!.uploadedAt.toUtc(), _time(20));
      });

      test('keeps what delete, unpin and unpinAll removed', () async {
        await cache.put(_bytes([1]), sha256: _sha1, pinBy: 'chat');
        await cache.put(_bytes([2]), sha256: _sha2, pinBy: 'chat');
        await cache.pin(_sha2, by: 'profile');
        await cache.pin(_sha2, by: 'drafts');
        await cache.delete(_sha1);
        await cache.unpin(_sha2, by: 'chat');
        await cache.unpinAll('profile');

        await reopen();

        expect(await cache.head(_sha1), isNull);
        expect((await cache.head(_sha2))!.pinnedBy, {'drafts'});
      });

      test('stays empty after clearAllLocalData', () async {
        await cache.put(_bytes([1]), sha256: _sha1, pinBy: 'chat');
        await cache.put(_bytes([2]), sha256: _sha2);
        await cache.clearAllLocalData();

        await reopen();

        expect(await cache.list(), isEmpty);
      });
    }, skip: reopenCache == null ? 'no reopenCache given' : false);
  });
}
