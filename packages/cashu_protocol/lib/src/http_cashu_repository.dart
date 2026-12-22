import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'cashu_exceptions.dart';
import 'cashu_keypair.dart';
import 'cashu_p2pk.dart';
import 'cashu_repository.dart';
import 'cashu_tools.dart';
import 'cashu_transaction.dart';
import 'entities/cashu_blinded_message.dart';
import 'entities/cashu_blinded_signature.dart';
import 'entities/cashu_keyset.dart';
import 'entities/cashu_melt_response.dart';
import 'entities/cashu_mint_info.dart';
import 'entities/cashu_proof.dart';
import 'entities/cashu_quote.dart';
import 'entities/cashu_quote_melt.dart';
import 'entities/cashu_token_state_response.dart';
import 'keyset_version.dart';

const _headers = {'Content-Type': 'application/json'};

const Duration defaultCashuNetworkTimeout = Duration(seconds: 10);

/// [CashuRepository] over HTTP.
class HttpCashuRepository implements CashuRepository {
  final http.Client client;

  /// How long every request but [meltTokens] waits for the mint.
  final Duration networkTimeout;

  /// How long [meltTokens] waits. Without one, the default, it waits until the
  /// mint answers: that is when the payment settles, which can take long
  /// (NUT-05).
  final Duration? meltTimeout;

  HttpCashuRepository({
    required this.client,
    this.networkTimeout = defaultCashuNetworkTimeout,
    this.meltTimeout,
  });

  // The URL of a received token can end with a slash.
  static Uri _url(String mintUrl, String path) =>
      Uri.parse('${mintUrl.replaceFirst(RegExp(r'/+$'), '')}/v1/$path');

  /// GETs [path], or POSTs [body] to it, and gives the answer to [parse].
  Future<T> _request<T>({
    required String operation,
    required String mintUrl,
    required String path,
    required T Function(Map<String, dynamic> json) parse,
    Map<String, Object?>? body,
  }) => _requestWithin(
    networkTimeout,
    operation: operation,
    mintUrl: mintUrl,
    path: path,
    parse: parse,
    body: body,
  );

  /// Waits until the mint answers when [timeout] is null.
  Future<T> _requestWithin<T>(
    Duration? timeout, {
    required String operation,
    required String mintUrl,
    required String path,
    required T Function(Map<String, dynamic> json) parse,
    Map<String, Object?>? body,
  }) async {
    final url = _url(mintUrl, path);
    var request = body == null
        ? client.get(url, headers: _headers)
        : client.post(url, body: jsonEncode(body), headers: _headers);
    if (timeout != null) {
      request = request.timeout(
        timeout,
        onTimeout: () => throw TimeoutException(
          'No answer from the mint at $mintUrl to $operation',
          timeout,
        ),
      );
    }

    final response = await request;
    if (response.statusCode != 200) {
      throw _refusal(operation, mintUrl, response);
    }
    try {
      return parse(jsonDecode(response.body) as Map<String, dynamic>);
    } on TypeError catch (error) {
      throw FormatException(
        'Invalid answer from the mint at $mintUrl to $operation: $error',
        response.body,
      );
    }
  }

  static CashuMintException _refusal(
    String operation,
    String mintUrl,
    http.Response response,
  ) {
    Object? json;
    try {
      json = jsonDecode(response.body);
    } on FormatException {
      // not an answer of the mint itself, such as the page of a proxy
    }
    final (code, detail) = json is Map
        ? (json['code'], json['detail'])
        : (null, null);
    return CashuMintException(
      operation: operation,
      mintUrl: mintUrl,
      statusCode: response.statusCode,
      code: code is int ? code : null,
      detail: detail is String ? detail : response.body,
    );
  }

  static List<CashuBlindedSignature> _parseSignatures(
    Map<String, dynamic> json,
  ) {
    final signatures = json['signatures'] as List;
    if (signatures.isEmpty) {
      throw const FormatException('The mint returned no signatures');
    }
    return [
      for (final signature in signatures)
        CashuBlindedSignature.fromServerMap(signature as Map),
    ];
  }

  static bool _hasV3(List<CashuProof> proofs) =>
      proofs.any((proof) => isV3KeysetId(proof.keysetId));

