import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dostr_cashu_protocol/dostr_cashu_protocol.dart';
import 'package:dostr_cashu_protocol/src/encoding.dart';
import 'package:dostr_secp256k1/dostr_secp256k1.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'tools/fake_mint.dart';

String scalar(int value) => value.toRadixString(16).padLeft(64, '0');
String key(int value) =>
    CashuKeypair.fromPrivateKeyHex(scalar(value)).publicKey;

List<String> signaturesOf(String witness) =>
    ((jsonDecode(witness) as Map)['signatures'] as List).cast<String>();

bool signs(String signature, String secret, String publicKey) => Schnorr.verify(
  sha256.convert(utf8.encode(secret)).bytes,
  hexToBytes(signature),
  hexToBytes(publicKey).sublist(1),
);

/// What a mint checks of a pathway: enough of its keys signed (NUT-11).
bool accepts(String witness, String secret, List<String> keys, int required) =>
    keys
        .where(
          (key) => signaturesOf(
            witness,
          ).any((signature) => signs(signature, secret, key)),
        )
        .length >=
    required;

void main() {
  final locktime = DateTime.fromMillisecondsSinceEpoch(1755561600 * 1000);
  final expired = locktime.add(const Duration(seconds: 1));

  // https://github.com/cashubtc/nuts/blob/main/legacy/tests/11-test.md
  group('the vectors of NUT-11', () {
    const multisig =
        '["P2PK",{"nonce":"395162bf2d0add3c66aea9f22c45251dbee6e04bd9282addbb366a94cd4fb482","data":"03ab50a667926fac858bac540766254c14b2b0334d10e8ec766455310224bbecf4","tags":[["locktime","21"],["pubkeys","0229a91adec8dd9badb228c628a07fc1bf707a9b7d95dd505c490b1766fa7dc541","033281c37677ea273eb7183b783067f5244933ef78d8c3f15b1a77cb246099c26e"],["n_sigs","2"],["refund","03ab50a667926fac858bac540766254c14b2b0334d10e8ec766455310224bbecf4","033281c37677ea273eb7183b783067f5244933ef78d8c3f15b1a77cb246099c26e"]]}]';
    const single =
        '["P2PK",{"nonce":"859d4935c4907062a6297cf4e663e2835d90d97ecdd510745d32f6816323a41f","data":"0249098aa8b9d2fbec49ff8598feb17b592b986e62319a4fa488a3dc36387157a7","tags":[["sigflag","SIG_INPUTS"]]}]';

    test('are signed over the same message', () {
      final lock = CashuP2pk.parse(multisig)!;
      expect(lock.requiredSignatures, 2);
      expect(lock.publicKeys, hasLength(3));
      expect(lock.refundKeys, hasLength(2));
      expect(lock.requiredRefundSignatures, 1);
      expect(lock.locktime, 21);
      expect(
        accepts(
          '{"signatures":["6a4dd46f929b4747efe7380d655be5cfc0ea943c679a409ea16d4e40968ce89de885d995937d5b85f24fa33a25df10990c5e11d5397199d779d5cf87d42f6627","0c266fffe2ea2358fb93b5d30dfbcefe52a5bb53d6c85f37d54723613224a256165d20dd095768f168ab2e97bc5a879f7c2a84eee8963c9bcedcd39552dbe093"]}',
          lock.secret,
          lock.publicKeys,
          lock.requiredSignatures,
        ),
        isTrue,
      );
      expect(
        accepts(
          '{"signatures":["d39631363480adf30433ee25c7cec28237e02b4808d4143469d4f390d4eae6ec97d18ba3cc6494ab1d04372f0838426ea296f25cb4bd8bddb296adc292eeaa96"]}',
          lock.secret,
          lock.refundKeys,
          lock.requiredRefundSignatures,
        ),
        isTrue,
      );
      final basic = CashuP2pk.parse(single)!;
      expect(
        signs(
          '60f3c9b766770b46caac1d27e1ae6b77c8866ebaeba0b9489fe6a15a837eaa6fcd6eaa825499c72ac342983983fd3ba3a8a41f56677cc99ffd73da68b59e1383',
          basic.secret,
          basic.publicKeys.single,
        ),
        isTrue,
      );
    });

    test('tell the signature flag', () {
      expect(CashuP2pk.parse(single)!.isSigAll, isFalse);
      final all = CashuP2pk.parse(single.replaceAll('SIG_INPUTS', 'SIG_ALL'))!;
      expect(all.isSigAll, isTrue);
      expect(all.witness(privateKeys: [scalar(3)]), isNull);
    });
  });

  group('a lock', () {
    test('to one key is spent by it, whatever its parity', () {
      final lock = CashuP2pk.toKeys([key(3)]);
      final other = CashuP2pk.toKeys(['03${key(3).substring(2)}']);
      expect(lock.secret, isNot(other.secret));
      for (final lock in [lock, other]) {
        final witness = lock.witness(privateKeys: [scalar(4), scalar(3)])!;
        expect(accepts(witness, lock.secret, lock.publicKeys, 1), isTrue);
        expect(lock.witness(privateKeys: [scalar(3)]), witness);
        expect(lock.witness(privateKeys: [scalar(4)]), isNull);
        expect(lock.canSpend(), isFalse);
      }
    });

    test('to several keys takes as many signatures as it needs', () {
      final lock = CashuP2pk.toKeys([
        key(3),
        key(4),
        key(5),
      ], requiredSignatures: 2);
      expect(lock.canSpend(privateKeys: [scalar(3)]), isFalse);
      expect(lock.canSpend(privateKeys: [scalar(3), scalar(3)]), isFalse);
      final witness = lock.witness(
        privateKeys: [scalar(5), scalar(4), scalar(3)],
      )!;
      expect(signaturesOf(witness), [
        lock.sign(scalar(3)),
        lock.sign(scalar(4)),
      ]);
      expect(accepts(witness, lock.secret, lock.publicKeys, 2), isTrue);
    });

    test('opens to the refund keys once it expired', () {
      final lock = CashuP2pk.toKeys(
        [key(3)],
        locktime: 1755561600,
        refundKeys: [key(4), key(5)],
        requiredRefundSignatures: 2,
      );
      final refund = [scalar(4), scalar(5)];
      expect(lock.witness(privateKeys: refund, now: locktime), isNull);
      final witness = lock.witness(privateKeys: refund, now: expired)!;
      expect(accepts(witness, lock.secret, lock.refundKeys, 2), isTrue);
      // no mix of the two pathways
      expect(lock.canSpend(privateKeys: [scalar(4)], now: expired), isFalse);
      expect(lock.canSpend(privateKeys: [scalar(3)], now: expired), isTrue);
      expect(lock.isOpen(now: expired), isFalse);
    });

    test('without refund keys opens to anyone once it expired', () {
      final lock = CashuP2pk.toKeys([key(3)], locktime: 1755561600);
      expect(lock.isOpen(now: locktime), isFalse);
      expect(lock.canSpend(now: expired), isTrue);
      expect(lock.witness(privateKeys: [], now: expired), isNull);
    });

    test('refuses what a mint would not spend', () {
      for (final make in [
        () => CashuP2pk.toKeys([]),
        () => CashuP2pk.toKeys(['02aa']),
        () => CashuP2pk.toKeys([key(3).substring(2)]),
        () => CashuP2pk.toKeys([key(3), key(3).toUpperCase()]),
        () => CashuP2pk.toKeys([key(3)], requiredSignatures: 2),
        () => CashuP2pk.toKeys([key(3)], requiredSignatures: 0),
        () => CashuP2pk.toKeys([key(3)], locktime: -1),
        () => CashuP2pk.toKeys([key(3)], refundKeys: [key(4)]),
        () => CashuP2pk.toKeys([key(3)], requiredRefundSignatures: 2),
      ]) {
        expect(make, throwsArgumentError);
      }
    });
  });

  group('parse', () {
    String secret(String tags) =>
        '["P2PK",{"nonce":"00","data":"${key(3)}","tags":$tags}]';

    test('gives null when it is not P2PK', () {
      for (final secret in ['ab' * 32, '["HTLC",{}]', '["P2PK"', '{}', '[]']) {
        expect(CashuP2pk.parse(secret), isNull);
      }
    });

    test('takes a time that is not one as a lock that never expires', () {
      for (final time in ['soon', '-1', '0x10']) {
        expect(
          CashuP2pk.parse(secret('[["locktime","$time"]]'))!.locktime,
          isNull,
        );
      }
    });

    test('ignores other tags', () {
      final lock = CashuP2pk.parse(secret('[["a"],["a","b"]]'))!;
      expect(lock.publicKeys, [key(3)]);
    });

    test('refuses a malformed secret', () {
      final x = key(3).substring(2);
      for (final malformed in [
        '["P2PK"]',
        '["P2PK",{"nonce":"00"}]',
        '["P2PK",{"nonce":"00","data":"02aa"}]',
        for (final tags in [
          '{}',
          '[[]]',
          '[["locktime",21]]',
          '[["locktime",""]]',
          '[["pubkeys"]]',
          '[["n_sigs","1"],["n_sigs","1"]]',
          '[["n_sigs","0"]]',
          '[["n_sigs","2"]]',
          '[["n_sigs_refund","1"]]',
          '[["sigflag","SIG_NONE"]]',
          '[["pubkeys","03$x"]]',
          '[["refund","02$x","03$x"]]',
        ])
          secret(tags),
      ]) {
        expect(
          () => CashuP2pk.parse(malformed),
          throwsFormatException,
          reason: malformed,
        );
      }
    });
  });

  group('the mint gets', () {
    final fake = FakeMint();
    final lock = CashuP2pk.toKeys([key(3)]);
    CashuProof proof(String secret, {String? witness}) => CashuProof(
      keysetId: fake.keyset.id,
      amount: 1,
      secret: secret,
      unblindedSig: fake.expectedC(secret, 1),
      witness: witness,
    );

    late Map<String, dynamic> body;
    final mint = HttpCashuRepository(
      client: MockClient((request) {
        body = jsonDecode(request.body) as Map<String, dynamic>;
        return request.url.path.endsWith('swap')
            ? fake.client.post(request.url, body: request.body)
            : Future.value(http.Response('{"state":"PAID"}', 200));
      }),
    );
    List<Object?> witnesses() => [
      for (final input in body['inputs'] as List) (input as Map)['witness'],
    ];
    Future<void> swap(
      List<CashuProof> proofs, {
      List<String> keys = const [],
    }) => mint.swap(
      mintUrl: fake.keyset.mintUrl,
      proofs: proofs,
      outputs: [fake.output('fresh', 1).blindedMessage],
      privateKeys: keys,
    );

    test('the witness of the locked proofs of a swap', () async {
      await swap([proof('plain'), proof(lock.secret)], keys: [scalar(3)]);
      final [plain, locked] = witnesses();
      expect(plain, isNull);
      expect(accepts(locked! as String, lock.secret, [key(3)], 1), isTrue);
    });

    test('the witness of the locked proofs of a melt', () async {
      await mint.meltTokens(
        mintUrl: fake.keyset.mintUrl,
        quoteId: 'quote',
        proofs: [proof(lock.secret)],
        outputs: const [],
        privateKeys: [scalar(3)],
      );
      expect(
        accepts(witnesses().single! as String, lock.secret, [key(3)], 1),
        isTrue,
      );
    });

    test('as they are the proofs that need no signature of ours', () async {
      final sigAll = lock.secret.replaceAll('SIG_INPUTS', 'SIG_ALL');
      await swap([
        proof(lock.secret, witness: 'mine'),
        proof(sigAll),
        proof('["HTLC",{}]'),
        proof(CashuP2pk.toKeys([key(3)], locktime: 1).secret),
      ]);
      expect(witnesses(), ['mine', null, null, null]);
    });

    test('nothing when the keys cannot spend a proof', () {
      expect(
        swap([proof(lock.secret)], keys: [scalar(4)]),
        throwsArgumentError,
      );
    });

    test('a locked output, which unblinds to a proof of the lock', () async {
      final output = CashuBdhke.createP2pkMsg(
        keysetId: fake.keyset.id,
        amount: 4,
        lock: lock,
      );
      final signatures = await mint.swap(
        mintUrl: fake.keyset.mintUrl,
        proofs: [proof('plain')],
        outputs: [output.blindedMessage],
      );
      final locked = CashuBdhke.unblindSignatures(
        mintSignatures: signatures,
        blindedMessages: [output],
        mintPublicKeys: fake.keyset,
      ).single;
      expect(locked.secret, lock.secret);
      expect(locked.unblindedSig, fake.expectedC(lock.secret, 4));
    });
  });

  test('a v3 keyset takes a CashuLock instead', () {
    expect(
      () => CashuBdhke.createP2pkMsg(
        keysetId: '02${'ab' * 32}',
        amount: 1,
        lock: CashuP2pk.toKeys([key(3)]),
      ),
      throwsArgumentError,
    );
  });
}
