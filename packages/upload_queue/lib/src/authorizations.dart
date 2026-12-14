/// The kind 24242 authorizations the attempts of each record reuse, by
/// record key, so that a remote signer is not asked on every retry.
class Authorizations {
  /// Covers a signer waiting on its user and an upload taking hours. The
  /// event is scoped to the blob and its servers, so a replay can only send
  /// it there.
  static const validity = Duration(days: 1);

  /// Half of [validity], so that a reused authorization still has 12 hours
  /// to run.
  static const reuse = Duration(hours: 12);

  final Map<String, _Authorization> _byKey = {};

  /// The header signed for [key] if it covers [domains] and is not older
  /// than [reuse] at [now].
  String? reusable(String key, Set<String> domains, int now) {
    _byKey.removeWhere((_, a) => !a.reusableAt(now));
    return switch (_byKey[key]) {
      final reused? when reused.domains.containsAll(domains) => reused.header,
      _ => null,
    };
  }

  /// Keeps [header], signed at [signedAt] for the servers of [domains], for
  /// the next attempts of [key].
  void keep(String key, String header, Set<String> domains, int signedAt) =>
      _byKey[key] = _Authorization(header, domains, signedAt);
}

final class _Authorization {
  final String header;
  final Set<String> domains;
  final int signedAt;

  const _Authorization(this.header, this.domains, this.signedAt);

  /// A clock set back before [signedAt] signs again rather than trust it.
  bool reusableAt(int now) =>
      signedAt <= now && now - signedAt < Authorizations.reuse.inMilliseconds;
}
