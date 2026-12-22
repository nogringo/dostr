import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'entities/cashu_proof.dart';
import 'keyset_version.dart';
import 'scalars.dart';

/// The secret of a proof locked to public keys, on a keyset older than v3
/// (NUT-11). `CashuLock` is the one of v3 keysets.
///
/// Make one for each output: two outputs with the same secret are the same
/// proof for the mint.
class CashuP2pk {
  /// the secret to blind, as the mint gets it
  final String secret;

  /// The keys that can spend at any time, [requiredSignatures] of them together.
  final List<String> publicKeys;
  final int requiredSignatures;

  /// The unix time in seconds after which [refundKeys] can spend too, or anyone
  /// when there are none. Null when the lock never expires.
  final int? locktime;

  /// The keys that can spend after [locktime], [requiredRefundSignatures] of
  /// them together.
  final List<String> refundKeys;
  final int requiredRefundSignatures;

  /// Whether the signatures cover the whole transaction (`SIG_ALL`), which this
  /// package does not make.
  final bool isSigAll;

  CashuP2pk._({
    required this.secret,
    required this.publicKeys,
    required this.requiredSignatures,
    required this.locktime,
    required this.refundKeys,
    required this.requiredRefundSignatures,
    required this.isSigAll,
  });

  /// Locks to [requiredSignatures] of [publicKeys], and after [locktime], a unix
  /// time in seconds, to [requiredRefundSignatures] of [refundKeys] as well.
  ///
  /// Without [refundKeys], anyone can spend after [locktime]. Public keys are
  /// compressed: put `02` in front of a Nostr one.
  ///
  /// Throws an [ArgumentError] when a key is invalid or twice in a list, or when
  /// there are fewer keys than signatures to give.
  factory CashuP2pk.toKeys(
    List<String> publicKeys, {
    int requiredSignatures = 1,
    int? locktime,
    List<String> refundKeys = const [],
    int requiredRefundSignatures = 1,
  }) {
    if (publicKeys.isEmpty) {
      throw ArgumentError.value(publicKeys, 'publicKeys', 'must not be empty');
    }
    if (locktime != null && locktime < 0) {
      throw ArgumentError.value(locktime, 'locktime', 'negative');
    }
    if (locktime == null && refundKeys.isNotEmpty) {
      throw ArgumentError.notNull('locktime');
    }
    final [data, ...others] = [for (final key in publicKeys) key.toLowerCase()];
    final secret = jsonEncode([
      'P2PK',
      {
        'nonce': scalarToHex(randomScalar()),
        'data': data,
        'tags': [
          ['sigflag', 'SIG_INPUTS'],
          if (others.isNotEmpty) ['pubkeys', ...others],
          if (requiredSignatures != 1) ['n_sigs', '$requiredSignatures'],
          if (locktime != null) ['locktime', '$locktime'],
          if (refundKeys.isNotEmpty)
            ['refund', for (final key in refundKeys) key.toLowerCase()],
          if (requiredRefundSignatures != 1)
            ['n_sigs_refund', '$requiredRefundSignatures'],
        ],
      },
    ]);
    try {
      return parse(secret)!;
    } on FormatException catch (error) {
      throw ArgumentError(error.message);
    }
  }

  /// Reads the [secret] of a proof. Null when it is not a P2PK one.
  ///
  /// Throws a [FormatException] on a malformed one, which mints refuse to spend.
  static CashuP2pk? parse(String secret) {
    final Object? json;
    try {
      json = jsonDecode(secret);
    } on FormatException {
      return null;
    }
    if (json is! List || json.firstOrNull != 'P2PK') return null;
    if (json case [
      _,
      {'nonce': String _, 'data': final String data} && final Map fields,
    ]) {
      final tags = _readTags(fields['tags']);
      final publicKeys = [data, ...?tags['pubkeys']];
      final refundKeys = tags['refund'] ?? const [];
      final sigflag = tags['sigflag']?.first ?? 'SIG_INPUTS';
      if (sigflag != 'SIG_INPUTS' && sigflag != 'SIG_ALL') {
        throw FormatException('Unknown signature flag', sigflag);
      }
      _checkKeys(publicKeys);
      _checkKeys(refundKeys);
      return CashuP2pk._(
        secret: secret,
        publicKeys: List.unmodifiable(publicKeys),
        requiredSignatures: _readThreshold(tags['n_sigs'], publicKeys),
        // One that is not a time is a lock that never expires.
        locktime: _readInteger(tags['locktime']?.first),
        refundKeys: List.unmodifiable(refundKeys),
        requiredRefundSignatures: _readThreshold(
          tags['n_sigs_refund'],
          refundKeys,
        ),
        isSigAll: sigflag == 'SIG_ALL',
      );
    }
    throw FormatException('Not a P2PK secret', secret);
  }

