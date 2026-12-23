// BIP-173 bech32, without its limit of 90 characters, which LUD-01 lifts.
// Copied from dostr_nip19, which keeps it internal.

const _charset = 'qpzry9x8gf2tvdw0s3jn54khce6mua7l';
const _checksumLength = 6;
const _generator = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3];

/// [bytes] as a bech32 string starting with [prefix].
String encodeBech32(String prefix, List<int> bytes) {
  final data = _toFiveBits(bytes);
  final polymod =
      _polymod([
        ..._expandPrefix(prefix),
        ...data,
        ...List.filled(_checksumLength, 0),
      ]) ^
      1;
  final checksum = [
    for (var i = 0; i < _checksumLength; i++)
      (polymod >> 5 * (_checksumLength - 1 - i)) & 31,
  ];
  final characters = [...data, ...checksum].map((value) => _charset[value]);
  return '${prefix}1${characters.join()}';
}

/// The bytes of the bech32 string [input], ignoring case, or null when it is
/// not one that starts with [prefix].
List<int>? decodeBech32(String prefix, String input) {
  final lowercase = input.toLowerCase();
  if (!lowercase.startsWith('${prefix}1')) return null;
  final data = [
    for (final character in lowercase.substring(prefix.length + 1).split(''))
      _charset.indexOf(character),
  ];
  if (data.length < _checksumLength ||
      data.contains(-1) ||
      _polymod([..._expandPrefix(prefix), ...data]) != 1) {
    return null;
  }
  return _toBytes(data.sublist(0, data.length - _checksumLength));
}

int _polymod(List<int> values) {
  var checksum = 1;
  for (final value in values) {
    final top = checksum >> 25;
    checksum = ((checksum & 0x1ffffff) << 5) ^ value;
    for (var i = 0; i < _generator.length; i++) {
      if ((top >> i) & 1 == 1) checksum ^= _generator[i];
    }
  }
  return checksum;
}

List<int> _expandPrefix(String prefix) => [
  for (final unit in prefix.codeUnits) unit >> 5,
  0,
  for (final unit in prefix.codeUnits) unit & 31,
];

List<int> _toFiveBits(List<int> bytes) {
  var accumulator = 0;
  var bits = 0;
  final result = <int>[];
  for (final byte in bytes) {
    accumulator = ((accumulator << 8) | byte) & 0xfff;
    bits += 8;
    while (bits >= 5) {
      bits -= 5;
      result.add((accumulator >> bits) & 31);
    }
  }
  if (bits > 0) result.add((accumulator << (5 - bits)) & 31);
  return result;
}

List<int> _toBytes(List<int> fiveBits) {
  var accumulator = 0;
  var bits = 0;
  final result = <int>[];
  for (final value in fiveBits) {
    accumulator = ((accumulator << 5) | value) & 0xfff;
    bits += 5;
    if (bits >= 8) {
      bits -= 8;
      result.add((accumulator >> bits) & 0xff);
    }
  }
  return result;
}
