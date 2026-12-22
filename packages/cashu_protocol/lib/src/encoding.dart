import 'dart:typed_data';

/// Throws a [FormatException] when [hex] is not whole bytes of hex.
Uint8List hexToBytes(String hex) {
  if (hex.length.isOdd) {
    throw FormatException('Hex string has an odd length', hex);
  }
  final bytes = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = _hexDigit(hex, 2 * i) << 4 | _hexDigit(hex, 2 * i + 1);
  }
  return bytes;
}

int _hexDigit(String hex, int index) {
  final digit = int.tryParse(hex[index], radix: 16);
  if (digit == null) throw FormatException('Invalid hex digit', hex, index);
  return digit;
}

String bytesToHex(List<int> bytes) =>
    bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

/// [value] in as few bytes as it takes, none for 0.
// Division, not shifts: shifts are 32-bit on the web.
List<int> minimalBigEndian(int value) {
  final bytes = <int>[];
  for (var rest = value; rest > 0; rest ~/= 256) {
    bytes.insert(0, rest % 256);
  }
  return bytes;
}
