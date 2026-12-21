import 'dart:io';
import 'dart:typed_data';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:blossom_cache_sembast/blossom_cache_sembast.dart';
import 'package:blossom_cache_test_suite/blossom_cache_test_suite.dart';
import 'package:clock/clock.dart';
import 'package:path/path.dart' as p;
import 'package:sembast/sembast_io.dart';
import 'package:test/test.dart';

final _hello = Uint8List.fromList('hello'.codeUnits);
final _world = Uint8List.fromList('world'.codeUnits);
final _helloSha = sha256Hex(_hello);
final _worldSha = sha256Hex(_world);

late Directory _root;
late Database _db;

String get _dbPath => p.join(_root.path, 'app.db');
String get _blobs => p.join(_root.path, 'blobs');

Future<SembastBlossomCache> _create({String? storeName, int? maxBytes}) async {
  final root = _root = await Directory.systemTemp.createTemp(
    'blossom_cache_sembast_',
  );
  addTearDown(() => root.delete(recursive: true));
  _db = await databaseFactoryIo.openDatabase(_dbPath);
  addTearDown(() => _db.close());
  return SembastBlossomCache.open(
    _db,
    directory: _blobs,
    storeName: storeName ?? SembastBlossomCache.defaultStoreName,
    maxBytes: maxBytes,
  );
}

Future<SembastBlossomCache> _reopen({int? maxBytes}) async {
  await _db.close();
  _db = await databaseFactoryIo.openDatabase(_dbPath);
  return SembastBlossomCache.open(_db, directory: _blobs, maxBytes: maxBytes);
}

/// Writes a blob as `FileBlossomCache` of blossom_cache 0.5.1 stored it.
Future<void> _putLegacy(
  Uint8List bytes, {
  required DateTime uploadedAt,
  required DateTime lastAccessedAt,
  List<String> pinnedBy = const [],
}) async {
  final sha = sha256Hex(bytes);
  await stringMapStoreFactory.store('blossom_meta').record(sha).put(_db, {
    'sha256': sha,
    'size': bytes.length,
    'type': 'text/plain',
    'uploadedAt': uploadedAt.millisecondsSinceEpoch,
    'lastAccessedAt': lastAccessedAt.millisecondsSinceEpoch,
    'pinnedBy': pinnedBy,
  });
  await Directory(_blobs).create();
  await _file(sha).writeAsBytes(bytes);
}

DateTime _time(int seconds) =>
    DateTime.utc(2026).add(Duration(seconds: seconds));

Uint8List _blob(int byte, int size) =>
    Uint8List(size)..fillRange(0, size, byte);

Future<Set<String>> _shas(BlossomCache cache) async => {
  await for (final descriptor in cache.list()) descriptor.sha256,
};

File _file(String name) => File(p.join(_blobs, name));

Future<Set<String>> _files() async => {
  await for (final entity in Directory(_blobs).list()) p.basename(entity.path),
};

/// Puts a directory in place of the file of a blob, which no system deletes
/// as a file.
Future<void> _makeUndeletable(String sha) async {
  await _file(sha).delete();
  await Directory(_file(sha).path).create();
}

Future<void> _makeDeletable(String sha) async {
  await Directory(_file(sha).path).delete();
  await _file(sha).create();
}

Stream<List<int>> _failing() async* {
  yield 'he'.codeUnits;
  throw StateError('offline');
}

