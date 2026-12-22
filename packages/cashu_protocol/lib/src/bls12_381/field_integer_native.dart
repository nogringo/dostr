/// An integer of the field arithmetic. `field_integer_web.dart` has the same
/// one over the BigInt of JavaScript.
///
/// Compare with [equals]: `==` is that of the representation.
extension type const FieldInteger._(BigInt _value) implements Object {
  const FieldInteger.fromBigInt(this._value);
  FieldInteger.parseHex(String hex) : _value = BigInt.parse(hex, radix: 16);

  static final zero = FieldInteger._(BigInt.zero);
  static final one = FieldInteger._(BigInt.one);

  bool get isNegative => _value.isNegative;
  bool get isOdd => _value.isOdd;
  bool get isZero => _value == BigInt.zero;
  bool equals(FieldInteger other) => _value == other._value;

  FieldInteger operator +(FieldInteger other) =>
      FieldInteger._(_value + other._value);
  FieldInteger operator -(FieldInteger other) =>
      FieldInteger._(_value - other._value);
  FieldInteger operator *(FieldInteger other) =>
      FieldInteger._(_value * other._value);

  /// Never negative.
  FieldInteger operator %(FieldInteger modulus) =>
      FieldInteger._(_value % modulus._value);
  bool operator >=(FieldInteger other) => _value >= other._value;

  FieldInteger modPow(BigInt exponent, FieldInteger modulus) =>
      FieldInteger._(_value.modPow(exponent, modulus._value));
  FieldInteger modInverse(FieldInteger modulus) =>
      FieldInteger._(_value.modInverse(modulus._value));

  String toHex() => _value.toRadixString(16);
}
