import 'field_integer_native.dart'
    if (dart.library.js_interop) 'field_integer_web.dart';

export 'field_integer_native.dart'
    if (dart.library.js_interop) 'field_integer_web.dart';

final _prime = BigInt.parse(
  '1a0111ea397fe69a4b1ba7b6434bacd764774b84f38512bf6730d2a0f6b0f624'
  '1eabfffeb153ffffb9feffffffffaaab',
  radix: 16,
);

/// The base field prime p.
final blsFieldPrime = FieldInteger.fromBigInt(_prime);

final _p = blsFieldPrime;
final _sqrtExponent = (_prime + BigInt.one) >> 2;
final _half = fp.inverse(fp.double(fp.one));

/// What the curve formulas need from a field.
abstract class Field<F> {
  const Field();

  F get zero;
  F get one;
  F add(F a, F b);
  F subtract(F a, F b);
  F multiply(F a, F b);
  F inverse(F a);
  bool equals(F a, F b);

  bool isZero(F a) => equals(a, zero);

  F square(F a) => multiply(a, a);
  F negate(F a) => subtract(zero, a);
  F double(F a) => add(a, a);
}

class Fp extends Field<FieldInteger> {
  const Fp();

  @override
  FieldInteger get zero => FieldInteger.zero;
  @override
  FieldInteger get one => FieldInteger.one;
  @override
  FieldInteger add(FieldInteger a, FieldInteger b) {
    final sum = a + b;
    return sum >= _p ? sum - _p : sum;
  }

  @override
  FieldInteger subtract(FieldInteger a, FieldInteger b) {
    final difference = a - b;
    return difference.isNegative ? difference + _p : difference;
  }

  @override
  FieldInteger multiply(FieldInteger a, FieldInteger b) => (a * b) % _p;
  @override
  FieldInteger inverse(FieldInteger a) => a.modInverse(_p);
  @override
  bool equals(FieldInteger a, FieldInteger b) => a.equals(b);

  /// null when [a] is not a square
  FieldInteger? sqrt(FieldInteger a) {
    final root = a.modPow(_sqrtExponent, _p);
    return square(root).equals(a) ? root : null;
  }
}

const fp = Fp();

/// c0 + c1 * u, with u^2 = -1.
typedef Fp2Element = (FieldInteger, FieldInteger);

class Fp2 extends Field<Fp2Element> {
  const Fp2();

  @override
  Fp2Element get zero => (FieldInteger.zero, FieldInteger.zero);
  @override
  Fp2Element get one => (FieldInteger.one, FieldInteger.zero);
  @override
  Fp2Element add(Fp2Element a, Fp2Element b) =>
      (fp.add(a.$1, b.$1), fp.add(a.$2, b.$2));
  @override
  Fp2Element subtract(Fp2Element a, Fp2Element b) =>
      (fp.subtract(a.$1, b.$1), fp.subtract(a.$2, b.$2));
  @override
  Fp2Element multiply(Fp2Element a, Fp2Element b) =>
      ((a.$1 * b.$1 - a.$2 * b.$2) % _p, (a.$1 * b.$2 + a.$2 * b.$1) % _p);
  @override
  Fp2Element inverse(Fp2Element a) {
    final norm = fp.inverse((a.$1 * a.$1 + a.$2 * a.$2) % _p);
    return (fp.multiply(a.$1, norm), fp.multiply(fp.negate(a.$2), norm));
  }

  @override
  bool equals(Fp2Element a, Fp2Element b) =>
      a.$1.equals(b.$1) && a.$2.equals(b.$2);

  Fp2Element conjugate(Fp2Element a) => (a.$1, fp.negate(a.$2));

  /// [a] times 1 + u, the w^6 of [Fp12Element].
  Fp2Element multiplyByXi(Fp2Element a) =>
      (fp.subtract(a.$1, a.$2), fp.add(a.$1, a.$2));

  Fp2Element scale(Fp2Element a, FieldInteger factor) =>
      (fp.multiply(a.$1, factor), fp.multiply(a.$2, factor));

