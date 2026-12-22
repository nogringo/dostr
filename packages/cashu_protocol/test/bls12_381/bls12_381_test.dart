import 'dart:convert';

import 'package:dostr_cashu_protocol/dostr_cashu_protocol.dart';
import 'package:dostr_cashu_protocol/src/bls12_381/curve.dart';
import 'package:dostr_cashu_protocol/src/bls12_381/hash_to_curve.dart';
import 'package:dostr_cashu_protocol/src/bls12_381/pairing.dart';
import 'package:test/test.dart';

String hex(BlsPoint<Object, dynamic> point) =>
    CashuTools.bytesToHex(point.toBytes());

void main() {
  // https://github.com/cashubtc/nuts/blob/main/tests/00-tests.md
  final y = hashToCurveG1(utf8.encode('test_message'));
  final k = BlsG2.generator * BigInt.two;
  final c = y * BigInt.two;
  final three = BigInt.from(3);

  test('the round trip of NUT-00', () {
    expect(
      hex(y),
      '860d58e5aeda1376185436ed96412313424cc079e056d1dab595e6db4c2c9685'
      'fec7da052c8db68d88985b75a42388ad',
    );
    expect(
      hex(k),
      'aa4edef9c1ed7f729f520e47730a124fd70662a904ba1074728114d1031e1572'
      'c6c886f6b57ec72a6178288c47c335771638533957d540a9d2370f17cc7ed586'
      '3bc0b995b8825e0ee1ea1e1e4d00dbae81f14b0bf3611b78c952aacab827a053',
    );
    final blinded = y * three;
    expect(
      hex(blinded),
      '8e88c5f6a93f653784a66b033a00e52128499e18b095c2a56f080d1c2a937ffc'
      '9ef4600804a48d087bbd1f662f6b068f',
    );
    expect(
      hex((blinded * BigInt.two) * three.modInverse(blsOrder)),
      'b7a4881059133fd91a8753600d9a5e524c65d6224f6fe2d5aef9e59f1507fdad'
      '90b3b4d48ee46da5c8dfaa0b88e28b69',
    );
    expect(hex(c), hex((blinded * BigInt.two) * three.modInverse(blsOrder)));
  });

  test('the pairing equality holds for the right key only', () {
    bool holds(BlsG1 signature, BlsG2 key) =>
        isPairingProductOne([(-signature, BlsG2.generator), (y, key)]);

    expect(holds(c, k), isTrue);
    expect(holds(c, BlsG2.generator * three), isFalse);
    expect(holds(c + y, k), isFalse);
    expect(isPairingProductOne([(y, k)]), isFalse);
  });

  test('the pairing is bilinear', () {
    final a = BigInt.parse('123456789abcdef0123456789abcdef', radix: 16);
    final b = BigInt.parse('fedcba9876543210fedcba987654321', radix: 16);
    expect(
      isPairingProductOne([
        (y * a, BlsG2.generator * b),
        (-(y * (a * b % blsOrder)), BlsG2.generator),
      ]),
      isTrue,
    );
  });

  group('decoding', () {
    test('reads back what it encodes', () {
      for (var i = 1; i < 6; i++) {
        final p = y * BigInt.from(i);
        final q = k * BigInt.from(i);
        expect(BlsG1.fromBytes(p.toBytes()), p);
        expect(BlsG1.fromBytes((-p).toBytes()), -p);
        expect(BlsG2.fromBytes(q.toBytes()), q);
        expect(BlsG2.fromBytes((-q).toBytes()), -q);
      }
    });

    test('refuses the point at infinity', () {
      expect(BlsG1.fromBytes([0xc0, ...List.filled(47, 0)]), isNull);
      expect(BlsG2.fromBytes([0xc0, ...List.filled(95, 0)]), isNull);
    });

    test('refuses an uncompressed flag and a wrong length', () {
      final bytes = y.toBytes();
      expect(BlsG1.fromBytes([bytes[0] & 0x7f, ...bytes.skip(1)]), isNull);
      expect(BlsG1.fromBytes(bytes.sublist(1)), isNull);
      expect(BlsG2.fromBytes(bytes), isNull);
    });

    test('refuses an x that is not below p', () {
      expect(BlsG1.fromBytes([0x9f, ...List.filled(47, 0xff)]), isNull);
    });

    test('refuses a point of the curve outside of the subgroup', () {
      // x = 0, y = 2, of order 3
      expect(BlsG1.fromBytes([0x80, ...List.filled(47, 0)]), isNull);
      // the first x of G2 that is on the curve
      for (var x = 0; x < 20; x++) {
        expect(BlsG2.fromBytes([0x80, ...List.filled(94, 0), x]), isNull);
      }
    });
  });
}
