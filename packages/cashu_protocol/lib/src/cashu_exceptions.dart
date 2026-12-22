/// The errors a mint can answer with, by their code in
/// https://github.com/cashubtc/nuts/blob/main/error_codes.md
enum CashuErrorCode {
  proofVerificationFailed(10001),
  proofsAlreadySpent(11001),
  proofsPending(11002),
  outputsAlreadySigned(11003),
  outputsPending(11004),
  transactionNotBalanced(11005),
  amountOutsideOfLimit(11006),
  duplicateInputs(11007),
  duplicateOutputs(11008),
  multipleUnits(11009),
  inputsAndOutputsUnitMismatch(11010),
  amountlessInvoiceNotSupported(11011),
  invoiceAmountMismatch(11012),
  unitNotSupported(11013),
  maxInputsExceeded(11014),
  maxOutputsExceeded(11015),
  duplicateQuoteIds(11016),
  maxBatchSizeExceeded(11017),
  keysetUnknown(12001),
  keysetInactive(12002),
  keysetExpired(12003),
  quoteNotPaid(20001),
  quoteAlreadyIssued(20002),
  mintingDisabled(20003),
  lightningPaymentFailed(20004),
  quotePending(20005),
  invoiceAlreadyPaid(20006),
  quoteExpired(20007),
  mintSignatureInvalid(20008),
  quotePubkeyRequired(20009),
  clearAuthRequired(30001),
  clearAuthFailed(30002),
  blindAuthRequired(31001),
  blindAuthFailed(31002),
  blindAuthMaxAmountExceeded(31003),
  blindAuthRateLimitExceeded(31004);

  final int value;

  const CashuErrorCode(this.value);

  /// null when no error of the NUTs has this code
  static CashuErrorCode? fromValue(int value) =>
      values.where((code) => code.value == value).firstOrNull;
}

/// Thrown when a mint refuses a request.
class CashuMintException implements Exception {
  /// what was asked, such as "swap" or "melt"
  final String operation;

  final String mintUrl;
  final int statusCode;

  /// The code the mint gave, also when [error] does not know it. Null when the
  /// answer had none, such as one from a proxy.
  final int? code;

  /// the mint's own explanation, or the body of an answer that has none
  final String detail;

  CashuMintException({
    required this.operation,
    required this.mintUrl,
    required this.statusCode,
    required this.detail,
    this.code,
  });

  /// what [code] means, or null when it is missing or unknown
  CashuErrorCode? get error => switch (code) {
    final code? => CashuErrorCode.fromValue(code),
    null => null,
  };

  @override
  String toString() =>
      'CashuMintException: $operation refused by $mintUrl with status '
      '$statusCode${code == null ? '' : ', code $code'}: $detail';
}

/// Thrown when a signature is not one of the mint's published key.
class CashuInvalidSignatureException implements Exception {
  final String message;

  CashuInvalidSignatureException(this.message);

  @override
  String toString() => 'CashuInvalidSignatureException: $message';
}
