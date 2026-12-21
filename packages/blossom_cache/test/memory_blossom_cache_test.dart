import 'dart:typed_data';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:blossom_cache_test_suite/blossom_cache_test_suite.dart';
import 'package:test/test.dart';

Uint8List _blob(int byte, int size) =>
    Uint8List(size)..fillRange(0, size, byte);

Future<Set<String>> _shas(BlossomCache cache) async => {
  await for (final descriptor in cache.list()) descriptor.sha256,
};

void main() {
  runBlossomCacheTestSuite(
    name: 'MemoryBlossomCache',
    createCache: MemoryBlossomCache.new,
  );

  runBlossomCacheTestSuite(
    name: 'MemoryBlossomCache with maxBytes',
    createCache: () => MemoryBlossomCache(maxBytes: 1 << 20),
    createBoundedCache: (maxBytes) => MemoryBlossomCache(maxBytes: maxBytes),
  );

  group('MemoryBlossomCache', () {
    test('returns read-only bytes', () async {
      final cache = MemoryBlossomCache();
      final sha = (await cache.put(Uint8List.fromList([1, 2, 3]))).sha256;

      final read = (await cache.get(sha))!;

      expect(() => read[0] = 9, throwsUnsupportedError);
      expect(await cache.get(sha), [1, 2, 3]);
    });

    test('refuses a negative maxBytes', () {
      expect(() => MemoryBlossomCache(maxBytes: -1), throwsRangeError);
    });
  });

  group('MemoryBlossomCache with maxBytes', () {
    late MemoryBlossomCache cache;

    Future<String> put(int byte, int size, {String? pinBy}) async =>
        (await cache.put(_blob(byte, size), pinBy: pinBy)).sha256;

    test('evicts the least recently used blobs past maxBytes', () async {
      cache = MemoryBlossomCache(maxBytes: 10);
      await put(1, 4);
      final b = await put(2, 4);
      final c = await put(3, 4);

      expect(await _shas(cache), {b, c});
      expect(await cache.usage(), 8);
    });

    test('counts get and getStream as a use, but not head', () async {
      cache = MemoryBlossomCache(maxBytes: 12);
      final a = await put(1, 4);
      final b = await put(2, 4);
      final c = await put(3, 4);

      await cache.get(a);
      await cache.head(b);
      final d = await put(4, 4);
      expect(await _shas(cache), {a, c, d});

      await cache.getStream(c);
      final e = await put(5, 4);
      expect(await _shas(cache), {c, d, e});
    });

    test('putting a blob again counts as a use', () async {
      cache = MemoryBlossomCache(maxBytes: 8);
      final a = await put(1, 4);
      await put(2, 4);

      await put(1, 4);
      final c = await put(3, 4);

      expect(await _shas(cache), {a, c});
    });

    test('never evicts a pinned blob, even above maxBytes', () async {
      cache = MemoryBlossomCache(maxBytes: 4);
      final a = await put(1, 4, pinBy: 'chat');
      final b = await put(2, 4);
      expect(await _shas(cache), {a, b});

      final c = await put(3, 4);
      expect(await _shas(cache), {a, c});
    });

    test('keeps the blob just put until the next put', () async {
      cache = MemoryBlossomCache(maxBytes: 4);
      await put(1, 2);
      final big = await put(2, 8);
      expect(await _shas(cache), {big});

      final c = await put(3, 2);
      expect(await _shas(cache), {c});
    });

    test('evicts once unpin or unpinAll lets it', () async {
      cache = MemoryBlossomCache(maxBytes: 4);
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
        cache = MemoryBlossomCache(maxBytes: 8);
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
  });
}
