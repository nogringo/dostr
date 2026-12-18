/// Thrown when a read given a `maxBytes` is served more bytes than that, or
/// when the server says it will be.
class BlossomBlobTooLargeException implements Exception {
  /// the url that was read
  final Uri url;

  /// the most bytes the read took
  final int maxBytes;

  /// the size the server said the body has, null when it was only found too
  /// large as it came
  final int? contentLength;

  BlossomBlobTooLargeException({
    required this.url,
    required this.maxBytes,
    this.contentLength,
  });

  @override
  String toString() =>
      'BlossomBlobTooLargeException: $url serves '
      '${contentLength ?? 'more than $maxBytes'} bytes, and the read takes '
      '$maxBytes at most';
}
