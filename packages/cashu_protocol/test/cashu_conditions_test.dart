import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dostr_cashu_protocol/dostr_cashu_protocol.dart';
import 'package:dostr_cashu_protocol/src/encoding.dart';
import 'package:dostr_secp256k1/dostr_secp256k1.dart';
import 'package:test/test.dart';

// The vectors of https://github.com/cashubtc/nuts/tree/main/tests, 10, 18 and
// 28, whose keys are small scalars.
String scalar(int value) => value.toRadixString(16).padLeft(64, '0');
String key(int value) =>
    CashuKeypair.fromPrivateKeyHex(scalar(value)).publicKey;

const keysetId =
    '022546ab0a2dee9f79510f4e20a4e3d9e894a97361047c594902573a7e64f9d701';
const threshold =
    '00010200010104002102f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9';
const threshold2of2 =
    '00010200010204004202f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f902e493dbf1c10d80f3581e4904930b1404cc6c13900ee0758474fa94abe8c4cd13';
const after =
    '00020200010104002102e493dbf1c10d80f3581e4904930b1404cc6c13900ee0758474fa94abe8c4cd1306000468a3be80';
const afterBlinded =
    '000202000101040021039ca57991c48db95252bff61e02c31cf9b1e9ec2ef27d9dee33db6f0324e6ca8106000468a3be80';
const hashlock =
    '00030200010104002102f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9080020a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1';
const commit =
    '000408002064451ff981aa92887b070762e97302df00a0ab97a853c323394b0a9cfaf46fae';
const afterTime = 1755561600;

const bearerSecret =
    '0240c186f3e19f6f8cd00db81c5266d5c74ddca48ff848efd0e3e125b2846f30d9';
const bearerKey =
    '930c88ad9dc8531c147862d4ef9c0981200ff1f510c0a9e1c024db725a1d56c6';

final inputDigest = sha256
    .convert(utf8.encode('illustrative transaction transcript'))
    .bytes;

CashuConditionLeaf parse(String leaf) => CashuConditionLeaf.parse(leaf);

CashuProof proof(String secret, CashuSpendInfo? info) => CashuProof(
  keysetId: keysetId,
  amount: 1,
  secret: secret,
  unblindedSig: 'aa',
  spendInfo: info,
);

CashuSpendPaths paths(CashuLock lock, [List<int> keys = const []]) =>
    CashuSpendPaths.of(
      proof(lock.secret, lock.spendInfo),
      privateKeys: keys.map(scalar).toList(),
    );

bool verifies(String signature, List<int> digest, String publicKey) =>
    Schnorr.verify(
      digest,
      hexToBytes(signature),
      hexToBytes(publicKey).sublist(1),
    );

/// What a mint checks of a script path witness (NUT-10).
bool mintAccepts(String secret, String witness) {
  final json = jsonDecode(witness) as Map<String, dynamic>;
  final leaf = parse(json['leaf'] as String);
  final control = json['control'] as Map<String, dynamic>;
  var hash = CashuNutroot.leafHash(leaf);
  for (final sibling in control['path'] as List) {
    final pair = [hash, sibling as String]..sort();
    final tag = sha256.convert(utf8.encode('Cashu_NutrootBranch')).bytes;
    hash = sha256.convert([
      ...tag,
      ...tag,
      ...pair.expand(hexToBytes),
    ]).toString();
  }
  if (CashuNutroot.tweakedKey(control['K'] as String, hash) != secret) {
    return false;
  }
  final digest = CashuNutroot.scriptDigest(inputDigest, leaf);
  final signatures = (json['signatures'] as List).cast<String>();
  var next = 0;
  for (final key in leaf.keys) {
    if (next < signatures.length && verifies(signatures[next], digest, key)) {
      next++;
    }
  }
  return next == signatures.length && next >= leaf.requiredSignatures;
}

