import 'dart:async';

/// A blob an authorization may cover: the key of its record, its sha256, and
/// the domains of the servers it goes to.
typedef Coverage = ({String key, String sha256, Set<String> domains});

/// The kind 24242 authorizations of the records queued under each account.
/// One covers several blobs of an account, with one `x` tag each (BUD-11),
/// and the later attempts of their records reuse it, so that a remote signer
/// is asked once for a batch of records rather than once per record and
/// retry.
class Authorizations {
  /// Covers a signer waiting on its user and an upload taking hours. The
  /// event is scoped to its blobs and their servers, so a replay can only
  /// send them there.
  static const validity = Duration(days: 1);

  /// Half of [validity], so that a reused authorization still has 12 hours
  /// to run.
  static const reuse = Duration(hours: 12);

  /// The most blobs one authorization covers, which keeps its header around
  /// 4 KB.
  static const maxBlobs = 32;

  final Map<String, List<Authorization>> _byAccount = {};
  final Map<String, Future<void>> _planning = {};

  /// Keys of the records a server answered 401 to an authorization covering
  /// other blobs too, in case it reads only one `x` tag: theirs cover them
  /// alone.
  final Set<String> _alone = {};

  /// An authorization of [account] covering [blob] at [now]: one signed or
  /// being signed less than [reuse] ago, or else a new one [sign] makes for
  /// [blob] and the blobs of [others] no authorization covers yet, up to
  /// [maxBlobs]. Plans one authorization of an account at a time, so that
  /// the records attempted together share it.
  Future<Authorization> cover(
    String account,
    Coverage blob, {
    required int Function() now,
    required Future<List<Coverage>> Function() others,
    required Future<String> Function(
      List<String> sha256s,
      Set<String> domains,
      int signedAt,
    )
    sign,
  }) {
    final planned = (_planning[account] ?? Future.value()).then((_) async {
      final at = now();
      final kept = _byAccount[account] ??= [];
      kept.removeWhere((authorization) => !authorization._reusableAt(at));
      final alone = _alone.contains(blob.key);
      for (final authorization in kept) {
        if (authorization._covers(blob) && (!alone || !authorization.shared)) {
          return authorization;
        }
      }
      final sha256s = [blob.sha256];
      final domains = {...blob.domains};
      if (!alone) {
        for (final other in await others()) {
          if (sha256s.length == maxBlobs) break;
          if (_alone.contains(other.key) ||
              sha256s.contains(other.sha256) ||
              kept.any((authorization) => authorization._covers(other))) {
            continue;
          }
          sha256s.add(other.sha256);
          domains.addAll(other.domains);
        }
      }
      final authorization = Authorization._(
        sign(sha256s, domains, at),
        sha256s.toSet(),
        domains,
        at,
      );
      kept.add(authorization);
      unawaited(
        authorization.header.then(
          (_) {},
          onError: (Object _) => kept.remove(authorization),
        ),
      );
      return authorization;
    });
    _planning[account] = planned.then((_) {}, onError: (Object _) {});
    return planned;
  }

  /// The record of [key] gets authorizations covering its blob alone.
  void alone(String key) => _alone.add(key);
}

/// A kind 24242 authorization, signed or being signed.
final class Authorization {
  /// The `Authorization` header carrying it, once signed.
  final Future<String> header;

  final Set<String> _sha256s;
  final Set<String> _domains;
  final int _signedAt;

  Authorization._(this.header, this._sha256s, this._domains, this._signedAt);

  /// Whether it covers other blobs than one.
  bool get shared => _sha256s.length > 1;

  bool _covers(Coverage blob) =>
      _sha256s.contains(blob.sha256) && _domains.containsAll(blob.domains);

  /// A clock set back before it was signed signs again rather than trust it.
  bool _reusableAt(int now) =>
      _signedAt <= now && now - _signedAt < Authorizations.reuse.inMilliseconds;
}
