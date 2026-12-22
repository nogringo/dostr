import 'dart:math';

import 'package:dostr_cashu_protocol/src/bls12_381/fields.dart';
import 'package:test/test.dart';

// The web has its own arithmetic: it has to agree with the BigInt of Dart.
void main() {
  final p = BigInt.parse(blsFieldPrime.toHex(), radix: 16);
  final modulus = blsFieldPrime;
  final random = Random(1);
  final values = [
    BigInt.zero,
    BigInt.one,
    BigInt.two,
    p - BigInt.one,
    for (var i = 0; i < 20; i++)
      BigInt.parse(
            [
              for (var j = 0; j < 96; j++) random.nextInt(16).toRadixString(16),
            ].join(),
            radix: 16,
          ) %
          p,
  ];

  void same(FieldInteger actual, BigInt expected) =>
      expect(actual.toHex(), expected.toRadixString(16));

  test('adds, subtracts, multiplies and reduces', () {
    for (final a in values) {
      for (final b in values) {
        final (x, y) = (FieldInteger.fromBigInt(a), FieldInteger.fromBigInt(b));
        same((x + y) % modulus, (a + b) % p);
        same((x - y) % modulus, (a - b) % p);
        same((x * y) % modulus, (a * b) % p);
        same((x - y * y) % modulus, (a - b * b) % p);
        expect((x - y).isNegative, a < b);
        expect(x >= y, a >= b);
        expect(x.equals(y), a == b);
      }
    }
  });

  test('reads hex, parity and zero', () {
    for (final a in values) {
      final x = FieldInteger.parseHex(a.toRadixString(16).padLeft(96, '0'));
      same(x, a);
      expect(x.isOdd, a.isOdd);
      expect(x.isZero, a == BigInt.zero);
    }
  });

  test('raises to a power and inverts', () {
    for (final a in values) {
      final x = FieldInteger.fromBigInt(a);
      for (final e in [BigInt.zero, BigInt.one, BigInt.from(0xabc), a]) {
        same(x.modPow(e, modulus), a.modPow(e, p));
      }
      if (a != BigInt.zero) same(x.modInverse(modulus), a.modInverse(p));
    }
    expect(() => FieldInteger.zero.modInverse(modulus), throwsException);
  });
}
