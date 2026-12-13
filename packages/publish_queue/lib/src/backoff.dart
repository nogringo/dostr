import 'dart:math';

/// Exponential backoff with jitter.
///
/// `attempts` is the number of failed attempts so far (0-indexed before the
/// first retry). The delay is drawn evenly between [initial] and the
/// exponential cap, itself at most [max].
Duration computeBackoff({
  required int attempts,
  required Duration initial,
  required Duration max,
  Random? random,
}) {
  if (attempts <= 0) return initial;
  final floor = initial.inMilliseconds.toDouble();
  final cap = min(floor * pow(2.0, attempts - 1), max.inMilliseconds);
  if (cap <= floor) return initial;
  final r = random ?? Random();
  return Duration(
    milliseconds: (floor + r.nextDouble() * (cap - floor)).toInt(),
  );
}