  static const _tagNames = {
    'sigflag',
    'pubkeys',
    'n_sigs',
    'locktime',
    'refund',
    'n_sigs_refund',
  };

  static Map<String, List<String>> _readTags(Object? json) {
    final tags = <String, List<String>>{};
    if (json == null) return tags;
    if (json is! List) throw const FormatException('Invalid P2PK tags');
    for (final tag in json) {
      if (tag is! List ||
          tag.isEmpty ||
          tag.any((value) => value is! String || value.isEmpty)) {
        throw const FormatException('Invalid P2PK tag');
      }
      final [name, ...values] = tag.cast<String>();
      if (!_tagNames.contains(name)) continue;
      if (values.isEmpty || tags.containsKey(name)) {
        throw FormatException('P2PK tag without a value, or twice', name);
      }
      tags[name] = values;
    }
    return tags;
  }

  // Not int.tryParse alone, which takes signs, spaces and 0x.
  static int? _readInteger(String? value) =>
      value != null && RegExp(r'^[0-9]+$').hasMatch(value)
      ? int.tryParse(value)
      : null;

  static int _readThreshold(List<String>? tag, List<String> keys) {
    if (tag == null) return 1;
    final threshold = _readInteger(tag.first);
    if (threshold == null || threshold < 1 || threshold > keys.length) {
      throw FormatException(
        'Not a number of signatures that ${keys.length} keys can give',
        tag.first,
      );
    }
    return threshold;
  }

  static void _checkKeys(List<String> keys) {
    keys.forEach(parseCompressedPoint);
    if (keys.map(_xOf).toSet().length != keys.length) {
      throw const FormatException('A P2PK key is there twice');
    }
  }

  // A signature does not tell the parity of its key.
  static String _xOf(String publicKey) => publicKey.substring(2).toLowerCase();

  bool _isExpired(DateTime? now) {
    final time = locktime;
    return time != null &&
        (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000 > time;
  }

  /// Whether anyone can spend the proof now, without a witness.
  bool isOpen({DateTime? now}) => refundKeys.isEmpty && _isExpired(now);

  /// Whether [privateKeys] are enough to spend the proof now.
  bool canSpend({List<String> privateKeys = const [], DateTime? now}) =>
      isOpen(now: now) || _signers(privateKeys, now) != null;

  /// The witness that spends the proof with [privateKeys]. Null when they are
  /// not enough now, or when the lock [isSigAll].
  ///
  /// [now] defaults to the clock of the device, and the mint goes by its own.
  String? witness({required List<String> privateKeys, DateTime? now}) {
    if (isSigAll) return null;
    final signers = _signers(privateKeys, now);
    return signers == null
        ? null
        : jsonEncode({'signatures': signers.map(sign).toList()});
  }

  /// The signature of the proof with [privateKey], for a lock that needs several
  /// signers: the witness is the JSON `{"signatures": [...]}` of them all. Not
  /// for a lock that [isSigAll].
  String sign(String privateKey) =>
      signDigest(sha256.convert(utf8.encode(secret)).bytes, privateKey);

  List<String>? _signers(List<String> privateKeys, DateTime? now) {
    final byX = {
      for (final key in privateKeys) _xOf(publicKeyOf(parseScalar(key))): key,
    };
    List<String>? pick(List<String> keys, int required) {
      final own = [for (final key in keys) ?byX[_xOf(key)]];
      return own.length < required ? null : own.take(required).toList();
    }

    return pick(publicKeys, requiredSignatures) ??
        (_isExpired(now) ? pick(refundKeys, requiredRefundSignatures) : null);
  }

  /// [proofs], where each one locked by a P2PK secret, on a keyset older than
  /// v3, carries the witness that [privateKeys] give.
  ///
  /// One that has a witness already keeps it, and one that anyone can spend or
  /// that is locked with `SIG_ALL` stays as it is. Throws an [ArgumentError] on one
  /// that [privateKeys] cannot spend now, and a [FormatException] on a malformed
  /// secret.
  static List<CashuProof> signProofs(
    List<CashuProof> proofs, {
    List<String> privateKeys = const [],
  }) => [
    for (final (i, proof) in proofs.indexed) _signProof(proof, i, privateKeys),
  ];

  static CashuProof _signProof(
    CashuProof proof,
    int index,
    List<String> privateKeys,
  ) {
    if (isV3KeysetId(proof.keysetId) || proof.witness != null) return proof;
    final lock = parse(proof.secret);
    if (lock == null || lock.isSigAll) return proof;
    final witness = lock.witness(privateKeys: privateKeys);
    if (witness != null) return proof.copyWith(witness: witness);
    if (lock.isOpen()) return proof;
    throw ArgumentError(
      'the proof at index $index cannot be spent with these keys now',
      'proofs',
    );
  }
}