  @override
  Future<List<CashuBlindedSignature>> swap({
    required String mintUrl,
    required List<CashuProof> proofs,
    required List<CashuBlindedMessage> outputs,
    List<String> privateKeys = const [],
    List<String> preimages = const [],
  }) async {
    var inputs = CashuP2pk.signProofs(proofs, privateKeys: privateKeys);
    if (_hasV3(proofs)) {
      inputs = CashuTransaction.swap(
        proofs: proofs,
        outputs: outputs,
      ).signProofs(inputs, privateKeys: privateKeys, preimages: preimages);
    }

    return _request(
      operation: 'swap',
      mintUrl: mintUrl,
      path: 'swap',
      body: {
        'inputs': inputs.map((e) => e.toServerMap()).toList(),
        'outputs': outputs.map((e) => e.toJson()).toList(),
      },
      parse: _parseSignatures,
    );
  }

  @override
  Future<List<CashuKeysetResponse>> getKeysets({required String mintUrl}) =>
      _request(
        operation: 'get keysets',
        mintUrl: mintUrl,
        path: 'keysets',
        parse: (json) => [
          for (final keyset in json['keysets'] as List)
            CashuKeysetResponse.fromServerMap(
              map: keyset as Map<String, dynamic>,
              mintUrl: mintUrl,
            ),
        ],
      );

  @override
  Future<List<CashuKeysResponse>> getKeys({
    required String mintUrl,
    String? keysetId,
  }) => _request(
    operation: 'get keys',
    mintUrl: mintUrl,
    path: keysetId == null ? 'keys' : 'keys/$keysetId',
    parse: (json) => [
      for (final keys in json['keysets'] as List)
        CashuKeysResponse.fromServerMap(
          map: keys as Map<String, dynamic>,
          mintUrl: mintUrl,
        ),
    ],
  );

  @override
  Future<CashuQuote> getMintQuote({
    required String mintUrl,
    int? amount,
    required String unit,
    required String method,
    String description = '',
    required CashuKeypair quoteKey,
    int? quoteKeyCounter,
  }) => _request(
    operation: 'get mint quote',
    mintUrl: mintUrl,
    path: 'mint/quote/$method',
    body: {
      'amount': ?amount,
      'unit': unit,
      if (description.isNotEmpty) 'description': description,
      'pubkey': quoteKey.publicKey,
    },
    parse: (json) => CashuQuote.fromServerMap(
      map: json,
      mintUrl: mintUrl,
      quoteKey: quoteKey,
      quoteKeyCounter: quoteKeyCounter,
    ),
  );

  @override
  Future<CashuQuoteState> checkMintQuoteState({
    required String mintUrl,
    required String quoteId,
    required String method,
  }) => _request(
    operation: 'check mint quote',
    mintUrl: mintUrl,
    path: 'mint/quote/$method/$quoteId',
    parse: CashuQuoteState.fromMintQuote,
  );

  @override
  Future<CashuQuote> getMintQuoteByQuoteId({
    required String mintUrl,
    required String quoteId,
    required String method,
  }) => _request(
    operation: 'check mint quote',
    mintUrl: mintUrl,
    path: 'mint/quote/$method/$quoteId',
    parse: (json) => CashuQuote.fromServerMap(map: json, mintUrl: mintUrl),
  );

  @override
  Future<List<CashuBlindedSignature>> mintTokens({
    required String mintUrl,
    required String quote,
    required List<CashuBlindedMessage> blindedMessagesOutputs,
    required String method,
    required CashuKeypair quoteKey,
    int amountIssued = 0,
  }) async {
    if (blindedMessagesOutputs.isEmpty) {
      throw ArgumentError.value(
        blindedMessagesOutputs,
        'blindedMessagesOutputs',
        'must not be empty',
      );
    }
    final v3Outputs = blindedMessagesOutputs.where(
      (output) => isV3KeysetId(output.id),
    );
    if (v3Outputs.isNotEmpty &&
        v3Outputs.length != blindedMessagesOutputs.length) {
      throw ArgumentError(
        'must be all on v3 keysets or all on older ones',
        'blindedMessagesOutputs',
      );
    }

    final signature = v3Outputs.isEmpty
        ? CashuTools.createMintSignature(
            quote: quote,
            blindedMessagesOutputs: blindedMessagesOutputs,
            privateKeyHex: quoteKey.privateKey,
          )
        : CashuTransaction.mint(
            quoteId: quote,
            quotePubkey: quoteKey.publicKey,
            amountIssued: amountIssued,
            outputs: blindedMessagesOutputs,
          ).signInput(0, quoteKey.privateKey);

    return _request(
      operation: 'mint',
      mintUrl: mintUrl,
      path: 'mint/$method',
      body: {
        'quote': quote,
        'outputs': blindedMessagesOutputs.map((e) => e.toJson()).toList(),
        'signature': signature,
      },
      parse: _parseSignatures,
    );
  }

