import 'dart:convert';

import 'package:dostr_cashu_protocol/dostr_cashu_protocol.dart';
import 'package:test/test.dart';

const v3KeysetId =
    '022546ab0a2dee9f79510f4e20a4e3d9e894a97361047c594902573a7e64f9d701';

Map<String, dynamic> stored(Object value) =>
    jsonDecode(jsonEncode(value)) as Map<String, dynamic>;

void main() {
  final receiver = CashuKeypair.generateCashuKeyPair();
  final lock = CashuLock.toConditions([
    CashuConditionLeaf.threshold(keys: [receiver.publicKey]),
  ]);

  test('a proof of an older keyset keeps everything', () {
    final proof = CashuProof(
      keysetId: '00ad268c4d1f5826',
      amount: 8,
      secret: 'secret',
      unblindedSig: '02aa',
      state: CashuProofState.pending,
      witness: '{}',
      dleq: CashuDleq(e: '1' * 64, s: '2' * 64, r: '3' * 64),
    );
    final read = CashuProof.fromJson(stored(proof));

    expect(read.toJson(), proof.toJson());
    expect(read.state, CashuProofState.pending);
    expect(read.witness, '{}');
    expect(read.dleq!.r, '3' * 64);
    expect(read.spendInfo, isNull);
  });

  test('a bearer proof of a v3 keyset keeps its private key', () {
    final proof = CashuProof(
      keysetId: v3KeysetId,
      amount: 8,
      secret: receiver.publicKey,
      unblindedSig: 'aa',
      spendInfo: CashuSpendInfo(privateKey: receiver.privateKey),
    );
    final read = CashuProof.fromJson(stored(proof));

    expect(read.spendInfo!.isBearer, isTrue);
    expect(CashuSpendPaths.of(read).privateKey, receiver.privateKey);
    expect(
      jsonEncode(proof.toServerMap()),
      isNot(contains(receiver.privateKey)),
    );
  });

  test('a locked proof can still be spent', () {
    final read = CashuProof.fromJson(
      stored(
        CashuProof(
          keysetId: v3KeysetId,
          amount: 8,
          secret: lock.secret,
          unblindedSig: 'aa',
          spendInfo: lock.spendInfo,
        ),
      ),
    );

    final paths = CashuSpendPaths.of(read, privateKeys: [receiver.privateKey]);
    expect(paths.isScriptOnly, isTrue);
    expect(paths.canSpend(), isTrue);
  });

  test('a locked output keeps what unblinds and spends it', () {
    final output = CashuBdhke.createLockedMsg(
      keysetId: v3KeysetId,
      amount: 8,
      lock: lock,
    );
    final read = CashuBlindedMessageItem.fromJson(stored(output));

    expect(read.toJson(), output.toJson());
    expect(read.r, output.r);
    expect(read.spendInfo!.tree, lock.spendInfo.tree);
  });

  test('an output from the seed keeps its private key', () async {
    final output = (await CashuBdhke.createBlindedMsgForAmounts(
      keysetId: v3KeysetId,
      amounts: [8],
      cashuSeed: CashuSeed(
        userSeedPhrase: CashuUserSeedphrase(
          seedPhrase: CashuSeed.generateSeedPhrase(),
        ),
      ),
      cashuSeedSecretGenerator: DartCashuKeyDerivation(),
      nextCounter: () async => 0,
    )).single;
    final read = CashuBlindedMessageItem.fromJson(stored(output));

    expect(read.secretKey, isNotNull);
    expect(read.toJson(), output.toJson());
  });
}
