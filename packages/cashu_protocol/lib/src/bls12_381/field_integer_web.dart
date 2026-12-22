import 'dart:js_interop';

@JS('BigInt')
external JSBigInt _parse(String text);

/// The integer of `field_integer_native.dart` over the BigInt of JavaScript,
/// which is some thirty times faster here than the one of Dart in a browser.
extension type FieldInteger._(JSBigInt _value) implements Object {
  FieldInteger.fromBigInt(BigInt value) : this._(_parse('$value'));
  FieldInteger.parseHex(String hex) : this._(_parse('0x$hex'));

  static final zero = FieldInteger._(_parse('0'));
  static final one = FieldInteger._(_parse('1'));
  static final _two = FieldInteger._(_parse('2'));

  bool get isNegative => _value.lessThan(zero._value).toDart;
  bool get isOdd => !_remainder(_two).isZero;
  bool get isZero => equals(zero);
  bool equals(FieldInteger other) => _value.strictEquals(other._value).toDart;

  FieldInteger operator +(FieldInteger other) =>
      FieldInteger._(_value.add(other._value) as JSBigInt);
  FieldInteger operator -(FieldInteger other) =>
      FieldInteger._(_value.subtract(other._value) as JSBigInt);
  FieldInteger operator *(FieldInteger other) =>
      FieldInteger._(_value.multiply(other._value) as JSBigInt);

  // The remainder of JavaScript has the sign of the dividend.
  FieldInteger _remainder(FieldInteger other) =>
      FieldInteger._(_value.modulo(other._value) as JSBigInt);

  FieldInteger _quotient(FieldInteger other) =>
      FieldInteger._(_value.divide(other._value) as JSBigInt);

  /// Never negative.
  FieldInteger operator %(FieldInteger modulus) {
    final remainder = _remainder(modulus);
    return remainder.isNegative ? remainder + modulus : remainder;
  }

  bool operator >=(FieldInteger other) =>
      _value.greaterThanOrEqualTo(other._value).toDart;

  FieldInteger modPow(BigInt exponent, FieldInteger modulus) {
    final powers = [one, this % modulus];
    while (powers.length < 16) {
      powers.add(powers.last * powers[1] % modulus);
    }
    var result = one;
    for (final digit in exponent.toRadixString(16).codeUnits) {
      for (var i = 0; i < 4; i++) {
        result = result * result % modulus;
      }
      result = result * powers[digit < 58 ? digit - 48 : digit - 87] % modulus;
    }
    return result;
  }

  FieldInteger modInverse(FieldInteger modulus) {
    var (a, b) = (this % modulus, modulus);
    var (x, y) = (one, zero);
    while (!b.isZero) {
      final quotient = a._quotient(b);
      (a, b) = (b, a - quotient * b);
      (x, y) = (y, x - quotient * y);
    }
    if (!a.equals(one)) throw Exception('Not coprime');
    return x % modulus;
  }

  String toHex() => _HexString(_value).toText(16);
}

extension type _HexString(JSBigInt _) {
  @JS('toString')
  external String toText(int radix);
}
