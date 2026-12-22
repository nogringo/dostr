import 'lnurl_exception.dart';
import 'lnurl_response.dart';

/// Reaches the LNURL-pay servers for `Lnurl`.
///
/// Both methods throw a [LnurlRefusedException] when the server answers with
/// an error, and a [LnurlRequestException] when it cannot be reached or does
/// not answer as expected.
abstract class LnurlTransport {
  /// What the LNURL-pay server at [lnurl] answers.
  Future<LnurlResponse> requestLnurlResponse(String lnurl);

  /// The JSON object that [callbacklink] answers.
  Future<Map<String, dynamic>> fetchInvoice(String callbacklink);
}
