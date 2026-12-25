import 'package:dostr_blossom_url/dostr_blossom_url.dart';

/// Thrown when the bytes a server served do not hash to the sha256 that was
/// asked for, so they are not that blob.
class BlossomHashMismatchException implements Exception {
  /// the server that sent them, or the end of them when `getBlobStream` had
  /// the start from another server or from its `resumeFrom`: which part is
  /// wrong is not known then
  final BlossomServerUrl serverUrl;

  /// the sha256 that was asked for
  final String expected;

  /// the sha256 of the bytes that came instead
  final String actual;

  BlossomHashMismatchException({
    required this.serverUrl,
    required this.expected,
    required this.actual,
  });

  @override
  String toString() =>
      'BlossomHashMismatchException: $serverUrl served $actual for $expected';
}
