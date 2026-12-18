import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Size of event ID in bytes (32 bytes = 64 hex chars)
const int idSize = 32;

/// Size of fingerprint in bytes
const int fingerprintSize = 16;

/// Mode constants
const int modeSkip = 0;
const int modeFingerprint = 1;
const int modeIdList = 2;

/// Reserved "infinity" timestamp. The spec reserves `2**64 - 1`, which does
/// not survive dart2js; this sentinel is the largest exactly representable
/// integer on both native and web, and never touches the wire (infinity is
/// always encoded as `0`).
const int infiniteTimestamp = 9007199254740991;

/// Encodes an integer as a varint (base-128, most significant digit first)
Uint8List encodeVarint(int value) {
  if (value < 0) {
    throw ArgumentError('Varint value must be non-negative');
  }

  if (value == 0) {
    return Uint8List.fromList([0]);
  }

  final bytes = <int>[];
  var remaining = value;

  while (remaining > 0) {
    bytes.insert(0, remaining % 128);
    remaining = remaining ~/ 128;
  }

  for (var i = 0; i < bytes.length - 1; i++) {
    bytes[i] |= 0x80;
  }

  return Uint8List.fromList(bytes);
}

/// Decodes a varint from bytes, returns (value, bytesConsumed). Throws a
/// [FormatException] for one that is truncated or too large.
(int value, int bytesConsumed) decodeVarint(Uint8List data, [int offset = 0]) {
  var value = 0;
  var bytesConsumed = 0;

  while (true) {
    if (offset + bytesConsumed >= data.length) {
      throw FormatException('Truncated varint', data, offset);
    }

    final byte = data[offset + bytesConsumed];
    bytesConsumed++;

    final digit = byte & 0x7F;
    if (value > (infiniteTimestamp - digit) ~/ 128) {
      throw FormatException(
        'Varint exceeds the supported integer range',
        data,
        offset,
      );
    }
    value = value * 128 + digit;

    if ((byte & 0x80) == 0) {
      return (value, bytesConsumed);
    }
  }
}

/// Calculates the fingerprint of a range: the first 16 bytes of
/// `SHA256(sum of the IDs mod 2^256, little-endian || varint(count))`.
Uint8List calculateFingerprint(List<Uint8List> ids) {
  final accumulator = Uint8List(idSize);
  for (final id in ids) {
    addId(accumulator, id);
  }
  return fingerprintOf(accumulator, ids.length);
}

void addId(Uint8List accumulator, Uint8List id) {
  var carry = 0;
  for (var i = 0; i < idSize; i++) {
    final sum = accumulator[i] + (i < id.length ? id[i] : 0) + carry;
    accumulator[i] = sum & 0xFF;
    carry = sum >> 8;
  }
}

Uint8List fingerprintOf(Uint8List accumulator, int count) {
  final digest = sha256.convert([...accumulator, ...encodeVarint(count)]);
  return Uint8List.fromList(digest.bytes.sublist(0, fingerprintSize));
}

/// Encodes a bound. Timestamps are delta encoded against [lastTimestamp],
/// which is the timestamp of the previously encoded bound in the same
/// message (0 at the start of every message).
Uint8List encodeBound(
  int timestamp,
  Uint8List idPrefix, {
  int lastTimestamp = 0,
}) {
  if (idPrefix.length > idSize) {
    throw ArgumentError('Bound ID prefix must be at most $idSize bytes');
  }

  final output = BytesBuilder();

  if (timestamp >= infiniteTimestamp) {
    output.addByte(0);
  } else {
    if (timestamp < lastTimestamp) {
      throw ArgumentError('Bound timestamps must be non-decreasing');
    }
    output.add(encodeVarint(timestamp - lastTimestamp + 1));
  }

  output.add(encodeVarint(idPrefix.length));
  output.add(idPrefix);

  return output.toBytes();
}

/// Decodes a bound. [lastTimestamp] is the timestamp of the previously
/// decoded bound in the same message (0 at the start of every message).
/// Throws a [FormatException] for a bound it cannot read.
(int timestamp, Uint8List idPrefix, int bytesConsumed) decodeBound(
  Uint8List data, [
  int offset = 0,
  int lastTimestamp = 0,
]) {
  var pos = offset;

  final (encodedTimestamp, timestampBytes) = decodeVarint(data, pos);
  pos += timestampBytes;

  final int timestamp;
  if (encodedTimestamp == 0) {
    timestamp = infiniteTimestamp;
  } else {
    timestamp = lastTimestamp + encodedTimestamp - 1;
    if (timestamp >= infiniteTimestamp) {
      throw FormatException('Bound timestamp out of range', data, offset);
    }
  }

  final (prefixLength, lengthBytes) = decodeVarint(data, pos);
  pos += lengthBytes;

  if (prefixLength > idSize) {
    throw FormatException(
      'Bound ID prefix too long: $prefixLength',
      data,
      offset,
    );
  }
  if (pos + prefixLength > data.length) {
    throw FormatException('Truncated bound ID prefix', data, offset);
  }

  final idPrefix = Uint8List.fromList(data.sublist(pos, pos + prefixLength));
  pos += prefixLength;

  return (timestamp, idPrefix, pos - offset);
}
