import '../scalars.dart';
import 'cashu_spend_info.dart';

/// An output sent to the mint to sign, with its blinded secret `B_` (NUT-00).
class CashuBlindedMessage {
  CashuBlindedMessage({
    required this.id,
    required this.amount,
    required this.blindedMessage,
  });

  final String id;
  final int amount;

  /// B_
  final String blindedMessage;

  factory CashuBlindedMessage.fromServerMap(Map json) {
    return CashuBlindedMessage(
      id: json['id'],
      amount: json['amount'] is int
          ? json['amount']
          : int.tryParse(json['amount']) ?? 0,
      blindedMessage: json['B_'],
    );
  }

  Map<String, Object> toJson() {
    return {'id': id, 'amount': amount, 'B_': blindedMessage};
  }

  @override
  String toString() {
    return '${super.toString()}, id: $id, amount: $amount, blindedMessage: $blindedMessage';
  }
}

/// A [CashuBlindedMessage] with the secret and blinding factor [r] the wallet
/// keeps to unblind its signature.
class CashuBlindedMessageItem {
  final CashuBlindedMessage blindedMessage;
  final String secret;
  final BigInt r;

  /// the private key of [secret] on a v3 keyset
  final String? secretKey;

  /// what its receiver needs to spend it, when [secret] is locked
  final CashuSpendInfo? spendInfo;
  final int amount;

  CashuBlindedMessageItem({
    required this.blindedMessage,
    required this.secret,
    required this.r,
    this.secretKey,
    this.spendInfo,
    required this.amount,
  });

  /// What to store until the output is unblinded. It holds the secrets of the
  /// output: the mint only gets [blindedMessage].
  Map<String, Object> toJson() => {
    'blindedMessage': blindedMessage.toJson(),
    'secret': secret,
    'r': scalarToHex(r),
    'secretKey': ?secretKey,
    'spendInfo': ?spendInfo?.toJson(),
    'amount': amount,
  };

  /// Reads what [toJson] gives.
  factory CashuBlindedMessageItem.fromJson(Map<String, dynamic> json) {
    final spendInfo = json['spendInfo'] as Map?;
    return CashuBlindedMessageItem(
      blindedMessage: CashuBlindedMessage.fromServerMap(
        json['blindedMessage'] as Map,
      ),
      secret: json['secret'] as String,
      r: BigInt.parse(json['r'] as String, radix: 16),
      secretKey: json['secretKey'] as String?,
      spendInfo: spendInfo == null ? null : CashuSpendInfo.fromJson(spendInfo),
      amount: json['amount'] as int,
    );
  }
}
