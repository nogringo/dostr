import 'dart:convert';

import 'package:dostr_cashu_protocol/dostr_cashu_protocol.dart';
import 'package:dostr_cashu_protocol/src/bls12_381/batch_weights.dart';
import 'package:dostr_cashu_protocol/src/bls12_381/curve.dart';
import 'package:dostr_secp256k1/dostr_secp256k1.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

// The vectors of https://github.com/cashubtc/nuts/tree/main/tests
const keysetId =
    '022546ab0a2dee9f79510f4e20a4e3d9e894a97361047c594902573a7e64f9d701';
const mintUrl = 'https://mint.test';
final seed = CashuTools.hexToBytes(
  '6e757431332076332074657374207365656400000000000000000000000000000000'
  '000000000000000000000000000000000000000000000000000000000000',
);
final mintScalars = {1: 7, 2: 13, 4: 29, 8: 71};
final keyset = CashuKeyset(
  id: keysetId,
  mintUrl: mintUrl,
  unit: 'sat',
  active: true,
  inputFeePPK: 0,
  mintKeyPairs: {
    for (final MapEntry(key: amount, value: scalar) in mintScalars.entries)
      CashuMintKeyPair(
        amount: amount,
        pubkey: CashuTools.bytesToHex(
          (BlsG2.generator * BigInt.from(scalar)).toBytes(),
        ),
      ),
  },
);
const bearerToken =
    'cashuBo2FtcWh0dHBzOi8vbWludC50ZXN0YXVjc2F0YXSBomFpSAIlRqsKLe6fYXCBpGFhCGFzeEIwMjQwYzE4NmYzZTE5ZjZmOGNkMDBkYjgxYzUyNjZkNWM3NGRkY2E0OGZmODQ4ZWZkMGUzZTEyNWIyODQ2ZjMwZDlhY1gwoz3U3ibqlQBgrlxFvcQI1yqvUbqfTM3u5KBA3wZ8qHx5mkBv7IjCoyi3WykOJ_e2YnNpoWFrWCCTDIitnchTHBR4YtTvnAmBIA_x9RDAqeHAJNtyWh1Wxg';
const scriptOnlyToken =
    'cashuBo2FtcWh0dHBzOi8vbWludC50ZXN0YXVjc2F0YXSBomFpSAIlRqsKLe6fYXCBpGFhCGFzeEIwMzVmMDJkYjRlM2I0MjlkZTA0NjY5ZThmYmExZTc4NjcxOWRlODMzNmNlZGVmZjMwNDhlOTQ0ZWJjZmFmMDhlMjNhY1gwlqAOdfsAbh676uhg4KCVPJ2hrvRrpGFmEcmRkaMalu3yqAnPNl3kpP68JkE8uRTPYnNpo2FpWCEDHtXihGggBzw5zKE29pqjUJuIuPfw6fMBWd6hF4-nJfVhdVggxLaXs0Z5nlWoC6egtvdnCn9iqYXJfeaF3Gk-h9xtE3phdIFYMQACAgABAQQAIQLkk9vxwQ2A81geSQSTCxQEzGwTkA7gdYR0-pSr6MTNEwYABGijvoA';

CashuProof bearerProof() => CashuTokenEncoder.decodedToken(
  bearerToken,
)!.resolveKeysetIds([keysetId]).proofs.single;

CashuBlindedMessage message(int amount, String blindedMessage) =>
    CashuBlindedMessage(
      id: keysetId,
      amount: amount,
      blindedMessage: blindedMessage,
    );
const firstB =
    'b42a0bcc39598db1dca617aeea6bc367f2566636826dc961a54faae15b3b8d10afc1cb0206e70ab3b0e12c2b9478cd55';
const secondB =
    'a14669f181e074cc466e2a165c47ab7db5b3939e42b349f1201874033943ef279f36476e627ab1c937e8ea6a76448fc2';

String digest(CashuTransaction transaction, [int index = 0]) =>
    CashuTools.bytesToHex(transaction.inputDigest(index));

CashuBlindedSignature sign(CashuBlindedMessage output, int amount) =>
    CashuBlindedSignature(
      id: output.id,
      amount: amount,
      blindedSignature: CashuTools.bytesToHex(
        (BlsG1.fromBytes(CashuTools.hexToBytes(output.blindedMessage))! *
                BigInt.from(mintScalars[amount]!))
            .toBytes(),
      ),
    );

