import 'dart:typed_data';

import 'package:crypto/crypto.dart';

final _sha256Hex = RegExp(r'^[0-9a-f]{64}$');

/// Returns the lowercase hex sha256 of [bytes], the key of a blob in a
/// `BlossomCache`.
String sha256Hex(Uint8List bytes) => sha256.convert(bytes).toString();

/// Throws an [ArgumentError] unless [sha256] is 64 lowercase hex characters,
/// the form of every key of a `BlossomCache`.
void checkSha256Hex(String sha256) {
  if (!_sha256Hex.hasMatch(sha256)) {
    throw ArgumentError.value(
      sha256,
      'sha256',
      'is not a lowercase hex sha256',
    );
  }
}
