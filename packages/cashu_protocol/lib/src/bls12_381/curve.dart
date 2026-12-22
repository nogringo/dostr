import 'dart:typed_data';

import '../encoding.dart';
import 'fields.dart';

/// The order r of G1 and G2: a scalar is between 1 and r - 1.
final blsOrder = BigInt.parse(
  '73eda753299d7d483339d80809a1d80553bda402fffe5bfeffffffff00000001',
  radix: 16,
);

final _p = blsFieldPrime;
final _four = FieldInteger.parseHex('4');

/// A point of y^2 = x^3 + b in Jacobian coordinates. None of the arithmetic
/// runs in constant time.
sealed class BlsPoint<F, P extends BlsPoint<F, P>> {
  final F _x;
  final F _y;
  final F _z;

  BlsPoint(this._x, this._y, this._z);

  Field<F> get _field;
  P get _self;
  P _point(F x, F y, F z);

  bool get isInfinity => _field.isZero(_z);

  /// Throws a [StateError] on the point at infinity.
  late final (F x, F y) affine = _toAffine();

  (F, F) _toAffine() {
    if (isInfinity) {
      throw StateError('The point at infinity has no coordinates');
    }
    if (_field.equals(_z, _field.one)) return (_x, _y);
    final inverse = _field.inverse(_z);
    final inverse2 = _field.square(inverse);
    return (
      _field.multiply(_x, inverse2),
      _field.multiply(_y, _field.multiply(inverse2, inverse)),
    );
  }

  P operator -() => _point(_x, _field.negate(_y), _z);

  // dbl-2009-l, https://hyperelliptic.org/EFD/g1p/auto-shortw-jacobian-0.html
  P doubled() {
    final f = _field;
    final a = f.square(_x);
    final b = f.square(_y);
    final c = f.square(b);
    final d = f.double(f.subtract(f.square(f.add(_x, b)), f.add(a, c)));
    final e = f.add(f.double(a), a);
    final x3 = f.subtract(f.square(e), f.double(d));
    return _point(
      x3,
      f.subtract(
        f.multiply(e, f.subtract(d, x3)),
        f.double(f.double(f.double(c))),
      ),
      f.double(f.multiply(_y, _z)),
    );
  }

  // add-1998-cmo-2, same source
  P operator +(P other) {
    if (isInfinity) return other;
    if (other.isInfinity) return _self;
    final f = _field;
    final z1z1 = f.square(_z);
    final z2z2 = f.square(other._z);
    final u1 = f.multiply(_x, z2z2);
    final h = f.subtract(f.multiply(other._x, z1z1), u1);
    final s1 = f.multiply(_y, f.multiply(z2z2, other._z));
    final r = f.subtract(f.multiply(other._y, f.multiply(z1z1, _z)), s1);
    if (f.isZero(h)) {
      return f.isZero(r) ? doubled() : _point(f.one, f.one, f.zero);
    }
    final hh = f.square(h);
    final hhh = f.multiply(h, hh);
    final v = f.multiply(u1, hh);
    final x3 = f.subtract(f.subtract(f.square(r), hhh), f.double(v));
    return _point(
      x3,
      f.subtract(f.multiply(r, f.subtract(v, x3)), f.multiply(s1, hhh)),
      f.multiply(f.multiply(_z, other._z), h),
    );
  }

  /// [scalar] is not reduced modulo [blsOrder], as a point outside of the
  /// prime order subgroup has another order.
  P operator *(BigInt scalar) {
    if (scalar.isNegative) throw ArgumentError.value(scalar, 'scalar');
    final multiples = [_point(_field.one, _field.one, _field.zero), _self];
    while (multiples.length < 16) {
      multiples.add(multiples.last + _self);
    }
    var result = multiples.first;
    for (final digit in scalar.toRadixString(16).split('')) {
      result = result.doubled().doubled().doubled().doubled();
      result += multiples[int.parse(digit, radix: 16)];
    }
    return result;
  }

  bool get _isInSubgroup => (this * blsOrder).isInfinity;

  /// The compressed encoding.
  Uint8List toBytes();

  @override
  bool operator ==(Object other) =>
      other is BlsPoint<F, P> &&
      (isInfinity
          ? other.isInfinity
          : !other.isInfinity &&
                _field.equals(affine.$1, other.affine.$1) &&
                _field.equals(affine.$2, other.affine.$2));

  @override
  int get hashCode => isInfinity ? 0 : Object.hashAll(toBytes());
}

final class BlsG1 extends BlsPoint<FieldInteger, BlsG1> {
  BlsG1._(super.x, super.y, super.z);