Future<List<CashuBlindedMessageItem>> createOutputs(List<int> amounts) {
  var counter = 0;
  return CashuBdhke.createBlindedMsgForAmounts(
    keysetId: keysetId,
    amounts: amounts,
    cashuSeed: CashuSeed(
      userSeedPhrase: CashuUserSeedphrase(
        seedPhrase:
            'half depart obvious quality work element tank gorilla view sugar picture humble',
      ),
    ),
    cashuSeedSecretGenerator: DartCashuKeyDerivation(),
    nextCounter: () async => counter++,
  );
}

void main() {
  group('NUT-13', () {
    Future<CashuSeedDeriveSecretResult> derive(int counter, {String? id}) =>
        DartCashuKeyDerivation().deriveSecret(
          seedBytes: seed,
          counter: counter,
          keysetId: id ?? keysetId,
        );

    // (secret key, secret, blinding factor) from counter 0
    const vectors = [
      (
        '930c88ad9dc8531c147862d4ef9c0981200ff1f510c0a9e1c024db725a1d56c6',
        '0240c186f3e19f6f8cd00db81c5266d5c74ddca48ff848efd0e3e125b2846f30d9',
        '4381a54d5fb006bf9cd63a30e857f0ef4b58a5a123c7cd8909099abe77d5736e',
      ),
      (
        'a2ac179175fc3bb7c8cf05542193017a0d33b3316ea5d8a97777c7660d2a55b6',
        '0385fe6eb0608c6b5241e0fd86ebbd5dd30a6a97a0014a110c0c6297001147e5be',
        '2349fa461401f98e1ffa80d34baf1c11bbe62014bbd076985229f0706cda83f1',
      ),
      (
        'fec1f9c77a85ea144b6ea2ecd90a61a226855b4ed692a7e8c7db7afb600f7205',
        '0390617487ad222beef9f247dbfbd5993313a2d5235add388bd868969c594794a2',
        '7121cd4ce638011afaea356eefe1834b03a86080064c7c28f1eab45c32d7b06e',
      ),
      (
        '1aa7018e67ac4655d3d6dd120a2c715adb6bcd6b54dbf90a685ae452916edb61',
        '039e49f114e0ab5f616b996e93f04ae265e29282df093c08996c093f1fcbb4385f',
        '46186ec0f98f00aaf51a7cb59472c65e35a33f94e2785b6b384d1666b9c1759c',
      ),
    ];
    for (final (counter, (key, secret, factor)) in vectors.indexed) {
      test('counter $counter', () async {
        final derived = await derive(counter);
        expect(derived.secretKeyHex, key);
        expect(derived.secretHex, secret);
        expect(derived.blindingHex, factor);
      });
    }

    test('refuses a short keyset id', () {
      expect(derive(0, id: keysetId.substring(0, 16)), throwsArgumentError);
    });
  });

  test('the weights of the batch vector', () {
    final weights = blsBatchWeights([
      for (final (signature, secret) in [
        (
          'acebf797506a7031cef3189904715cb22792528f1ea0e6ab25341401d2455394'
              '38ed97122f00e38ee6185cc20b09ba11',
          'batch_proof_1',
        ),
        (
          '9776497ad47a00f8a56233fb88f939b0572cf174a4c6d2446c0b1060434e305f'
              'ae6845fd1f68b70376ba53ffe67f0414',
          'batch_proof_2',
        ),
      ])
        (
          CashuTools.hexToBytes(signature),
          (BlsG2.generator * BigInt.two).toBytes(),
          utf8.encode(secret),
        ),
    ]);
    expect(weights.map((w) => w.toRadixString(16).padLeft(64, '0')), [
      '0e7ff8be2ccb756d4ef390991bdd77eb65e8db624a2729fa1657c3cf8d7d4b55',
      '6d026a181a6215b233e73b121d01908a1a1eb6911955bea5130bbf2f2966554d',
    ]);
  });

  group('tokens', () {
    for (final (name, encoded) in [
      ('bearer', bearerToken),
      ('script-only', scriptOnlyToken),
    ]) {
      test('the $name one encodes back to the same string', () {
        final token = CashuTokenEncoder.decodedToken(encoded)!;
        expect(token.toV4TokenString().replaceAll('=', ''), encoded);
      });
    }

    test('hold no witness', () {
      final token = CashuTokenEncoder.decodedToken(bearerToken)!;
      final proof = token.proofs.single.copyWith(witness: 'witness');
      expect(proof.toV4Json().containsKey('w'), isFalse);
    });

    test('never send the private key to the mint', () {
      expect(bearerProof().toJson().keys, ['id', 'amount', 'secret', 'C']);
    });

    test('a secret that is not a public key makes no token', () {
      final token = CashuToken(
        proofs: [
          CashuProof(
            keysetId: keysetId,
            amount: 1,
            secret: 'not hex',
            unblindedSig: 'aa',
          ),
        ],
        memo: '',
        unit: 'sat',
        mintUrl: mintUrl,
      );
      expect(CashuTokenEncoder.decodedToken(token.toV4TokenString()), isNull);
    });

    test('short keyset ids resolve to the one id they stand for', () {
      final token = CashuTokenEncoder.decodedToken(bearerToken)!;
      final short = token.proofs.single.keysetId;
      expect(short, keysetId.substring(0, 16));
      expect(
        token.resolveKeysetIds(['00aa', keysetId]).proofs.single.keysetId,
        keysetId,
      );
      expect(() => token.resolveKeysetIds(['00aa']), throwsFormatException);
      expect(
        () => token.resolveKeysetIds([keysetId, '$short${'0' * 50}']),
        throwsFormatException,
      );
    });
  });

  group('CashuBdhke', () {
    test('Y of the vector', () {
      expect(
        bearerProof().Y,
        '90f53b3088936b80ecfcc065a0746c5c1843ffd4527dbe3b9aba5a6109aed338'
        'ddc0f109511e9dfd37342aa99dd816d8',
      );
    });

    test('verifyProof accepts the vector and nothing around it', () {
      bool? verify(CashuProof proof) =>
          CashuBdhke.verifyProof(proof: proof, keyset: keyset);
      CashuProof variant({int amount = 8, String? sig, CashuSpendInfo? info}) =>
          CashuProof(
            keysetId: keysetId,
            amount: amount,
            secret: bearerProof().secret,
            unblindedSig: sig ?? bearerProof().unblindedSig,
            spendInfo: info ?? bearerProof().spendInfo,
          );

      expect(verify(bearerProof()), isTrue);
      expect(verify(variant(amount: 4)), isFalse);
      expect(verify(variant(sig: firstB)), isFalse);
      expect(
        verify(variant(info: CashuSpendInfo(privateKey: '1'.padLeft(64, '0')))),
        isFalse,
      );
      expect(
        verify(
          CashuTokenEncoder.decodedToken(
            scriptOnlyToken,
          )!.resolveKeysetIds([keysetId]).proofs.single,
        ),
        isFalse,
      );
    });

    test('unblinds to proofs that verify', () async {
      final outputs = await createOutputs([1, 2, 2, 8]);
      final proofs = CashuBdhke.unblindSignatures(
        mintSignatures: [
          for (final output in outputs)
            sign(output.blindedMessage, output.amount),
        ],
        blindedMessages: outputs,
        mintPublicKeys: keyset,
      );
      expect(proofs.map((proof) => proof.amount), [1, 2, 2, 8]);
      for (final proof in proofs) {
        expect(CashuBdhke.verifyProof(proof: proof, keyset: keyset), isTrue);
      }
    });

    test('refuses a batch where one signature has another key', () async {
      final outputs = await createOutputs([1, 2, 8]);
      expect(
        () => CashuBdhke.unblindSignatures(
          mintSignatures: [
            sign(outputs[0].blindedMessage, 1),
            CashuBlindedSignature(
              id: keysetId,
              amount: 2,
              blindedSignature: sign(
                outputs[1].blindedMessage,
                1,
              ).blindedSignature,
            ),
            sign(outputs[2].blindedMessage, 8),
          ],
          blindedMessages: outputs,
          mintPublicKeys: keyset,
        ),
        throwsA(isA<CashuInvalidSignatureException>()),
      );
    });

    test('generates blinding factors below the order of the group', () {
      final secret = bearerProof().secret;
      for (var i = 0; i < 5; i++) {
        final (_, r) = CashuBdhke.blindMessage(secret, keysetId: keysetId);
        expect(r < blsOrder, isTrue);
      }
    });
  });

  group('transactions', () {
    test('swap', () {
      final transaction = CashuTransaction.swap(
        proofs: [bearerProof()],
        outputs: [message(4, firstB), message(4, secondB)],
      );
      expect(
        digest(transaction),
        '88a664e4f25fbd76baf5846221aa8f9d95beb0341f67d5458332e4f6809abcde',
      );
    });

    test('swap that mixes keyset versions', () {
      final transaction = CashuTransaction.swap(
        proofs: [
          bearerProof(),
          CashuProof(
            keysetId: '00456a94ab4e1c46',
            amount: 2,
            secret:
                'd341ee4871f1f889041e63cf0d3823c713eea6aff01e80f1719f08f9e5be98f6',
            unblindedSig:
                '02a9acc1e48c25eeeb9289b5031cc57da9fe72f3fe2861d264bdc074209b107ba2',
          ),
        ],
        outputs: [message(8, firstB), message(2, secondB)],
      );
      expect(
        digest(transaction),
        '94a0d329d7c66c55e0c968bbb680fbb4c7f4d01f6a29f93d6a5975dd15812776',
      );
    });

    test('mint', () {
      final transaction = CashuTransaction.mint(
        quoteId: 'quote-mint-0004',
        quotePubkey:
            '0292905560a6a511a13e383ee27e220aeffc85b7a7bc293e6935b1d3678d209812',
        amountIssued: 3,
        outputs: [message(4, firstB)],
      );
      expect(
        digest(transaction),
        '7754960e452ae522213f1112c6eb5946b0bac278b0a307e38927d59531ed558e',
      );
    });

    test('melt with blank outputs', () {
      final transaction = CashuTransaction.melt(
        proofs: [bearerProof()],
        outputs: [message(0, firstB), message(0, secondB)],
        quoteId: 'quote-melt-0002',
        quoteTotal: 8,
      );
      expect(
        digest(transaction),
        'b30a18aa22aabb380329dbf7e2c7915662b26a6f4b901f8799b068fb4ec2fc2f',
      );
    });
  });

  test('melt that selects a fee option', () {
    for (final (feeIndex, expected) in [
      (0, 'ff335ab70d725a2c0120bcb5ac0cf123bae1782d33945c4e9f2740fc9f1caa98'),
      (1, '645620b705612d2164dec1a1f4d36777acd247288f63e19dc07de30846855575'),
    ]) {
      final transaction = CashuTransaction.melt(
        proofs: [bearerProof()],
        outputs: [],
        quoteId: 'quote-melt-0003',
        quoteTotal: 8,
        feeIndex: feeIndex,
      );
      expect(digest(transaction), expected);
    }
  });

  test('the keyset id is the one of its keys', () {
    CashuKeyset build(int fee) => CashuKeyset.fromResponses(
      keysetResponse: CashuKeysetResponse(
        id: keysetId,
        mintUrl: mintUrl,
        unit: 'sat',
        active: true,
        inputFeePPK: fee,
      ),
      keysResponse: CashuKeysResponse(
        id: keysetId,
        mintUrl: mintUrl,
        unit: 'sat',
        mintKeyPairs: keyset.mintKeyPairs,
      ),
    );
    expect(build(0).id, keysetId);
    expect(() => build(100), throwsFormatException);

    String? derive(String unit, {int fee = 0, int? expiry}) =>
        CashuTools.deriveKeysetId(
          version: '02',
          keys: {
            for (final pair in keyset.mintKeyPairs)
              BigInt.from(pair.amount): pair.pubkey,
          },
          unit: unit,
          inputFeePPK: fee,
          finalExpiry: expiry,
        );
    expect(
      derive('sat', fee: 100, expiry: 2000000000),
      '027f0dcd008156363a8418b88f38ddd5155a38c46a3f27c15c7eb40ec5f04cb4b3',
    );
    expect(() => derive('SAT'), throwsFormatException);
  });

  group('HttpCashuRepository', () {
    late Map<String, dynamic> sent;
    final mint = HttpCashuRepository(
      client: MockClient((request) async {
        sent = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'state': 'PAID',
            'signatures': [sign(message(4, firstB), 4).toJson()],
          }),
          200,
        );
      }),
    );
    bool verifies(String signature, String digest, String publicKey) =>
        Schnorr.verify(
          CashuTools.hexToBytes(digest),
          CashuTools.hexToBytes(signature),
          CashuTools.hexToBytes(publicKey).sublist(1),
        );
    String sentSignature() =>
        (jsonDecode(((sent['inputs'] as List).single as Map)['witness'])
                as Map)['signatures'][0]
            as String;

    test('swap signs the v3 inputs', () async {
      await mint.swap(
        mintUrl: mintUrl,
        proofs: [bearerProof()],
        outputs: [message(4, firstB), message(4, secondB)],
      );
      expect(
        verifies(
          sentSignature(),
          '88a664e4f25fbd76baf5846221aa8f9d95beb0341f67d5458332e4f6809abcde',
          bearerProof().secret,
        ),
        isTrue,
      );
    });

    test('swap refuses a v3 proof it has no key for', () {
      expect(
        mint.swap(
          mintUrl: mintUrl,
          proofs: [
            CashuTokenEncoder.decodedToken(
              scriptOnlyToken,
            )!.resolveKeysetIds([keysetId]).proofs.single,
          ],
          outputs: [message(8, firstB)],
        ),
        throwsArgumentError,
      );
    });

    test('a proof locked to a key, from the output to the swap', () async {
      final receiver = CashuKeypair.generateCashuKeyPair();
      final output = CashuBdhke.createLockedMsg(
        keysetId: keysetId,
        amount: 8,
        lock: CashuLock.toKey(
          receiver.publicKey,
          leaves: [
            CashuConditionLeaf.after(
              time: 4102444800,
              keys: [CashuKeypair.generateCashuKeyPair().publicKey],
            ),
          ],
        ),
      );
      final sentToken = CashuToken(
        proofs: CashuBdhke.unblindSignatures(
          mintSignatures: [sign(output.blindedMessage, 8)],
          blindedMessages: [output],
          mintPublicKeys: keyset,
        ),
        memo: '',
        unit: 'sat',
        mintUrl: mintUrl,
      );
      final received = CashuTokenEncoder.decodedToken(
        sentToken.toV4TokenString(),
      )!.proofs.single;

      bool? verify(List<String> privateKeys) => CashuBdhke.verifyProof(
        proof: received,
        keyset: keyset,
        privateKeys: privateKeys,
      );
      expect(verify([receiver.privateKey]), isTrue);
      expect(verify([]), isFalse);

      final outputs = [message(8, firstB)];
      await mint.swap(
        mintUrl: mintUrl,
        proofs: [received],
        outputs: outputs,
        privateKeys: [receiver.privateKey],
      );
      expect(
        verifies(
          sentSignature(),
          digest(CashuTransaction.swap(proofs: [received], outputs: outputs)),
          received.secret,
        ),
        isTrue,
      );
    });

    test('only a v3 keyset takes a lock', () {
      expect(
        () => CashuBdhke.createLockedMsg(
          keysetId: '00456a94ab4e1c46',
          amount: 1,
          lock: CashuLock.toKey(bearerProof().secret),
        ),
        throwsArgumentError,
      );
    });

    test('melt sends the fee option it signs', () async {
      await mint.meltTokens(
        mintUrl: mintUrl,
        quoteId: 'quote-melt-0003',
        proofs: [bearerProof()],
        outputs: [],
        method: 'onchain',
        quoteTotal: 8,
        feeIndex: 1,
      );
      expect(sent['fee_index'], 1);
      expect(
        verifies(
          sentSignature(),
          '645620b705612d2164dec1a1f4d36777acd247288f63e19dc07de30846855575',
          bearerProof().secret,
        ),
        isTrue,
      );
    });

    test('melt signs the total of the quote, which it needs', () async {
      Future<void> melt(int? quoteTotal) => mint.meltTokens(
        mintUrl: mintUrl,
        quoteId: 'quote-melt-0002',
        proofs: [bearerProof()],
        outputs: [message(0, firstB), message(0, secondB)],
        quoteTotal: quoteTotal,
      );
      await melt(8);
      expect(
        verifies(
          sentSignature(),
          'b30a18aa22aabb380329dbf7e2c7915662b26a6f4b901f8799b068fb4ec2fc2f',
          bearerProof().secret,
        ),
        isTrue,
      );
      expect(melt(null), throwsArgumentError);
    });

    test('mint signs the quote', () async {
      final quoteKey = CashuKeypair.fromPrivateKeyHex(
        '8140af6b627ddf38f9148c7266dca12d396de9266859648df699727c5b205a99',
      );
      await mint.mintTokens(
        mintUrl: mintUrl,
        quote: 'quote-mint-0004',
        blindedMessagesOutputs: [message(4, firstB)],
        method: 'bolt11',
        quoteKey: quoteKey,
        amountIssued: 3,
      );
      expect(
        verifies(
          sent['signature'] as String,
          '7754960e452ae522213f1112c6eb5946b0bac278b0a307e38927d59531ed558e',
          quoteKey.publicKey,
        ),
        isTrue,
      );
    });
  });
}
