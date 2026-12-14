import 'dart:convert';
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

/// Hashes bytes given in chunks and gives the same key as [sha256Hex], for a
/// backend whose `putStream` stores the chunks as they arrive.
///
/// ```dart
/// final hash = Sha256HexSink();
/// await for (final chunk in bytes) {
///   hash.add(chunk);
///   await file.writeFrom(chunk);
/// }
/// final key = hash.close();
/// ```
class Sha256HexSink implements Sink<List<int>> {
  final _digest = _DigestSink();
  late final ByteConversionSink _input = sha256.startChunkedConversion(_digest);

  /// Adds the next chunk. Throws a [StateError] once [close] was called.
  @override
  void add(List<int> chunk) => _input.add(chunk);

  /// Returns the lowercase hex sha256 of every chunk added. Call it once.
  @override
  String close() {
    _input.close();
    return _digest.value.toString();
  }
}

class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest digest) => value = digest;

  @override
  void close() {}
}