void main() {
  runBlossomCacheTestSuite(
    name: 'SembastBlossomCache',
    createCache: _create,
    reopenCache: (_) => _reopen(),
  );

  runBlossomCacheTestSuite(
    name: 'SembastBlossomCache with maxBytes',
    createCache: () => _create(maxBytes: 1 << 20),
    reopenCache: (_) => _reopen(maxBytes: 1 << 20),
    createBoundedCache: (maxBytes) => _create(maxBytes: maxBytes),
  );

  group('SembastBlossomCache', () {
    test('keeps each blob in a file named by its sha256', () async {
      final cache = await _create();

      await cache.put(_hello);
      await cache.putStream(Stream.value(_world));

      expect(await _files(), {_helloSha, _worldSha});
      expect(await _file(_helloSha).readAsBytes(), _hello);
      expect(await _file(_worldSha).readAsBytes(), _world);
    });

    test('deleteUnpinned deletes the files of the blobs it removes', () async {
      final cache = await _create();
      await cache.put(_hello, pinBy: 'chat');
      await cache.put(_world);

      await cache.deleteUnpinned();

      expect(await _files(), {_helloSha});
    });

    test('delete leaves a blob whose file cannot be deleted', () async {
      final cache = await _create();
      await cache.put(_hello);
      await _makeUndeletable(_helloSha);

      await expectLater(
        cache.delete(_helloSha),
        throwsA(isA<FileSystemException>()),
      );
      expect(await _shas(cache), {_helloSha});
      expect(await cache.usage(), 5);

      await _makeDeletable(_helloSha);
      expect(await cache.delete(_helloSha), isTrue);
      expect(await cache.usage(), 0);
    });

    for (final (name, clear) in [
      ('deleteUnpinned', (BlossomCache cache) => cache.deleteUnpinned()),
      ('clearAllLocalData', (BlossomCache cache) => cache.clearAllLocalData()),
    ]) {
      test('$name removes the other blobs when a file cannot be deleted, '
          'then throws', () async {
        final cache = await _create();
        final shas = [
          for (var i = 0; i < 3; i++) (await cache.put(_blob(i, 4))).sha256,
        ]..sort();
        await _makeUndeletable(shas[1]);

        await expectLater(clear(cache), throwsA(isA<FileSystemException>()));
        expect(await _shas(cache), {shas[1]});
        expect(await _files(), {shas[1]});
        expect(await cache.usage(), 4);

        await _makeDeletable(shas[1]);
        await clear(cache);
        expect(await _shas(cache), isEmpty);
        expect(await _files(), isEmpty);
      });
    }

    test('leaves no temporary file behind', () async {
      final cache = await _create();
      await cache.put(_hello);

      await expectLater(
        cache.put(_world, sha256: _helloSha),
        throwsA(isA<BlossomCacheHashMismatchException>()),
      );
      await expectLater(
        cache.putStream(Stream.value(_world), sha256: _helloSha),
        throwsA(isA<BlossomCacheHashMismatchException>()),
      );
      await expectLater(cache.putStream(_failing()), throwsStateError);
      await cache.put(_hello, pinBy: 'chat');
      await cache.putStream(Stream.value(_hello));

      expect(await _files(), {_helloSha});
    });

    test(
      'drops on open the files and descriptors that lost each other',
      () async {
        final cache = await _create();
        final kept = await cache.put(Uint8List.fromList('kept'.codeUnits));
        await cache.put(_hello);
        await cache.put(_world);
        final orphan = sha256Hex(Uint8List.fromList('orphan'.codeUnits));

        await _file(_helloSha).delete();
        await _file(_worldSha).writeAsBytes('wor'.codeUnits);
        await _file(orphan).writeAsString('orphan');
        await _file('0123abcd.tmp').writeAsString('he');
        await _file('notes.txt').writeAsString('mine');
        final reopened = await _reopen();

        expect((await reopened.list().toList()).map((d) => d.sha256), [
          kept.sha256,
        ]);
        expect(await _files(), {kept.sha256, 'notes.txt'});
      },
    );

    test(
      'opens with the files it cannot delete, and deletes them on a later open',
      () async {
        final cache = await _create();
        await cache.put(_hello);
        final orphan = sha256Hex(Uint8List.fromList('orphan'.codeUnits));
        await _file(orphan).writeAsString('orphan');
        await _file('0123abcd.tmp').writeAsString('he');
        // A directory without write permission refuses to delete its files.
        await Process.run('chmod', ['555', _blobs]);
        addTearDown(() => Process.run('chmod', ['755', _blobs]));

        final reopened = await _reopen();

        expect(await _shas(reopened), {_helloSha});
        expect(await reopened.get(_helloSha), _hello);
        expect(await reopened.get(orphan), isNull);
        expect(await reopened.usage(), 5);
        expect(await _files(), {_helloSha, orphan, '0123abcd.tmp'});

        await Process.run('chmod', ['755', _blobs]);
        await _reopen();
        expect(await _files(), {_helloSha});
      },
      testOn: 'posix',
    );

    test('writes the file again for a blob whose file is gone', () async {
      final cache = await _create();
      await cache.put(_hello, type: 'text/plain', pinBy: 'chat');
      await _file(_helloSha).delete();

      await cache.put(_hello);

      expect(await cache.get(_helloSha), _hello);
      final descriptor = (await cache.head(_helloSha))!;
      expect(descriptor.type, 'text/plain');
      expect(descriptor.pinnedBy, {'chat'});
    });

    test('keeps its descriptors in its own store', () async {
      final cache = await _create(storeName: 'blobs_a');
      final other = stringMapStoreFactory.store('other');
      await other.record('x').put(_db, {'kept': true});

      await cache.put(_hello);
      expect(await stringMapStoreFactory.store('blobs_a').count(_db), 1);

      await cache.clearAllLocalData();
      expect(await stringMapStoreFactory.store('blobs_a').count(_db), 0);
      expect(await other.record('x').get(_db), {'kept': true});
    });

    test('opens the cache of a FileBlossomCache of 0.5.1', () async {
      await _create();
      final storedAt = DateTime.utc(2026, 3, 1, 12, 30);
      await _putLegacy(
        _hello,
        uploadedAt: storedAt,
        lastAccessedAt: storedAt,
        pinnedBy: ['chat'],
      );

      final cache = await _reopen();

      expect(
        await cache.head(_helloSha),
        CachedBlob(
          sha256: _helloSha,
          size: 5,
          type: 'text/plain',
          storedAt: storedAt,
          pinnedBy: {'chat'},
        ),
      );
      expect(await cache.get(_helloSha), _hello);
      expect(await cache.unpin(_helloSha, by: 'chat'), isTrue);
    });
  });

  group('SembastBlossomCache with maxBytes', () {
    late SembastBlossomCache cache;
    var seconds = 0;

    setUp(() => seconds = 0);

    // A second after the previous call, so the order of use is the order of
    // the calls.
    Future<T> next<T>(Future<T> Function() call) =>
        withClock(Clock.fixed(_time(++seconds)), call);

    Future<String> put(int byte, int size, {String? pinBy}) async =>
        (await next(() => cache.put(_blob(byte, size), pinBy: pinBy))).sha256;

    test('evicts the least recently used blobs, files included', () async {
      cache = await _create(maxBytes: 10);
      await put(1, 4);
      final b = await put(2, 4);
      final c = await put(3, 4);

      expect(await _shas(cache), {b, c});
      expect(await _files(), {b, c});
    });

    test('counts get and getStream as a use, but not head', () async {
      cache = await _create(maxBytes: 12);
      final a = await put(1, 4);
      final b = await put(2, 4);
      final c = await put(3, 4);

      await next(() => cache.get(a));
      await next(() => cache.head(b));
      final d = await put(4, 4);
      expect(await _shas(cache), {a, c, d});

      await next(() async => (await cache.getStream(c))!.drain<void>());
      final e = await put(5, 4);
      expect(await _shas(cache), {c, d, e});
    });

    test('never evicts a pinned blob, even above maxBytes', () async {
      cache = await _create(maxBytes: 4);
      final a = await put(1, 4, pinBy: 'chat');
      final b = await put(2, 4);
      expect(await _shas(cache), {a, b});

      final c = await put(3, 4);
      expect(await _shas(cache), {a, c});
    });

    test('keeps the blob just put until the next put', () async {
      cache = await _create(maxBytes: 4);
      await put(1, 2);
      final big = await put(2, 8);
      expect(await _shas(cache), {big});

      final c = await put(3, 2);
      expect(await _shas(cache), {c});
    });

    test('evicts the next blobs when a file cannot be deleted', () async {
      cache = await _create(maxBytes: 12);
      final a = await put(1, 4);
      final b = await put(2, 4);
      final c = await put(3, 4);
      await _makeUndeletable(b);

      final d = await put(4, 8);
      expect(await _shas(cache), {b, d});
      expect(await _files(), {b, d});
      expect(await cache.usage(), 12);
      expect(await cache.get(a), isNull);
      expect(await cache.get(c), isNull);

      await _makeDeletable(b);
      final e = await put(5, 4);
      expect(await _shas(cache), {d, e});
      expect(await cache.usage(), 12);
    });

    test('evicts a blob once unpinned by its last use', () async {
      cache = await _create(maxBytes: 12);
      final a = await put(1, 4);
      final b = await put(2, 4, pinBy: 'chat');
      final c = await put(3, 4);
      await next(() => cache.get(a));
      await next(() => cache.unpin(b, by: 'chat'));

      final d = await put(4, 4);
      expect(await _shas(cache), {a, c, d});

      final e = await put(5, 4);
      expect(await _shas(cache), {a, d, e});
    });

    test('evicts once unpin or unpinAll lets it', () async {
      cache = await _create(maxBytes: 4);
      final a = await put(1, 4, pinBy: 'chat');
      final b = await put(2, 4, pinBy: 'chat');

      await cache.unpin(a, by: 'chat');
      expect(await _shas(cache), {b});

      final c = await put(3, 4, pinBy: 'drafts');
      expect(await _shas(cache), {b, c});

      await cache.unpinAll('chat');
      expect(await _shas(cache), {c});
    });

    test(
      'frees the size of what delete and clearAllLocalData remove',
      () async {
        cache = await _create(maxBytes: 8);
        final a = await put(1, 4);
        final b = await put(2, 4);

        await cache.delete(a);
        final c = await put(3, 4);
        expect(await _shas(cache), {b, c});

        await cache.clearAllLocalData();
        final d = await put(4, 4);
        final e = await put(5, 4);
        expect(await _shas(cache), {d, e});
      },
    );

    test('remembers the uses once reopened', () async {
      cache = await _create(maxBytes: 8);
      final a = await put(1, 4);
      await put(2, 4);
      await next(() => cache.get(a));

      cache = await _reopen(maxBytes: 8);
      final c = await put(3, 4);

      expect(await _shas(cache), {a, c});
    });

    test('evicts on open past a lower maxBytes', () async {
      cache = await _create();
      await put(1, 4);
      final b = await put(2, 4);
      final c = await put(3, 4);

      cache = await _reopen(maxBytes: 8);

      expect(await _shas(cache), {b, c});
      expect(await _files(), {b, c});
    });

    test('records no read without maxBytes', () async {
      cache = await _create();
      final a = await put(1, 4);
      final b = await put(2, 4);
      await next(() => cache.get(a));

      cache = await _reopen(maxBytes: 4);

      expect(await _shas(cache), {b});
    });

    test(
      'evicts the blobs of a FileBlossomCache by their last access',
      () async {
        await _create();
        await _putLegacy(
          _hello,
          uploadedAt: _time(1),
          lastAccessedAt: _time(5),
        );
        await _putLegacy(
          _world,
          uploadedAt: _time(2),
          lastAccessedAt: _time(3),
        );

        cache = await _reopen(maxBytes: 5);

        expect(await _shas(cache), {_helloSha});
      },
    );

    test('refuses a negative maxBytes', () async {
      await _create();

      await expectLater(
        SembastBlossomCache.open(_db, directory: _blobs, maxBytes: -1),
        throwsRangeError,
      );
    });
  });
}
