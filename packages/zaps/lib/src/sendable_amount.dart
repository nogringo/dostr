import 'lnurl_exception.dart';
import 'lnurl_response.dart';

/// Throws a [LnurlAmountOutOfRangeException] when [server] does not take
/// [amountMsats].
void requireSendable(int amountMsats, LnurlResponse server) {
  final LnurlResponse(:minSendable, :maxSendable) = server;
  if ((minSendable != null && amountMsats < minSendable) ||
      (maxSendable != null && amountMsats > maxSendable)) {
    throw LnurlAmountOutOfRangeException(
      amountMsats,
      minSendable: minSendable,
      maxSendable: maxSendable,
    );
  }
}