  /// The caller checks that the point is on the curve.
  BlsG1.unchecked(FieldInteger x, FieldInteger y)
    : super(x, y, FieldInteger.one);

  /// The point that [bytes] encode, or null when they are not the canonical
  /// compressed encoding of a point of G1 other than the point at infinity.
  static BlsG1? fromBytes(List<int> bytes) {
    final header = _parseHeader(bytes, 48);
    if (header == null) return null;
    final (sign, x) = (header.sign, _toInteger(header.bytes));
    if (x >= _p) return null;
    final root = fp.sqrt((x * x * x + _four) % _p);
    if (root == null) return null;
    final point = BlsG1.unchecked(
      x,
      _isLarge(root) == sign ? root : fp.negate(root),
    );
    return point._isInSubgroup ? point : null;
  }

  @override
  Field<FieldInteger> get _field => fp;
  @override
  BlsG1 get _self => this;
  @override
  BlsG1 _point(FieldInteger x, FieldInteger y, FieldInteger z) =>
      BlsG1._(x, y, z);

  @override
  Uint8List toBytes() {
    final (x, y) = affine;
    return _withHeader(_toBytes(x), _isLarge(y));
  }
}

final class BlsG2 extends BlsPoint<Fp2Element, BlsG2> {
  BlsG2._(super.x, super.y, super.z);

  static final generator = BlsG2._(
    (
      FieldInteger.parseHex(
        '024aa2b2f08f0a91260805272dc51051c6e47ad4fa403b02b4510b647ae3d177'
        '0bac0326a805bbefd48056c8c121bdb8',
      ),
      FieldInteger.parseHex(
        '13e02b6052719f607dacd3a088274f65596bd0d09920b61ab5da61bbdc7f5049'
        '334cf11213945d57e5ac7d055d042b7e',
      ),
    ),
    (
      FieldInteger.parseHex(
        '0ce5d527727d6e118cc9cdc6da2e351aadfd9baa8cbdd3a76d429a695160d12c'
        '923ac9cc3baca289e193548608b82801',
      ),
      FieldInteger.parseHex(
        '0606c4a02ea734cc32acd2b02bc28b99cb3e287e85a763af267492ab572e99ab'
        '3f370d275cec1da1aaa9075ff05f79be',
      ),
    ),
    fp2.one,
  );

  /// The point that [bytes] encode, or null when they are not the canonical
  /// compressed encoding of a point of G2 other than the point at infinity.
  static BlsG2? fromBytes(List<int> bytes) {
    final header = _parseHeader(bytes, 96);
    if (header == null) return null;
    final x = (
      _toInteger(header.bytes.sublist(48)),
      _toInteger(header.bytes.sublist(0, 48)),
    );
    if (x.$1 >= _p || x.$2 >= _p) return null;
    final root = fp2.sqrt(
      fp2.add(fp2.multiply(fp2.square(x), x), (_four, _four)),
    );
    if (root == null) return null;
    final point = BlsG2._(
      x,
      _isLargeFp2(root) == header.sign ? root : fp2.negate(root),
      fp2.one,
    );
    return point._isInSubgroup ? point : null;
  }

  @override
  Field<Fp2Element> get _field => fp2;
  @override
  BlsG2 get _self => this;
  @override
  BlsG2 _point(Fp2Element x, Fp2Element y, Fp2Element z) => BlsG2._(x, y, z);

  @override
  Uint8List toBytes() {
    final (x, y) = affine;
    return _withHeader(
      Uint8List.fromList([..._toBytes(x.$2), ..._toBytes(x.$1)]),
      _isLargeFp2(y),
    );
  }
}

// The three top bits: compressed, infinity, and y larger than -y.
({bool sign, List<int> bytes})? _parseHeader(List<int> bytes, int length) {
  if (bytes.length != length || bytes[0] & 0xc0 != 0x80) return null;
  return (
    sign: bytes[0] & 0x20 != 0,
    bytes: [bytes[0] & 0x1f, ...bytes.skip(1)],
  );
}

Uint8List _withHeader(Uint8List bytes, bool sign) =>
    bytes..[0] |= sign ? 0xa0 : 0x80;

// y > -y, that is 2y > p, which is odd
bool _isLarge(FieldInteger y) => y + y >= _p;

bool _isLargeFp2(Fp2Element y) => y.$2.isZero ? _isLarge(y.$1) : _isLarge(y.$2);

FieldInteger _toInteger(List<int> bytes) =>
    FieldInteger.parseHex(bytesToHex(bytes));

Uint8List _toBytes(FieldInteger value) =>
    hexToBytes(value.toHex().padLeft(96, '0'));