void main() {
  group('leaves', () {
    test('serialize to the vectors, which parse back', () {
      final leaves = {
        threshold: CashuConditionLeaf.threshold(keys: [key(3)]),
        threshold2of2: CashuConditionLeaf.threshold(
          keys: [key(3), key(4)],
          requiredSignatures: 2,
        ),
        after: CashuConditionLeaf.after(time: afterTime, keys: [key(4)]),
        hashlock: CashuConditionLeaf.hashlock(hash: 'a1' * 32, keys: [key(3)]),
        commit: CashuConditionLeaf.commit(
          hash: sha256.convert(utf8.encode('external data')).toString(),
        ),
      };
      for (final MapEntry(key: hex, value: leaf) in leaves.entries) {
        expect(leaf.serialized, hex);
        expect(parse(hex), leaf);
      }
      expect(parse(after).time, afterTime);
    });

    test('take any time up to 2^53 - 1', () {
      for (final time in [0, 1, 256, 1 << 31, 9007199254740991]) {
        final leaf = CashuConditionLeaf.after(time: time, keys: [key(4)]);
        expect(parse(leaf.serialized).time, time);
      }
      expect(
        () => CashuConditionLeaf.after(time: -1, keys: [key(4)]),
        throwsArgumentError,
      );
    });

    const k3 =
        '02f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9';
    for (final (name, leaf) in [
      ('an unknown field', '${threshold}090004deadbeef'),
      ('an unknown type', '00ff${threshold.substring(4)}'),
      ('an unknown version', '01${threshold.substring(2)}'),
      ('a commit with a threshold', '000402000101${commit.substring(4)}'),
      ('no threshold', '0001040021$k3'),
      ('no time', '0002${threshold.substring(4)}'),
      ('no hash', '0003${threshold.substring(4)}'),
      ('a threshold of 0', '0001020001000400 21$k3'.replaceAll(' ', '')),
      ('a threshold above the keys', '000102000102040021$k3'),
      ('two keys of the same x', '000102000102040042${k3}03${k3.substring(2)}'),
      ('fields out of order', '0001040021${k3}02000101'),
      ('a truncated field', threshold.substring(0, threshold.length - 2)),
      ('a time with a leading zero', '${after.substring(0, 84)}06000200ff'),
      ('nothing', ''),
    ]) {
      test('are refused with $name', () {
        expect(() => parse(leaf), throwsFormatException);
      });
    }

    test('are refused past 512 bytes', () {
      List<String> keys(int count) => [for (var i = 1; i <= count; i++) key(i)];
      expect(CashuConditionLeaf.threshold(keys: keys(15)).keys, hasLength(15));
      expect(
        () => CashuConditionLeaf.threshold(keys: keys(16)),
        throwsArgumentError,
      );
    });
  });

  group('the tree', () {
    test('of three leaves', () {
      final leaves = [parse(threshold), parse(after), parse(hashlock)];
      const root =
          '3d4fbecf46f5c716d7cebd48863f3c4ab89e675e3beb4b3a28f3bd13b49d43ad';
      expect(CashuNutroot.merkleRoot(leaves), root);
      expect(CashuNutroot.merkleRoot(leaves.reversed.toList()), root);
      expect(CashuNutroot.merklePath(leaves, 2), [
        '23e8ff1693496ecad495b7ed3cdd7f8595c52a3adc0b92475835b0fb839116cb',
        '9ed9c0b8907f7af4fce51cbeac218907bbf80ba40f3342df2406bce30616589a',
      ]);
      expect(
        CashuNutroot.tweakedKey(
          '03a3e12cc077e5605f36441046f50c114fcc883b079a34028bed66732e3a419e51',
          root,
        ),
        '022d17fddb224e53e12b40c58ab3e8828d08931640105c52fc4eaf765ed51b9999',
      );
    });

    test('of the same leaf twice', () {
      final leaves = [parse(threshold), parse(threshold)];
      final root = CashuNutroot.merkleRoot(leaves);
      expect(
        root,
        '1eaf291448e2f3c3a4fc00bfd591917bbb807e63af0fb905d054002bddd2cbc6',
      );
      expect(CashuNutroot.merklePath(leaves, 1), [
        CashuNutroot.leafHash(leaves.first),
      ]);
      expect(
        CashuNutroot.tweakedKey(key(6), root),
        '03dd2f11ab23b670222ada50325b5d49cd07e1d7a721d9b52fa2039df1f1b0dbfd',
      );
    });

    test('of five leaves, one of them promoted twice', () {
      final leaves = [
        for (var i = 0; i < 5; i++) CashuConditionLeaf.commit(hash: scalar(i)),
      ];
      const h2 =
          '562fc5b49cf68d9f3d8d9d7ddc3e1f52b4df5cae5258def2bdecc1155b01b4b8';
      expect(
        CashuNutroot.merkleRoot(leaves),
        '08ded689dfa100f1ef1ad68c4e5696e99670bb5a7d0225f34f2f85f3053cde53',
      );
      expect(CashuNutroot.merklePath(leaves, 2), [
        '9226021183059036a870b19486aa04579b406f4eddf11f8ba432cf92b7d13aa8',
      ]);
      expect(CashuNutroot.merklePath(leaves, 3), [
        '4a1354e62955e17a4b4bda00ee145acb2088b81f4253acf4d8d274b2282cfa86',
        '99cac68e791a8c74dcd723f39db7cda19170be30ecfa065d803436c1426349f0',
        h2,
      ]);
    });

    test('holds 1 to 8 leaves', () {
      expect(() => CashuNutroot.merkleRoot([]), throwsArgumentError);
      expect(
        () => CashuNutroot.merkleRoot(List.filled(9, parse(threshold))),
        throwsArgumentError,
      );
    });
  });

  test('the empty tweak', () {
    const secret =
        '03b2bb251c006ae42d9c19f3157d02b3c347b1fb6512885225a8699a06d9233aee';
    expect(CashuNutroot.tweakedKey(key(3)), secret);
    final read = CashuSpendPaths.of(
      proof(secret, CashuSpendInfo(internalKey: key(3))),
      privateKeys: [scalar(3)],
    );
    expect(
      read.privateKey,
      '764c0e0da0d17acb5cc863fbe939211869e04e522c017171a0b71e91d5b6990b',
    );
  });

  group('P2BK', () {
    const e =
        '1cedb9df0c6872188b560ace9e35fd55c2532d53e19ae65b46159073886482ca';
    const ephemeralKey =
        '02a8cda4cf448bfce9a9e46e588c06ea1780fcb94e3bbdf3277f42995d403a8b0c';
    const p =
        'ad37e8abd800be3e8272b14045873f4353327eedeb702b72ddcc5c5adff5129c';
    const publicKey =
        '02771fed6cb88aaac38b8b32104a942bf4b8f4696bc361171b3c7d06fa2ebddf06';

    // (slot, r, blinded key, private key), the last two for the x-only key
    const vectors = [
      (
        0,
        'f43cfecf4d44e109872ed601156a01211c0d9eba0460d5be254a510782a2d4aa',
        '03b7c03eb05a0a539cfc438e81bcf38b65b7bb8685e8790f9b853bfe3d77ad5315',
        '47051623754422cb04bc24c0cfe2c1ddc8db1fcc18f0aa4b477df4aca2adc20e',
      ),
      (
        10,
        '9de35112d62e6343d02301d8f58fef87958e99bb68cfdfa855e04fe18b95b114',
        '032371fc0eef6885062581a3852494e2eab8f384b7dd196281b85b77f94770fac5',
        'f0ab6866fe2da5054db05098b008b042fd0af7b42ca8547137e652137bd6dfb9',
      ),
    ];
    for (final (slot, r, blindedKey, privateKey) in vectors) {
      test('slot $slot', () {
        for (final (public, private) in [(publicKey, e), (ephemeralKey, p)]) {
          expect(
            CashuP2bk.blindingScalar(
              publicKey: public,
              privateKey: private,
              slot: slot,
            ),
            BigInt.parse(r, radix: 16),
          );
        }
        expect(
          CashuP2bk.blindPublicKey(
            publicKey: publicKey,
            ephemeralPrivateKey: e,
            slot: slot,
          ),
          blindedKey,
        );
        String? derive(int slot) => CashuP2bk.derivePrivateKey(
          blindedKey: blindedKey,
          privateKey: p,
          ephemeralKey: ephemeralKey,
          slot: slot,
        );
        expect(derive(slot), privateKey);
        expect(derive(slot + 1), isNull);
      });
    }

    test('the private key of a key whose parity matches', () {
      final natural = CashuKeypair.fromPrivateKeyHex(p).publicKey;
      expect(
        CashuP2bk.derivePrivateKey(
          blindedKey: CashuP2bk.blindPublicKey(
            publicKey: natural,
            ephemeralPrivateKey: e,
            slot: 0,
          ),
          privateKey: p,
          ephemeralKey: ephemeralKey,
          slot: 0,
        ),
        'a174e77b25459f4809a187415af14065b49140c1408860f543444ed59261a605',
      );
    });

    test('a slot is one byte', () {
      expect(
        () => CashuP2bk.blindPublicKey(
          publicKey: publicKey,
          ephemeralPrivateKey: e,
          slot: 256,
        ),
        throwsRangeError,
      );
    });
  });

  group('a proof locked to a key, with a refund', () {
    final lock = CashuLock.toKey(
      key(3),
      leaves: [parse(after)],
      ephemeralPrivateKey: scalar(5),
    );
    final open = DateTime.fromMillisecondsSinceEpoch(afterTime * 1000);
    final early = open.subtract(const Duration(seconds: 1));

    test('is the one of the vector', () {
      expect(
        lock.secret,
        '02d310a4d661e3158e7d360617e739d6bacbf015431b24a43168db0ab99ef8f828',
      );
      expect(lock.spendInfo.ephemeralKey, key(5));
      expect(lock.spendInfo.tree, [after]);
    });

    test('is spent by the receiver at any time', () {
      final receiver = paths(lock, [3]);
      expect(
        receiver.privateKey,
        '31b2e906239bae65b2d23718a037877b46a91b0b92f99fe8a899725f78d008e7',
      );
      final witness =
          jsonDecode(receiver.witness(inputDigest, now: early)!) as Map;
      expect(witness.keys, ['signatures']);
      expect(
        verifies(
          (witness['signatures'] as List).single as String,
          inputDigest,
          lock.secret,
        ),
        isTrue,
      );
    });

    test('is spent by the sender once the refund opens', () {
      final sender = paths(lock, [4]);
      expect(sender.privateKey, isNull);
      expect(sender.isScriptOnly, isFalse);
      expect(sender.leaves, [parse(after)]);
      expect(sender.canSpend(now: early), isFalse);
      expect(sender.witness(inputDigest, now: early), isNull);
      expect(sender.canSpend(now: open), isTrue);
      final witness = sender.witness(inputDigest, now: open)!;
      expect(mintAccepts(lock.secret, witness), isTrue);
      expect((jsonDecode(witness) as Map)['control'], {
        'K':
            '03a3e12cc077e5605f36441046f50c114fcc883b079a34028bed66732e3a419e51',
        'path': <Object>[],
      });
    });

    test('has the script digest that the vector signs', () {
      final digest = CashuNutroot.scriptDigest(inputDigest, parse(after));
      expect(
        bytesToHex(digest),
        'e3b48916cf9e794ad1242edf3120d354cdd252057e2f685f4afef082fe9b5545',
      );
    });

    test('is spent by nobody else', () {
      expect(paths(lock, [6]).canSpend(now: open), isFalse);
      expect(paths(lock).witness(inputDigest, now: open), isNull);
    });

    test('blinds the refund key when asked, which its owner finds', () {
      final blinded = CashuLock.toKey(
        key(3),
        leaves: [parse(after)],
        blindedKeys: {key(4)},
        ephemeralPrivateKey: scalar(5),
      );
      expect(blinded.spendInfo.tree, [afterBlinded]);
      final witness = paths(blinded, [4]).witness(inputDigest, now: open)!;
      expect(mintAccepts(blinded.secret, witness), isTrue);
    });
  });

  test('a proof locked to a key alone is only read by its receiver', () {
    final lock = CashuLock.toKey(key(3));
    expect(lock.spendInfo.internalKey, isNull);
    final spend = paths(lock, [6, 3]);
    expect(
      CashuKeypair.fromPrivateKeyHex(spend.privateKey!).publicKey,
      lock.secret,
    );
    expect(() => paths(lock, [6]), throwsFormatException);
  });

  test('two locks to a key have different secrets', () {
    expect(
      CashuLock.toKey(key(3)).secret,
      isNot(CashuLock.toKey(key(3)).secret),
    );
  });

  group('a proof locked to conditions', () {
    test('is the one of the NUT-18 vector', () {
      final lock = CashuLock.toConditions(
        [parse(after)],
        blindedKeys: {key(4)},
        numsOffset: scalar(7),
        ephemeralPrivateKey: scalar(5),
      );
      expect(
        lock.secret,
        '02fb23814e330739413a6e3982a21916002962002bc101ac105a28e0cf3bcb46d1',
      );
      expect(lock.spendInfo.tree, [afterBlinded]);
      expect(paths(lock).isScriptOnly, isTrue);
      expect(paths(lock, [4]).canSpend(), isTrue);
    });

    test('has no ephemeral key when nothing is blinded', () {
      final lock = CashuLock.toConditions([
        parse(after),
      ], numsOffset: scalar(9));
      expect(
        lock.secret,
        '030b5dc180dd2ef76be0f0319fc5c254511fede8c8563a823d3b0fcd6f9012a0b2',
      );
      expect(lock.spendInfo.ephemeralKey, isNull);
    });

    test('is not spent through a commit leaf', () {
      final lock = CashuLock.toConditions([
        parse(threshold),
        parse(commit),
      ], numsOffset: scalar(7));
      expect(
        lock.secret,
        '028f86ae14b1a813b7093473faf7b1024979dd6da4db0790126daa2922331afce0',
      );
      final spend = paths(lock, [3]);
      expect(mintAccepts(lock.secret, spend.witness(inputDigest)!), isTrue);
      expect(
        () => spend.scriptWitness(
          inputDigest,
          leaf: parse(commit),
          signatures: [],
        ),
        throwsArgumentError,
      );
      expect(
        () => CashuLock.toConditions([parse(commit)]),
        throwsArgumentError,
      );
      expect(() => CashuLock.toConditions([]), throwsArgumentError);
    });

    test('asks for the preimage of a hashlock', () {
      final preimage = scalar(42);
      final lock = CashuLock.toConditions([
        CashuConditionLeaf.hashlock(
          hash: sha256.convert(hexToBytes(preimage)).toString(),
          keys: [key(3)],
        ),
      ]);
      final spend = paths(lock, [3]);
      expect(spend.witness(inputDigest), isNull);
      expect(spend.witness(inputDigest, preimages: [scalar(1)]), isNull);
      final witness = spend.witness(
        inputDigest,
        preimages: [scalar(1), preimage],
      )!;
      expect((jsonDecode(witness) as Map)['preimage'], preimage);
      expect(mintAccepts(lock.secret, witness), isTrue);
    });

    test('can come with its leaves in another order', () {
      final lock = CashuLock.toConditions(
        [parse(threshold), parse(after), parse(hashlock)],
        blindedKeys: {key(4)},
      );
      final info = lock.spendInfo;
      final spend = CashuSpendPaths.of(
        proof(
          lock.secret,
          CashuSpendInfo(
            ephemeralKey: info.ephemeralKey,
            internalKey: info.internalKey,
            numsOffset: info.numsOffset,
            tree: info.tree!.reversed.toList(),
          ),
        ),
        privateKeys: [scalar(4)],
      );
      expect(mintAccepts(lock.secret, spend.witness(inputDigest)!), isTrue);
    });
  });

  group('several signers', () {
    final leaf = parse(threshold2of2);
    final lock = CashuLock.toConditions([leaf]);
    // from the vectors
    const signature3 =
        '828e384961cb05a019d18a9b0512e7ca83aa2c243d42f91ed674073a3712433c6c5a2c2a3618a24f6d819b81ce3a78403a21fd0f0f8664487ef06cf98ef45275';
    const signature4 =
        'f1c05e1cebb17b327f4905626a2226831346c2e1d18150c6d561e2f11f34112fcc4c880e39c545e36408c60fc0a792d6ff2dacfd7ea52bd14b805e459cb835de';

    test('are put in the order of the keys', () {
      final witness = paths(lock).scriptWitness(
        inputDigest,
        leaf: leaf,
        signatures: [signature4, signature3],
      );
      expect((jsonDecode(witness) as Map)['signatures'], [
        signature3,
        signature4,
      ]);
      expect(mintAccepts(lock.secret, witness), isTrue);
    });

    test('have to be enough, each with their own key', () {
      expect(paths(lock, [3]).canSpend(), isFalse);
      expect(paths(lock, [4, 3]).canSpend(), isTrue);
      for (final signatures in [
        [signature3],
        [signature3, signature3],
        [signature3, signature3.replaceRange(0, 2, '00')],
      ]) {
        expect(
          () => paths(
            lock,
          ).scriptWitness(inputDigest, leaf: leaf, signatures: signatures),
          throwsArgumentError,
        );
      }
    });

    test('sign one after the other', () {
      final mine = paths(lock, [4]);
      final witness = mine.scriptWitness(
        inputDigest,
        leaf: leaf,
        signatures: [
          CashuSpendPaths.signLeaf(
            inputDigest,
            leaf,
            mine.privateKeysOf(leaf).single,
          ),
          signature3,
        ],
      );
      expect(mintAccepts(lock.secret, witness), isTrue);
    });
  });

  group('spend info that is refused:', () {
    const nums =
        '028edfebd6fdea3e1d89359af20868a2e76315b36cdb1a79de497a1757ca7bd407';
    const commitSecret =
        '028f86ae14b1a813b7093473faf7b1024979dd6da4db0790126daa2922331afce0';
    final vectors = {
      'k with E': (
        bearerSecret,
        CashuSpendInfo(privateKey: bearerKey, ephemeralKey: key(5)),
      ),
      'k with u': (
        bearerSecret,
        CashuSpendInfo(privateKey: bearerKey, numsOffset: scalar(7)),
      ),
      'k with another K': (
        bearerSecret,
        CashuSpendInfo(privateKey: bearerKey, internalKey: key(3)),
      ),
      'an empty tree': (
        commitSecret,
        CashuSpendInfo(internalKey: nums, numsOffset: scalar(7), tree: []),
      ),
      'u without a tree': (
        commitSecret,
        CashuSpendInfo(internalKey: nums, numsOffset: scalar(7)),
      ),
      'u without K': (
        commitSecret,
        CashuSpendInfo(numsOffset: scalar(7), tree: [threshold, commit]),
      ),
      'a tree without a key': (
        commitSecret,
        CashuSpendInfo(tree: [threshold, commit]),
      ),
      'a leaf left out': (
        commitSecret,
        CashuSpendInfo(
          internalKey: nums,
          numsOffset: scalar(7),
          tree: [threshold],
        ),
      ),
      'a K that hides its conditions': (
        key(3),
        CashuSpendInfo(internalKey: key(3)),
      ),
      'a k of 0': (bearerSecret, CashuSpendInfo(privateKey: scalar(0))),
      'a secret of the other parity': (
        '03${bearerSecret.substring(2)}',
        CashuSpendInfo(privateKey: bearerKey),
      ),
    };
    for (final MapEntry(key: name, value: (secret, info)) in vectors.entries) {
      test(name, () {
        expect(
          () =>
              CashuSpendPaths.of(proof(secret, info), privateKeys: [scalar(3)]),
          throwsFormatException,
        );
      });
    }
  });

  test('a proof without spend info is spent by the key of its secret', () {
    expect(
      CashuSpendPaths.of(
        proof(bearerSecret, null),
        privateKeys: [bearerKey],
      ).privateKey,
      bearerKey,
    );
    expect(CashuSpendPaths.of(proof(bearerSecret, null)).canSpend(), isFalse);
  });

  test('a lock refuses to blind a key that is in no leaf', () {
    expect(
      () => CashuLock.toKey(key(3), blindedKeys: {key(4)}),
      throwsArgumentError,
    );
    expect(() => CashuLock.toKey('02aa'), throwsArgumentError);
  });

  test('a mint lists the leaves it can spend', () {
    final info = CashuMintInfo.fromJson({
      'nuts': {
        '10': {
          'supported': true,
          'leaves': ['0001', '0002'],
        },
      },
    });
    expect(info.nuts[10]!.leaves, contains(CashuLeafType.after.id));
    expect(info.nuts[10]!.leaves, isNot(contains(CashuLeafType.hashlock.id)));
    expect(CashuMintInfo.fromJson(info.toJson()).nuts[10]!.leaves, [
      '0001',
      '0002',
    ]);
  });
}
