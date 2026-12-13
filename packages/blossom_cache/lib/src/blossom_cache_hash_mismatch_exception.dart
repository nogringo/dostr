/// Thrown by `BlossomCache.put` and `BlossomCache.putStream` when the bytes do
/// not hash to the sha256 the caller gave, so they are not that blob.
class BlossomCacheHashMismatchException implements Exception {
  /// The sha256 the caller gave.
  final String expected;

  /// The sha256 of the bytes.
  final String actual;

  BlossomCacheHashMismatchException({
    required this.expected,
    required this.actual,
  });

  @override
  String toString() =>
      'BlossomCacheHashMismatchException: the bytes hash to $actual, not '
      '$expected';
}
