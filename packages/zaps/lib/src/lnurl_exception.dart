/// What a LNURL-pay server fails with, to give its limits or an invoice.
sealed class LnurlException implements Exception {
  const LnurlException();
}

/// Thrown when a server cannot be reached, or when its answer is not the one
/// of a LNURL-pay server.
final class LnurlRequestException extends LnurlException {
  /// the host that was asked, empty when the link has none
  final String host;

  /// what went wrong
  final Object cause;

  const LnurlRequestException(this.host, this.cause);

  @override
  String toString() => 'LnurlRequestException: no answer from "$host": $cause';
}

/// Thrown when a server answers with an error (LUD-06), such as an unknown
/// user.
final class LnurlRefusedException extends LnurlException {
  /// the server's own explanation, empty when it gave none
  final String reason;

  const LnurlRefusedException(this.reason);

  @override
  String toString() => 'LnurlRefusedException: $reason';
}

/// Thrown when an amount is not one the server takes. No invoice was asked.
final class LnurlAmountOutOfRangeException extends LnurlException {
  final int amountMsats;

  /// the least the server takes, null when it did not say
  final int? minSendable;

  /// the most the server takes, null when it did not say
  final int? maxSendable;

  const LnurlAmountOutOfRangeException(
    this.amountMsats, {
    this.minSendable,
    this.maxSendable,
  });

  @override
  String toString() =>
      'LnurlAmountOutOfRangeException: $amountMsats msats is not between '
      '${minSendable ?? 'any'} and ${maxSendable ?? 'any'}';
}

/// Thrown when a server issues an invoice of another amount than the one
/// asked for. It must not be paid.
final class LnurlInvoiceAmountException extends LnurlException {
  final int expectedMsats;

  /// the amount of the invoice, null when it has none that can be read
  final int? actualMsats;

  const LnurlInvoiceAmountException({
    required this.expectedMsats,
    required this.actualMsats,
  });

  @override
  String toString() =>
      'LnurlInvoiceAmountException: asked for $expectedMsats msats, the '
      'invoice is for ${actualMsats ?? 'no amount'}';
}
