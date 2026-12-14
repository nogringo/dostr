import 'dart:convert';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:test/test.dart';

const _sha = '2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824';

BlobDescriptor _roundTrip(BlobDescriptor d) =>
    BlobDescriptor.fromMap(jsonDecode(jsonEncode(d.toMap())));

void main() {
  test('BlobDescriptor keeps storedAt in UTC', () {
    final local = DateTime.fromMicrosecondsSinceEpoch(1765620000123456);
    final d = BlobDescriptor(sha256: _sha, size: 1, storedAt: local);

    expect(d.storedAt.isUtc, isTrue);
    expect(d, BlobDescriptor(sha256: _sha, size: 1, storedAt: local.toUtc()));
  });

  group('BlobDescriptor.toMap/fromMap', () {
    test('round-trips through JSON with holders and microseconds', () {
      final d = BlobDescriptor(
        sha256: _sha,
        size: 42,
        type: 'image/png',
        storedAt: DateTime.utc(2026, 12, 13, 10, 0, 0, 0, 123),
        pinnedBy: {'chat', 'alice'},
      );

      expect(_roundTrip(d), d);
    });

    test('round-trips a descriptor without type or holders', () {
      final d = BlobDescriptor(
        sha256: _sha,
        size: 0,
        storedAt: DateTime.utc(2026, 12, 13),
      );

      final back = _roundTrip(d);

      expect(back, d);
      expect(back.type, isNull);
      expect(back.pinned, isFalse);
    });

    test('missing pinnedBy falls back to no holder', () {
      final d = BlobDescriptor.fromMap({
        'sha256': _sha,
        'size': 3,
        'storedAt': DateTime.utc(2026, 12, 13).microsecondsSinceEpoch,
      });

      expect(d.pinnedBy, isEmpty);
    });
  });
}
