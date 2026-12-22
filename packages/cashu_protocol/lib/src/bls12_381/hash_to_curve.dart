import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../encoding.dart';
import 'curve.dart';
import 'fields.dart';
import 'isogeny_constants.dart';

final _dst = utf8.encode('CASHU_BLS12_381_G1_XMD:SHA-256_SSWU_RO_');

final _a = FieldInteger.parseHex(
  '144698a3b8e9433d693a02c96d4982b0ea985383ee66a8d8e8981aefd881ac98'
  '936f8da0e0f97f5cf428082d584c1d',
);
final _b = FieldInteger.parseHex(
  '12e2908d11688030018b12e8753eee3b2016c1f0f24f4070a0b9c14fcef35ef5'
  '5a23215a316ceaa5d1cc48e98e172be0',
);
final _z = FieldInteger.parseHex('b');
final _cofactor = BigInt.parse('d201000000010001', radix: 16);

List<FieldInteger> _parseAll(List<String> hex) => [
  for (final value in hex) FieldInteger.parseHex(value),
];
final _xNumerator = _parseAll(xNumerator);
final _xDenominator = _parseAll(xDenominator);
final _yNumerator = _parseAll(yNumerator);
final _yDenominator = _parseAll(yDenominator);

/// hash_to_curve_G1 of NUT-00, the BLS12381G1_XMD:SHA-256_SSWU_RO_ suite of
/// RFC 9380 with the domain separation tag of Cashu.
BlsG1 hashToCurveG1(List<int> message) {
  final uniform = _expandMessage(message, 128);
  return (_mapToCurve(_toField(uniform.sublist(0, 64))) +
          _mapToCurve(_toField(uniform.sublist(64)))) *
      _cofactor;
}

// expand_message_xmd, RFC 9380 section 5.3.1
List<int> _expandMessage(List<int> message, int length) {
  final dstPrime = [..._dst, _dst.length];
  final b0 = sha256.convert([
    ...List.filled(64, 0),
    ...message,
    length >> 8,
    length & 0xff,
    0,
    ...dstPrime,
  ]).bytes;
  final uniform = <int>[];
  var block = List.filled(32, 0);
  for (var i = 1; uniform.length < length; i++) {
    block = sha256.convert([
      for (var j = 0; j < 32; j++) b0[j] ^ block[j],
      i,
      ...dstPrime,
    ]).bytes;
    uniform.addAll(block);
  }
  return uniform;
}

FieldInteger _toField(List<int> bytes) =>
    FieldInteger.parseHex(bytesToHex(bytes)) % blsFieldPrime;

// Simplified SWU, RFC 9380 section 6.6.2, then the isogeny to the curve
BlsG1 _mapToCurve(FieldInteger u) {
  final zu2 = fp.multiply(_z, fp.square(u));
  final t = fp.add(fp.square(zu2), zu2);
  var x = t.isZero
      ? fp.multiply(_b, fp.inverse(fp.multiply(_z, _a)))
      : fp.multiply(
          fp.multiply(fp.negate(_b), fp.inverse(_a)),
          fp.add(FieldInteger.one, fp.inverse(t)),
        );
  var y = fp.sqrt(_curveEquation(x));
  if (y == null) {
    x = fp.multiply(zu2, x);
    y = fp.sqrt(_curveEquation(x))!;
  }
  if (u.isOdd != y.isOdd) y = fp.negate(y);

  final denominators = fp.inverse(
    fp.multiply(_evaluate(_xDenominator, x), _evaluate(_yDenominator, x)),
  );
  return BlsG1.unchecked(
    fp.multiply(
      _evaluate(_xNumerator, x),
      fp.multiply(denominators, _evaluate(_yDenominator, x)),
    ),
    fp.multiply(
      fp.multiply(y, _evaluate(_yNumerator, x)),
      fp.multiply(denominators, _evaluate(_xDenominator, x)),
    ),
  );
}

FieldInteger _curveEquation(FieldInteger x) =>
    (x * x * x + _a * x + _b) % blsFieldPrime;

FieldInteger _evaluate(List<FieldInteger> coefficients, FieldInteger x) =>
    coefficients.fold(
      FieldInteger.zero,
      (sum, coefficient) => (sum * x + coefficient) % blsFieldPrime,
    );
