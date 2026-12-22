/// The base field prime p.
final blsFieldPrime = BigInt.parse(
  '1a0111ea397fe69a4b1ba7b6434bacd764774b84f38512bf6730d2a0f6b0f624'
  '1eabfffeb153ffffb9feffffffffaaab',
  radix: 16,
);

final _p = blsFieldPrime;
final _sqrtExponent = (_p + BigInt.one) >> 2;
final _two = BigInt.two;

/// What the curve formulas need from a field.
abstract class Field<F> {
  const Field();

  F get zero;
  F get one;
  F add(F a, F b);
  F subtract(F a, F b);
  F multiply(F a, F b);
  F inverse(F a);

  F square(F a) => multiply(a, a);
  F negate(F a) => subtract(zero, a);
  F double(F a) => add(a, a);
}

class Fp extends Field<BigInt> {
  const Fp();

  @override
  BigInt get zero => BigInt.zero;
  @override
  BigInt get one => BigInt.one;
  @override
  BigInt add(BigInt a, BigInt b) {
    final sum = a + b;
    return sum >= _p ? sum - _p : sum;
  }

  @override
  BigInt subtract(BigInt a, BigInt b) {
    final difference = a - b;
    return difference.isNegative ? difference + _p : difference;
  }

  @override
  BigInt multiply(BigInt a, BigInt b) => (a * b) % _p;
  @override
  BigInt inverse(BigInt a) => a.modInverse(_p);

  /// null when [a] is not a square
  BigInt? sqrt(BigInt a) {
    final root = a.modPow(_sqrtExponent, _p);
    return square(root) == a ? root : null;
  }
}

const fp = Fp();

/// c0 + c1 * u, with u^2 = -1.
typedef Fp2Element = (BigInt, BigInt);

class Fp2 extends Field<Fp2Element> {
  const Fp2();

  @override
  Fp2Element get zero => (BigInt.zero, BigInt.zero);
  @override
  Fp2Element get one => (BigInt.one, BigInt.zero);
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

  Fp2Element conjugate(Fp2Element a) => (a.$1, fp.negate(a.$2));

  /// [a] times 1 + u, the w^6 of [Fp12Element].
  Fp2Element multiplyByXi(Fp2Element a) =>
      (fp.subtract(a.$1, a.$2), fp.add(a.$1, a.$2));

  Fp2Element scale(Fp2Element a, BigInt factor) =>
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
    final half = fp.inverse(_two);
    for (final signedNorm in [norm, fp.negate(norm)]) {
      final x = fp.sqrt(fp.multiply(fp.add(a.$1, signedNorm), half));
      if (x == null) continue;
      final y = x == BigInt.zero
          ? fp.sqrt(fp.negate(a.$1))
          : fp.multiply(a.$2, fp.inverse(fp.double(x)));
      if (y != null && square((x, y)) == a) return (x, y);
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
  final real = List.filled(11, BigInt.zero);
  final imaginary = List.filled(11, BigInt.zero);
  for (var j = 0; j < 6; j++) {
    final (b0, b1) = b[j];
    if (b0 == BigInt.zero && b1 == BigInt.zero) continue;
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
    BigInt.one,
    BigInt.one,
  ), (_p - BigInt.one) ~/ BigInt.from(6));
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
