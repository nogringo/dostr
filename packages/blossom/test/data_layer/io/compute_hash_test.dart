import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dostr_blossom/src/data_layer/io/file_io_platform.dart';
import 'package:test/test.dart';

void main() {
  final fileIO = createFileIO();

  Uint8List bytes(int length) =>
      Uint8List.fromList([for (var i = 0; i < length; i++) i % 251]);

  // 1 MiB is where the native hash moves to another isolate
  for (final length in [0, 3, 1024 * 1024 - 1, 1024 * 1024, 3 * 1024 * 1024]) {
    test('computeHash gives the sha256 of $length bytes', () async {
      final data = bytes(length);

      expect(await fileIO.computeHash(data), sha256.convert(data).toString());
    });
  }

  test('computeHash hashes a view, not the buffer under it', () async {
    final view = Uint8List.sublistView(bytes(64), 8, 24);

    expect(await fileIO.computeHash(view), sha256.convert(view).toString());
  });
}
