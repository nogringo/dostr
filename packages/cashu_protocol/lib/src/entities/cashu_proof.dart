import '../bls12_381/hash_to_curve.dart';
import '../cashu_tools.dart';
import '../encoding.dart';
import '../keyset_version.dart';
import '../scalars.dart';
import 'cashu_dleq.dart';
import 'cashu_spend_info.dart';

/// A proof (NUT-00): an amount of ecash, its secret and the unblinded signature
/// `C` on it.
class CashuProof {
  final String keysetId;
  final int amount;

  final String secret;

  /// C unblinded signature
  final String unblindedSig;

  final CashuProofState state;

  CashuProof({
    required this.keysetId,
    required this.amount,
    required this.secret,
    required this.unblindedSig,
    this.state = CashuProofState.unspent,
    this.witness,
    this.dleq,
    this.spendInfo,
  });

  /// What unlocks a proof with spending conditions, or signs one of a v3
  /// keyset, as the JSON string the mint takes.
  final String? witness;

  /// the mint's proof that it used its published key (NUT-12), before v3
  final CashuDleq? dleq;

  /// what it takes to spend the proof, on a v3 keyset
  final CashuSpendInfo? spendInfo;

  /// Y derived public key
  late final String Y = isV3KeysetId(keysetId)
      ? bytesToHex(hashToCurveG1(hexToBytes(secret)).toBytes())
      : pointToHex(CashuTools.hashToCurve(secret));

  CashuProof copyWith({
    String? keysetId,
    CashuProofState? state,
    String? witness,
  }) => CashuProof(
    keysetId: keysetId ?? this.keysetId,
    amount: amount,
    secret: secret,
    unblindedSig: unblindedSig,
    state: state ?? this.state,
    witness: witness ?? this.witness,
    dleq: dleq,
    spendInfo: spendInfo,
  );

  /// The input the mint gets. It leaves out [dleq], which would let the mint
  /// link the proof to its blinded signature, and [spendInfo], which holds a
  /// private key.
  Map<String, Object> toServerMap() {
    return {
      'id': keysetId,
      'amount': amount,
      'secret': secret,
      'C': unblindedSig,
      'witness': ?witness,
    };
  }

  /// Everything there is to store, [spendInfo] and its private key included.
  /// Never send it to the mint, which gets [toServerMap].
  Map<String, Object> toJson() => {
    'keysetId': keysetId,
    'amount': amount,
    'secret': secret,
    'unblindedSig': unblindedSig,
    'state': state.value,
    'witness': ?witness,
    'dleq': ?dleq?.toJson(),
    'spendInfo': ?spendInfo?.toJson(),
  };

  /// Reads what [toJson] gives.
  factory CashuProof.fromJson(Map<String, dynamic> json) {
    final dleq = json['dleq'] as Map?;
    final spendInfo = json['spendInfo'] as Map?;
    return CashuProof(
      keysetId: json['keysetId'] as String,
      amount: json['amount'] as int,
      secret: json['secret'] as String,
      unblindedSig: json['unblindedSig'] as String,
      state: CashuProofState.fromValue(json['state'] as String),
      witness: json['witness'] as String?,
      dleq: dleq == null ? null : CashuDleq.fromJson(dleq),
      spendInfo: spendInfo == null ? null : CashuSpendInfo.fromJson(spendInfo),
    );
  }

  Map<String, Object> toV4Json() {
    final isV3 = isV3KeysetId(keysetId);
    return {
      'a': amount,
      's': secret,
      'c': hexToBytes(unblindedSig),
      if (isV3)
        'si': ?spendInfo?.toV4Json()
      else ...{
        'd': ?dleq?.toV4Json(),
        'w': ?witness,
      },
    };
  }

  factory CashuProof.fromV4Json({
    required Map json,
    required String keysetId,
    CashuProofState state = CashuProofState.unspent,
  }) {
    final isV3 = isV3KeysetId(keysetId);
    final dleq = json['d'] as Map?;
    final spendInfo = json['si'] as Map?;
    final amount = json['a'];
    if (amount is! int || amount < 1) {
      throw FormatException('Not the amount of a proof', amount);
    }
    final secret = json['s'];
    if (secret is! String || secret.isEmpty) {
      throw const FormatException('Secret is missing or empty');
    }
    if (isV3 && hexToBytes(secret).length != 33) {
      throw FormatException('Not the public key a v3 secret is', secret);
    }
    final unblindedSig = json['c'] as String?;
    if (unblindedSig == null || unblindedSig.isEmpty) {
      throw const FormatException('Unblinded signature is missing or empty');
    }

    return CashuProof(
      keysetId: keysetId,
      amount: amount,
      secret: secret,
      unblindedSig: unblindedSig.toLowerCase(),
      state: state,
      witness: isV3 ? null : json['w'] as String?,
      dleq: isV3 || dleq == null ? null : CashuDleq.fromJson(dleq),
      spendInfo: isV3 && spendInfo != null
          ? CashuSpendInfo.fromV4Json(spendInfo)
          : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is CashuProof && runtimeType == other.runtimeType && Y == other.Y;

  @override
  int get hashCode => Y.hashCode;
}

/// Whether a proof is unspent, pending or spent at its mint (NUT-07).
enum CashuProofState {
  unspent('UNSPENT'),
  pending('PENDING'),
  spent('SPENT');

  final String value;

  const CashuProofState(this.value);

  /// Throws a [FormatException] on a state that is not one of NUT-07.
  factory CashuProofState.fromValue(String value) {
    return CashuProofState.values.firstWhere(
      (state) => state.value == value,
      orElse: () => throw FormatException('Unknown proof state', value),
    );
  }

  @override
  String toString() => value;
}
