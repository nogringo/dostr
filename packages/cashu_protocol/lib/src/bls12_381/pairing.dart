import 'curve.dart';
import 'fields.dart';

// |x|, the parameter of the curve, which is negative
final _parameterBits = BigInt.parse(
  'd201000000010000',
  radix: 16,
).toRadixString(2).split('').map((bit) => bit == '1').toList();

/// Whether the product of e(P, Q) over [pairs] is one.
bool isPairingProductOne(List<(BlsG1, BlsG2)> pairs) {
  final f = _millerLoop([
    for (final (p, q) in pairs)
      if (!p.isInfinity && !q.isInfinity) (p.affine, q.affine),
  ]);

  // the easy part: f^((p^6 - 1)(p^2 + 1))
  final g = fp12Multiply(fp12Conjugate(f), fp12Inverse(f));
  final m = fp12Multiply(fp12Frobenius(fp12Frobenius(g)), g);

  // three times the hard part, (x - 1)^2 (x + p)(x^2 + p^2 - 1) + 3
  // (Hayashida, Hayasaka and Teruya, https://eprint.iacr.org/2020/875).
  // The cube is one only when the pairing is, as 3 does not divide r.
  final a = _powXMinusOne(_powXMinusOne(m));
  final b = fp12Multiply(_powX(a), fp12Frobenius(a));
  final c = fp12Multiply(
    fp12Multiply(_powX(_powX(b)), fp12Frobenius(fp12Frobenius(b))),
    fp12Conjugate(b),
  );
  final result = fp12Multiply(c, fp12Multiply(fp12Multiply(m, m), m));
  return result.indexed.every(
    (entry) => fp2.equals(entry.$2, fp12One[entry.$1]),
  );
}

Fp12Element _powX(Fp12Element a) {
  var result = a;
  for (final bit in _parameterBits.skip(1)) {
    result = fp12Multiply(result, result);
    if (bit) result = fp12Multiply(result, a);
  }
  return fp12Conjugate(result);
}

Fp12Element _powXMinusOne(Fp12Element a) =>
    fp12Multiply(_powX(a), fp12Conjugate(a));

typedef _AffineG1 = (FieldInteger, FieldInteger);
typedef _AffineG2 = (Fp2Element, Fp2Element);

// Without the final conjugation that the negative parameter calls for: it
// inverts every pairing, which does not change whether their product is one.
Fp12Element _millerLoop(List<(_AffineG1, _AffineG2)> pairs) {
  var f = fp12One;
  final points = [for (final (_, q) in pairs) q];

  void step(int i, _AffineG2 other, Fp2Element slope) {
    final (x, y) = points[i];
    f = fp12Multiply(f, _line(points[i], slope, pairs[i].$1));
    final x3 = fp2.subtract(fp2.subtract(fp2.square(slope), x), other.$1);
    points[i] = (x3, fp2.subtract(fp2.multiply(slope, fp2.subtract(x, x3)), y));
  }

  for (final bit in _parameterBits.skip(1)) {
    f = fp12Multiply(f, f);
    for (var i = 0; i < pairs.length; i++) {
      final (x, y) = points[i];
      final x2 = fp2.square(x);
      step(
        i,
        points[i],
        fp2.multiply(fp2.add(fp2.double(x2), x2), fp2.inverse(fp2.double(y))),
      );
      if (bit) {
        final q = pairs[i].$2;
        final (x, y) = points[i];
        step(
          i,
          q,
          fp2.multiply(
            fp2.subtract(q.$2, y),
            fp2.inverse(fp2.subtract(q.$1, x)),
          ),
        );
      }
    }
  }
  return f;
}

/// The line of [slope] through [t], untwisted by (x / w^2, y / w^3), at [p].
/// It is scaled by w^3, which the final exponentiation removes.
Fp12Element _line(_AffineG2 t, Fp2Element slope, _AffineG1 p) => [
  fp2.subtract(fp2.multiply(slope, t.$1), t.$2),
  fp2.zero,
  fp2.scale(slope, fp.negate(p.$1)),
  (p.$2, FieldInteger.zero),
  fp2.zero,
  fp2.zero,
];
