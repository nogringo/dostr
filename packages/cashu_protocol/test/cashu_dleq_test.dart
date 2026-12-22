import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dostr_cashu_protocol/dostr_cashu_protocol.dart';
import 'package:dostr_secp256k1/dostr_secp256k1.dart' show secp256k1Order;
import 'package:test/test.dart';

const generatorHex =
    '0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798';
final generatorKey = '1'.padLeft(64, '0');
const otherKey =
    '02c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5';

void main() {
  // https://github.com/cashubtc/nuts/blob/main/legacy/tests/12-tests.md
  final keyset = CashuKeyset(
    id: '00882760bfa2eb41',
    mintUrl: 'https://mint.example',
    unit: 'sat',
    active: true,
    inputFeePPK: 0,
    mintKeyPairs: {
      for (final amount in [1, 8])
        CashuMintKeyPair(amount: amount, pubkey: generatorHex),
    },
  );
  final signature = {
    'amount': 8,
    'id': '00882760bfa2eb41',
    'C_': '02a9acc1e48c25eeeb9289b5031cc57da9fe72f3fe2861d264bdc074209b107ba2',
    'dleq': {
      'e': '9818e061ee51d5c8edc3342369a554998ff7b4381c8652d724cdf46429be73d9',
      's': '9818e061ee51d5c8edc3342369a554998ff7b4381c8652d724cdf46429be73da',
    },
  };
  final output = CashuBlindedMessageItem(
    blindedMessage: CashuBlindedMessage(
      id: keyset.id,
      amount: 8,
      blindedMessage:
          '02a9acc1e48c25eeeb9289b5031cc57da9fe72f3fe2861d264bdc074209b107ba2',
    ),
    secret: 'secret',
    r: BigInt.two,
    amount: 8,
  );
  List<CashuProof> unblind(Map signature) => CashuBdhke.unblindSignatures(
    mintSignatures: [CashuBlindedSignature.fromServerMap(signature)],
    blindedMessages: [output],
    mintPublicKeys: keyset,
  );

  test('unblinding checks the DLEQ proof and keeps it with r', () {
    final dleq = unblind(signature).single.dleq!;
    expect(dleq.e, (signature['dleq'] as Map)['e']);
    expect(dleq.r, '2'.padLeft(64, '0'));
  });

  test('unblinding refuses a signature with a wrong DLEQ proof', () {
    final dleq = signature['dleq'] as Map;
    expect(
      () => unblind({
        ...signature,
        'dleq': {'e': dleq['e'], 's': dleq['e']},
      }),
      throwsA(isA<CashuInvalidSignatureException>()),
    );
  });

  group('CashuBdhke.verifyProof', () {
    CashuProof proof({
      String secret = '',
      String? r,
      bool withDleq = true,
    }) => CashuProof(
      keysetId: keyset.id,
      amount: 1,
      secret: secret,
      unblindedSig:
          '024369d2d22a80ecf78f3937da9d5f30c1b9f74f0c32684d583cca0fa6a61cdcfc',
      dleq: !withDleq
          ? null
          : CashuDleq(
              e: 'b31e58ac6527f34975ffab13e70a48b6d2b0d35abc4b03f0151f09ee1a9763d4',
              s: '8fbae004c59e754d71df67e392b6ae4e29293113ddc2ec86592a0431d16306d8',
              r: r,
            ),
    );
    const secret =
        'daf4dd00a2b68a0858a80450f52c8a7d2ccf87d375e43e216e0c571f089f63e9';
    const r =
        'a6d13fcd7a18442e6076f5e1e7c887ad5de40a019824bdfa9fe740d302e8d861';
    bool? verify(CashuProof proof, {List<String> privateKeys = const []}) =>
        CashuBdhke.verifyProof(
          proof: proof,
          keyset: keyset,
          privateKeys: privateKeys,
        );

    test('accepts the vector', () {
      expect(verify(proof(secret: secret, r: r)), isTrue);
    });

    test('refuses another secret or blinding factor', () {
      expect(verify(proof(secret: 'other', r: r)), isFalse);
      expect(verify(proof(secret: secret, r: secret)), isFalse);
    });

    test('cannot tell without the DLEQ proof or its blinding factor', () {
      expect(verify(proof(secret: secret, withDleq: false)), isNull);
      expect(verify(proof(secret: secret)), isNull);
    });

    // The mint key is the generator, so C is Y and C_ is B_.
    CashuProof signed(String secret) {
      final Y = CashuTools.hashToCurve(secret);
      final blinded = Y + Secp256k1Point.generator * BigInt.two;
      String hex(Secp256k1Point point, {bool compressed = false}) => point
          .toSec1(compressed: compressed)
          .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
          .join();
      final nonce = BigInt.from(3);
      final e = sha256.convert(
        utf8.encode(
          [
            Secp256k1Point.generator * nonce,
            blinded * nonce,
            Secp256k1Point.generator,
            blinded,
          ].map(hex).join(),
        ),
      );
      final s = (BigInt.parse('$e', radix: 16) + nonce) % secp256k1Order;
      return CashuProof(
        keysetId: keyset.id,
        amount: 1,
        secret: secret,
        unblindedSig: hex(Y, compressed: true),
        dleq: CashuDleq(
          e: '$e',
          s: s.toRadixString(16).padLeft(64, '0'),
          r: '2',
        ),
      );
    }

    test('cannot tell when the secret holds conditions it does not check', () {
      expect(verify(signed(secret)), isTrue);
      for (final secret in [
        '["HTLC",{"data":NaN}]',
        '["P2PK",{"nonce":"00","data":"$generatorHex",'
            '"tags":[["sigflag","SIG_ALL"]]}]',
        '["P2PK",{"nonce":"00","data":"$otherKey","data":"$generatorHex"}]',
      ]) {
        expect(
          verify(signed(secret), privateKeys: [generatorKey]),
          isNull,
          reason: secret,
        );
      }
    });

    test('checks a P2PK secret against the private keys', () {
      final locked = '["P2PK",{"nonce":"00","data":"$generatorHex"}]';
      for (final secret in [locked, ' $locked', locked.replaceAll(':', ': ')]) {
        expect(verify(signed(secret), privateKeys: [generatorKey]), isTrue);
        expect(verify(signed(secret), privateKeys: ['2' * 64]), isFalse);
        expect(verify(signed(secret)), isFalse);
      }
      expect(verify(proof(secret: locked)), isNull);
      expect(
        verify(
          proof(secret: locked, r: r),
          privateKeys: [generatorKey],
        ),
        isFalse,
      );
      expect(verify(signed('["P2PK",{"nonce":"00","data":"02aa"}]')), isFalse);
    });
  });

  test('a token keeps the witness and DLEQ, and the mint only the witness', () {
    final proof = CashuProof(
      keysetId: keyset.id,
      amount: 1,
      secret: 'secret',
      unblindedSig: generatorHex,
      witness: '{"signatures":["aa"]}',
      dleq: CashuDleq(e: 'aa' * 32, s: 'bb' * 32, r: 'cc' * 32),
    );
    final decoded = CashuTokenEncoder.decodedToken(
      CashuToken(
        proofs: [proof],
        memo: '',
        unit: 'sat',
        mintUrl: 'https://mint.example',
      ).toV4TokenString(),
    )!.proofs.single;

    expect(decoded.witness, proof.witness);
    expect(decoded.dleq!.toJson(), proof.dleq!.toJson());
    expect(decoded.toServerMap().keys, [
      'id',
      'amount',
      'secret',
      'C',
      'witness',
    ]);
  });
}
