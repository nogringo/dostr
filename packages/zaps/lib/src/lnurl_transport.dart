/// Sends the requests of `Lnurl` to the LNURL servers.
abstract interface class LnurlTransport {
  /// The status and the body, decoded from UTF-8, that a GET of [url] answers.
  /// `Lnurl` reads them, errors included.
  ///
  /// Throws an [Exception] when there is no answer, or when it takes too long.
  Future<({int statusCode, String body})> get(Uri url);
}
