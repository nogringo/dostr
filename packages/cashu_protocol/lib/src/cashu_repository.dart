import 'cashu_keypair.dart';
import 'entities/cashu_blinded_message.dart';
import 'entities/cashu_blinded_signature.dart';
import 'entities/cashu_keyset.dart';
import 'entities/cashu_melt_response.dart';
import 'entities/cashu_mint_info.dart';
import 'entities/cashu_proof.dart';
import 'entities/cashu_quote.dart';
import 'entities/cashu_quote_melt.dart';
import 'entities/cashu_token_state_response.dart';

/// The mint API: keys, quotes, mint, melt, swap, proof states and restore.
///
/// A request the mint refuses throws a `CashuMintException`, one it does not
/// answer in time a `TimeoutException`, and an answer that does not follow the
/// NUTs a [FormatException].
abstract class CashuRepository {
  /// Sends [outputs] in their order, which the signatures follow: sort them by
  /// amount first (NUT-03) and unblind with the same order.
  ///
  /// The [proofs] of v3 keysets are signed with the private key of their
  /// `spendInfo`. Those with spending conditions need their `witness` set.
  Future<List<CashuBlindedSignature>> swap({
    required String mintUrl,
    required List<CashuProof> proofs,
    required List<CashuBlindedMessage> outputs,
  });

  Future<List<CashuKeysetResponse>> getKeysets({required String mintUrl});

  Future<List<CashuKeysResponse>> getKeys({
    required String mintUrl,
    String? keysetId,
  });

  Future<CashuQuote> getMintQuote({
    required String mintUrl,
    required int amount,
    required String unit,
    required String method,
    String description = '',
    required CashuKeypair quoteKey,
    required int quoteKeyCounter,
  });

  Future<CashuQuoteState> checkMintQuoteState({
    required String mintUrl,
    required String quoteID,
    required String method,
  });

  /// Fetches a single mint quote by id (NUT-20 GET quote).
  ///
  /// The returned quote's `quoteKey.publicKey` is the pubkey the mint locked
  /// the quote to (empty when the mint does not lock quotes). The private key
  /// and counter are unknown and are left blank (`-1`).
  Future<CashuQuote> getMintQuoteByQuoteId({
    required String mintUrl,
    required String quoteID,
    required String method,
  });

  /// [amountIssued] is what the mint already issued for the quote, its
  /// `amountIssued`. Outputs on v3 keysets sign it, and older ones ignore it.
  Future<List<CashuBlindedSignature>> mintTokens({
    required String mintUrl,
    required String quote,
    required List<CashuBlindedMessage> blindedMessagesOutputs,
    required String method,
    required CashuKeypair quoteKey,
    int amountIssued = 0,
  });

  /// [mintUrl] is the URL of the mint \
  /// [request] is usually a lightning invoice \
  /// [unit] is usually 'sat' \
  /// [method] is usually 'bolt11' \
  /// Returns a [CashuQuoteMelt] object containing the melt quote details.
  Future<CashuQuoteMelt> getMeltQuote({
    required String mintUrl,
    required String request,
    required String unit,
    required String method,
  });

  /// [mintUrl] is the URL of the mint \
  /// [quoteID] is the ID of the melt quote \
  /// [method] is usually 'bolt11' \
  /// Returns a [CashuQuoteMelt] object containing the melt quote details.
  Future<CashuQuoteMelt> checkMeltQuoteState({
    required String mintUrl,
    required String quoteID,
    required String method,
  });

  /// [mintUrl] is the URL of the mint \
  /// [quoteId] is the ID of the melt quote \
  /// [proofs] is a list of [CashuProof] inputs \
  /// [outputs] is a list of blank! [CashuBlindedMessage] outputs \
  /// [quoteTotal] is the amount of the quote plus its fee reserve. The proofs of
  /// v3 keysets sign it, so it is required with them \
  /// Returns a [CashuMeltResponse] object containing the melt response details.
  ///
  /// The answer can take as long as the payment. When it gets lost,
  /// [checkMeltQuoteState] has the preimage and the change too.
  Future<CashuMeltResponse> meltTokens({
    required String mintUrl,
    required String quoteId,
    required List<CashuProof> proofs,
    required List<CashuBlindedMessage> outputs,
    required String method,
    int? quoteTotal,
  });

  Future<CashuMintInfo> getMintInfo({required String mintUrl});

  Future<List<CashuTokenStateResponse>> checkTokenState({
    required List<String> proofPubkeys,
    required String mintUrl,
  });

  /// [mintUrl] is the URL of the mint \
  /// [outputs] is a list of [CashuBlindedMessage] to restore \
  /// Returns a tuple of (outputs, signatures) - the matched blinded messages and their signatures.
  /// According to NUT-09, the response includes both outputs (with amounts filled in) and signatures.
  /// This endpoint is used for wallet restoration (NUT-09).
  Future<(List<CashuBlindedMessage>, List<CashuBlindedSignature>)> restore({
    required String mintUrl,
    required List<CashuBlindedMessage> outputs,
  });
}