  Fp2Element pow(Fp2Element a, BigInt exponent) {
    var result = one;
    for (var i = exponent.bitLength - 1; i >= 0; i--) {
      result = square(result);
      if ((exponent >> i).isOdd) result = multiply(result, a);
    }
    return result;
  }

  /// null when [a] is not a square
  Fp2Element? sqrt(Fp2Element a) {
    // with norm = |a|, x^2 = (c0 + norm) / 2 or (c0 - norm) / 2
    final norm = fp.sqrt((a.$1 * a.$1 + a.$2 * a.$2) % _p);
    if (norm == null) return null;
    for (final signedNorm in [norm, fp.negate(norm)]) {
      final x = fp.sqrt(fp.multiply(fp.add(a.$1, signedNorm), _half));
      if (x == null) continue;
      final y = x.isZero
          ? fp.sqrt(fp.negate(a.$1))
          : fp.multiply(a.$2, fp.inverse(fp.double(x)));
      if (y != null && equals(square((x, y)), a)) return (x, y);
    }
    return null;
  }
}

const fp2 = Fp2();

/// The coefficients of w^0 to w^5, with w^6 = 1 + u.
typedef Fp12Element = List<Fp2Element>;

final Fp12Element fp12One = [fp2.one, for (var i = 1; i < 6; i++) fp2.zero];

/// [b] may be sparse: its zero coefficients cost nothing.
Fp12Element fp12Multiply(Fp12Element a, Fp12Element b) {
  final real = List.filled(11, FieldInteger.zero);
  final imaginary = List.filled(11, FieldInteger.zero);
  for (var j = 0; j < 6; j++) {
    final (b0, b1) = b[j];
    if (b0.isZero && b1.isZero) continue;
    for (var i = 0; i < 6; i++) {
      final (a0, a1) = a[i];
      real[i + j] += a0 * b0 - a1 * b1;
      imaginary[i + j] += a0 * b1 + a1 * b0;
    }
  }
  for (var i = 0; i < 5; i++) {
    final (r, m) = (real[i + 6], imaginary[i + 6]);
    real[i] += r - m;
    imaginary[i] += r + m;
  }
  return [for (var i = 0; i < 6; i++) (real[i] % _p, imaginary[i] % _p)];
}

/// a^(p^6), which is the inverse of [a] once a^(p^6 + 1) = 1.
Fp12Element fp12Conjugate(Fp12Element a) => [
  for (final (i, c) in a.indexed) i.isOdd ? fp2.negate(c) : c,
];

final _frobeniusFactors = () {
  final base = fp2.pow((
    FieldInteger.one,
    FieldInteger.one,
  ), (_prime - BigInt.one) ~/ BigInt.from(6));
  final factors = [fp2.one];
  while (factors.length < 6) {
    factors.add(fp2.multiply(factors.last, base));
  }
  return factors;
}();

/// a^p
Fp12Element fp12Frobenius(Fp12Element a) => [
  for (final (i, c) in a.indexed)
    fp2.multiply(fp2.conjugate(c), _frobeniusFactors[i]),
];

Fp12Element fp12Inverse(Fp12Element a) {
  final conjugate = fp12Conjugate(a);
  // a * conjugate only has even powers of w: c0 + c1 * v + c2 * v^2
  final norm = fp12Multiply(a, conjugate);
  final (c0, c1, c2) = (norm[0], norm[2], norm[4]);
  final t0 = fp2.subtract(
    fp2.square(c0),
    fp2.multiplyByXi(fp2.multiply(c1, c2)),
  );
  final t1 = fp2.subtract(
    fp2.multiplyByXi(fp2.square(c2)),
    fp2.multiply(c0, c1),
  );
  final t2 = fp2.subtract(fp2.square(c1), fp2.multiply(c0, c2));
  final inverse = fp2.inverse(
    fp2.add(
      fp2.multiply(c0, t0),
      fp2.multiplyByXi(fp2.add(fp2.multiply(c2, t1), fp2.multiply(c1, t2))),
    ),
  );
  return fp12Multiply(conjugate, [
    fp2.multiply(t0, inverse),
    fp2.zero,
    fp2.multiply(t1, inverse),
    fp2.zero,
    fp2.multiply(t2, inverse),
    fp2.zero,
  ]);
}
