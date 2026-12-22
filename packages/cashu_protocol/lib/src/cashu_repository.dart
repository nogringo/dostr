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
/// answer in time a `TimeoutException`, one whose connection fails the
/// `ClientException` of `package:http`, and an answer that does not follow the
/// NUTs a [FormatException].
///
/// After a `TimeoutException` or a `ClientException`, the mint may still have
/// done what was asked: keep the outputs, and make the same call again (NUT-19)
/// or use [restore].
abstract class CashuRepository {
  /// Sends [outputs] in their order, which the signatures follow: sort them by
  /// amount first (NUT-03) and unblind with the same order.
  ///
  /// The [proofs] of v3 keysets are signed with the private key they carry, or
  /// for locked ones with the [privateKeys] and [preimages] that unlock them. On
  /// older keysets, [privateKeys] sign for the proofs of a `CashuP2pk`. A proof
  /// that has a `witness` already keeps it.
  Future<List<CashuBlindedSignature>> swap({
    required String mintUrl,
    required List<CashuProof> proofs,
    required List<CashuBlindedMessage> outputs,
    List<String> privateKeys = const [],
    List<String> preimages = const [],
  });

  Future<List<CashuKeysetResponse>> getKeysets({required String mintUrl});

  Future<List<CashuKeysResponse>> getKeys({
    required String mintUrl,
    String? keysetId,
  });

  /// [amount] is required by 'bolt11', optional for 'bolt12' (NUT-25), and not
  /// part of an 'onchain' request (NUT-30).
  ///
  /// [quoteKeyCounter] is the derivation counter of [quoteKey], kept in the
  /// returned quote. Leave it out for a key that is not from the seed.
  Future<CashuQuote> getMintQuote({
    required String mintUrl,
    int? amount,
    required String unit,
    required String method,
    String description = '',
    required CashuKeypair quoteKey,
    int? quoteKeyCounter,
  });

  Future<CashuQuoteState> checkMintQuoteState({
    required String mintUrl,
    required String quoteId,
    required String method,
  });

  /// Fetches a single mint quote by id (NUT-20 GET quote).
  ///
  /// The mint only knows the public key, the `pubkey` of the returned quote. Its
  /// `quoteKey` and `quoteKeyCounter` are null: take them from the quote you
  /// stored, or derive the key of each counter until one matches.
  Future<CashuQuote> getMintQuoteByQuoteId({
    required String mintUrl,
    required String quoteId,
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
  /// [amount] is what to pay, for a method whose [request] does not tell, such
  /// as 'onchain' (NUT-30) \
  /// Returns a [CashuQuoteMelt] object containing the melt quote details.
  Future<CashuQuoteMelt> getMeltQuote({
    required String mintUrl,
    required String request,
    required String unit,
    required String method,
    int? amount,
  });

  /// [mintUrl] is the URL of the mint \
  /// [quoteId] is the ID of the melt quote \
  /// [method] is usually 'bolt11' \
  /// Returns a [CashuQuoteMelt] object containing the melt quote details.
  Future<CashuQuoteMelt> checkMeltQuoteState({
    required String mintUrl,
    required String quoteId,
    required String method,
  });

  /// [mintUrl] is the URL of the mint \
  /// [quoteId] is the ID of the melt quote \
  /// [proofs] is a list of [CashuProof] inputs \
  /// [outputs] is a list of blank! [CashuBlindedMessage] outputs \
  /// [quoteTotal] is `CashuQuoteMelt.total`, the amount of the quote plus its fee
  /// reserve. The proofs of v3 keysets sign it, so it is required with them \
  /// [feeIndex] is the one of the quote's `feeOptions` to pay with, required when
  /// it has some \
  /// [privateKeys] and [preimages] unlock the [proofs], as in [swap] \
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
    int? feeIndex,
    List<String> privateKeys = const [],
    List<String> preimages = const [],
  });

  Future<CashuMintInfo> getMintInfo({required String mintUrl});

  /// The state of each of [proofPubkeys], the `Y` of the proofs, in their order
  /// (NUT-07). Throws a [FormatException] when the mint answers for others.
  Future<List<CashuTokenStateResponse>> checkTokenState({
    required List<String> proofPubkeys,
    required String mintUrl,
  });

  /// [mintUrl] is the URL of the mint \
  /// [outputs] is a list of [CashuBlindedMessage] to restore \
  /// Returns a tuple of (outputs, signatures) - the matched blinded messages and their signatures.
  /// According to NUT-09, the response includes both outputs (with amounts filled in) and signatures.
  /// The mint leaves out the outputs it never signed: unblind the rest with
  /// `CashuBdhke.unblindRestored`.
  /// This endpoint is used for wallet restoration (NUT-09).
  Future<(List<CashuBlindedMessage>, List<CashuBlindedSignature>)> restore({
    required String mintUrl,
    required List<CashuBlindedMessage> outputs,
  });
}
