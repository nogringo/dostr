import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dostr_secp256k1/dostr_secp256k1.dart';

import 'cashu_spend_paths.dart';
import 'cashu_tools.dart';
import 'entities/cashu_blinded_message.dart';
import 'entities/cashu_proof.dart';
import 'keyset_version.dart';
import 'scalars.dart';

/// A mint, swap or melt as the inputs of v3 keysets sign it (NUT-00).
class CashuTransaction {
  final List<Uint8List> _inputs;
  final List<Uint8List> _outputs;

  CashuTransaction._(this._inputs, this._outputs);

  factory CashuTransaction.swap({
    required List<CashuProof> proofs,
    required List<CashuBlindedMessage> outputs,
  }) => CashuTransaction._(_proofInputs(proofs), _messageOutputs(outputs));

  /// [quoteTotal] is the amount of the quote plus its fee reserve. [feeIndex] is
  /// the fee option that the melt selects, for a quote that offers some
  /// (NUT-30).
  factory CashuTransaction.melt({
    required List<CashuProof> proofs,
    required List<CashuBlindedMessage> outputs,
    required String quoteId,
    required int quoteTotal,
    int? feeIndex,
  }) => CashuTransaction._(_proofInputs(proofs), [
    ..._messageOutputs(outputs),
    _record(0x22, [
      _record(1, [_minimalBytes(quoteTotal)]),
      _record(2, [utf8.encode(quoteId)]),
      if (feeIndex != null) _record(3, [_minimalBytes(feeIndex)]),
    ]),
  ]);

  /// [amountIssued] is what the mint already issued for the quote.
  factory CashuTransaction.mint({
    required String quoteId,
    required String quotePubkey,
    required int amountIssued,
    required List<CashuBlindedMessage> outputs,
  }) => CashuTransaction._([
    _record(0x12, [
      _record(1, [
        _minimalBytes(outputs.fold(0, (sum, output) => sum + output.amount)),
      ]),
      _record(2, [utf8.encode(quoteId)]),
      _record(3, [CashuTools.hexToBytes(quotePubkey)]),
      _record(4, [_minimalBytes(amountIssued)]),
    ]),
  ], _messageOutputs(outputs));

  Uint8List get transcript =>
      Uint8List.fromList([..._inputs, ..._outputs].expand((r) => r).toList());

  /// What the input at [index] signs.
  Uint8List inputDigest(int index) => Uint8List.fromList(
    taggedHash('Cashu_TransactionInput', [
      sha256.convert(transcript).bytes,
      sha256.convert(_inputs[index]).bytes,
    ]),
  );

  /// The signature, as hex, of the input at [index] with its key.
  String signInput(int index, String privateKeyHex) => CashuTools.bytesToHex(
    Schnorr.sign(inputDigest(index), CashuTools.hexToBytes(privateKeyHex)),
  );

  /// [proofs], the inputs of this transaction, where each one of a v3 keyset
  /// carries a witness. One that has a witness already keeps it.
  ///
  /// [privateKeys] are those that proofs can be locked to, and [preimages] those
  /// of their hashlocks. Throws an [ArgumentError] on a v3 proof that has no
  /// witness and that they cannot spend now, and a [FormatException] on one
  /// whose spend info does not match its secret.
  List<CashuProof> signProofs(
    List<CashuProof> proofs, {
    List<String> privateKeys = const [],
    List<String> preimages = const [],
  }) => [
    for (final (i, proof) in proofs.indexed)
      if (!isV3KeysetId(proof.keysetId) || proof.witness != null)
        proof
      else
        proof.copyWith(
          witness:
              CashuSpendPaths.of(
                proof,
                privateKeys: privateKeys,
              ).witness(inputDigest(i), preimages: preimages) ??
              (throw ArgumentError(
                'the proof at index $i cannot be spent with these keys now',
                'proofs',
              )),
        ),
  ];

  static List<Uint8List> _proofInputs(List<CashuProof> proofs) => [
    for (final proof in proofs)
      _record(0x11, [
        _record(1, [_minimalBytes(proof.amount)]),
        _record(2, [CashuTools.hexToBytes(proof.keysetId)]),
        _record(3, [CashuTools.hexToBytes(proof.Y)]),
        _record(4, [CashuTools.hexToBytes(proof.unblindedSig)]),
      ]),
  ];

  static List<Uint8List> _messageOutputs(List<CashuBlindedMessage> outputs) => [
    for (final output in outputs)
      _record(0x21, [
        _record(1, [_minimalBytes(output.amount)]),
        _record(2, [CashuTools.hexToBytes(output.id)]),
        _record(3, [
          sha256.convert(CashuTools.hexToBytes(output.blindedMessage)).bytes,
        ]),
      ]),
  ];

  static List<int> _minimalBytes(int value) =>
      CashuTools.minimalBigEndian(value);

  static Uint8List _record(int type, List<List<int>> parts) {
    final value = parts.expand((part) => part).toList();
    if (value.length > 0xffff) {
      throw ArgumentError('a field of the transaction is too long');
    }
    return Uint8List.fromList([
      type,
      value.length >> 8,
      value.length & 0xff,
      ...value,
    ]);
  }
}
