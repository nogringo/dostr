import 'dart:typed_data';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:test/test.dart';

void main() {
  group('Sha256HexSink', () {
    test('gives the sha256Hex of the chunks joined', () {
      final hash = Sha256HexSink()
        ..add('he'.codeUnits)
        ..add(const [])
        ..add('llo'.codeUnits);

      expect(hash.close(), sha256Hex(Uint8List.fromList('hello'.codeUnits)));
    });

    test('gives the sha256 of no bytes without a chunk', () {
      expect(
        Sha256HexSink().close(),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
    });

    test('refuses a chunk once closed', () {
      final hash = Sha256HexSink()..close();

      expect(() => hash.add([1]), throwsStateError);
    });
  });
}