  @override
  Future<CashuQuoteMelt> getMeltQuote({
    required String mintUrl,
    required String request,
    required String unit,
    required String method,
    int? amount,
  }) => _request(
    operation: 'get melt quote',
    mintUrl: mintUrl,
    path: 'melt/quote/$method',
    body: {'request': request, 'unit': unit, 'amount': ?amount},
    parse: (json) => CashuQuoteMelt.fromServerMap(
      json: json,
      mintUrl: mintUrl,
      request: request,
    ),
  );

  @override
  Future<CashuQuoteMelt> checkMeltQuoteState({
    required String mintUrl,
    required String quoteId,
    required String method,
  }) => _request(
    operation: 'check melt quote',
    mintUrl: mintUrl,
    path: 'melt/quote/$method/$quoteId',
    parse: (json) => CashuQuoteMelt.fromServerMap(json: json, mintUrl: mintUrl),
  );

  @override
  Future<CashuMeltResponse> meltTokens({
    required String mintUrl,
    required String quoteId,
    required List<CashuProof> proofs,
    required List<CashuBlindedMessage> outputs,
    String method = 'bolt11',
    int? quoteTotal,
    int? feeIndex,
    List<String> privateKeys = const [],
    List<String> preimages = const [],
  }) async {
    var inputs = CashuP2pk.signProofs(proofs, privateKeys: privateKeys);
    if (_hasV3(proofs)) {
      if (quoteTotal == null) {
        throw ArgumentError.notNull('quoteTotal');
      }
      inputs = CashuTransaction.melt(
        proofs: proofs,
        outputs: outputs,
        quoteId: quoteId,
        quoteTotal: quoteTotal,
        feeIndex: feeIndex,
      ).signProofs(inputs, privateKeys: privateKeys, preimages: preimages);
    }

    return _requestWithin(
      meltTimeout,
      operation: 'melt',
      mintUrl: mintUrl,
      path: 'melt/$method',
      body: {
        'quote': quoteId,
        'fee_index': ?feeIndex,
        'inputs': inputs.map((e) => e.toServerMap()).toList(),
        'outputs': outputs.map((e) => e.toJson()).toList(),
      },
      parse: (json) => CashuMeltResponse.fromServerMap(
        map: json,
        mintUrl: mintUrl,
        quoteId: quoteId,
      ),
    );
  }

  @override
  Future<CashuMintInfo> getMintInfo({required String mintUrl}) => _request(
    operation: 'get mint info',
    mintUrl: mintUrl,
    path: 'info',
    parse: (json) => CashuMintInfo.fromJson(json, mintUrl: mintUrl),
  );

  @override
  Future<List<CashuTokenStateResponse>> checkTokenState({
    required List<String> proofPubkeys,
    required String mintUrl,
  }) => _request(
    operation: 'check state',
    mintUrl: mintUrl,
    path: 'checkstate',
    body: {'Ys': proofPubkeys},
    parse: (json) {
      final states = json['states'] as List;
      if (states.length != proofPubkeys.length) {
        throw FormatException(
          'The mint returned ${states.length} states for '
          '${proofPubkeys.length} proofs',
        );
      }
      final parsed = [
        for (final state in states)
          CashuTokenStateResponse.fromServerMap(state as Map<String, dynamic>),
      ];
      for (final (i, state) in parsed.indexed) {
        if (state.Y.toLowerCase() != proofPubkeys[i].toLowerCase()) {
          throw FormatException(
            'The state at index $i is not the one of the proof asked',
            state.Y,
          );
        }
      }
      return parsed;
    },
  );

  @override
  Future<(List<CashuBlindedMessage>, List<CashuBlindedSignature>)> restore({
    required String mintUrl,
    required List<CashuBlindedMessage> outputs,
  }) => _request(
    operation: 'restore',
    mintUrl: mintUrl,
    path: 'restore',
    body: {'outputs': outputs.map((e) => e.toJson()).toList()},
    parse: (json) => (
      [
        for (final output in json['outputs'] as List? ?? const [])
          CashuBlindedMessage.fromServerMap(output as Map),
      ],
      [
        for (final signature in json['signatures'] as List? ?? const [])
          CashuBlindedSignature.fromServerMap(signature as Map),
      ],
    ),
  );
}
