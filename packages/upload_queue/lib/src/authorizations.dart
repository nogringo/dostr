import 'dart:async';

import 'package:dostr_blossom_url/dostr_blossom_url.dart';

/// A blob an authorization may cover: its sha256, all the servers of its
/// record, and [targets], those of them it still goes to.
typedef Coverage = ({
  String sha256,
  Set<BlossomServerUrl> servers,
  Set<BlossomServerUrl> targets,
});

/// The kind 24242 authorizations of the records queued under each account.
/// One covers several blobs of an account, with one `x` tag each (BUD-11),
/// and the later attempts of their records reuse it, so that a remote signer
/// is asked once for a batch of records rather than once per record and
/// retry.
///
/// Each server reads the whole event, and a sha256 is all it takes to fetch a
/// blob from a server that asks for no authorization. So one only covers
/// blobs with the same servers, and tells none about a blob it does not get.
class Authorizations {
  /// Covers a signer waiting on its user and an upload taking hours. The
  /// event is scoped to its blobs and their servers, so a replay can only
  /// send them there.
  static const validity = Duration(days: 1);

  /// Half of [validity], so that a reused authorization still has 12 hours
  /// to run.
  static const reuse = Duration(hours: 12);

  /// What an authorization must have left to run when the turn of its blob
  /// comes. A server behind a proxy that reads the whole upload first only
  /// checks it then, hours later on a slow link.
  static const margin = Duration(hours: 3);

  /// The most blobs one authorization covers, which keeps its header around
  /// 4 KB.
  static const maxBlobs = 32;

  /// How long a signature holds back the blobs it does not cover, at most: a
  /// remote signer whose answer got lost never gives it.
  final Duration patience;

  Authorizations({this.patience = const Duration(minutes: 1)});

  /// Whether an authorization signed at [signedAt] has less than [margin] left
  /// to run at [now].
  static bool isExpiring(int signedAt, int now) =>
      now - signedAt >= (validity - margin).inMilliseconds;

  final Map<String, List<Authorization>> _byAccount = {};
  final Map<String, Future<void>> _planning = {};

  /// The servers that answered 401 to an authorization of an account covering
  /// several blobs.
  final Map<(String account, BlossomServerUrl), _Suspect> _suspects = {};

  /// An authorization of [account] covering [blob] at [now]: one signed or
  /// being signed less than [reuse] ago, or else a new one [sign] makes for
  /// [blob] and the blobs of [others] with the same servers that no
  /// authorization covers yet, up to [maxBlobs]. Plans one authorization of
  /// an account at a time, so that the records attempted together share it, and
  /// gives them out in the order they were asked for.
  ///
  /// While the signer is asked for blobs with the same servers, waits for its
  /// answer first, up to [patience], so that the blobs queued meanwhile share
  /// the next authorization rather than take one each. Gives null once
  /// [cancellation] completes before one is planned.
  ///
  /// It covers [blob] alone for a server that reads only one `x` tag, or to
  /// find out whether one does, see [answered]. [owes] tells whether the
  /// account still owes a blob to a server.
  Future<Authorization?> cover(
    String account,
    Coverage blob, {
    required int Function() now,
    required Future<List<Coverage>> Function() others,
    required bool Function(String sha256, BlossomServerUrl server) owes,
    required Future<String> Function(
      List<String> sha256s,
      Set<BlossomServerUrl> targets,
      int signedAt,
    )
    sign,
    required Completer<void> cancellation,
  }) async {
    while (true) {
      final before = _planning[account];
      // Chained on the future returned instead, the next plan would run before
      // the caller gets this one, and the last caller would go first.
      final planned = Completer<void>();
      _planning[account] = planned.future;
      await before;
      final Authorization? pending;
      try {
        if (cancellation.isCompleted) return null;
        final at = now();
        final kept = _byAccount[account] ??= [];
        kept.removeWhere((authorization) => !authorization._reusableAt(at));
        _reviewSuspects(account, blob, at, owes);
        final alone = _isApart(account, blob) || _isAsking(account, blob);
        for (final authorization in kept) {
          if (authorization._covers(blob) &&
              (!alone || !authorization.shared)) {
            return authorization;
          }
        }
        pending = alone
            ? null
            : kept
                  .where((authorization) => _holdsBack(authorization, blob))
                  .firstOrNull;
        if (pending == null) {
          final sha256s = [blob.sha256];
          final targets = {...blob.targets};
          if (!alone) {
            for (final other in await others()) {
              if (sha256s.length == maxBlobs) break;
              // A blob asking a suspect also joins the shared ones, for later.
              final asking = _isAsking(account, other);
              if (_isApart(account, other) ||
                  sha256s.contains(other.sha256) ||
                  !_sameServers(other.servers, blob.servers) ||
                  kept.any(
                    (authorization) =>
                        authorization._covers(other) &&
                        (authorization.shared || !asking),
                  )) {
                continue;
              }
              sha256s.add(other.sha256);
              targets.addAll(other.targets);
            }
          }
          final authorization = Authorization._(
            sign(sha256s, targets, at),
            sha256s.toSet(),
            targets,
            at,
            sharedBy: alone ? null : blob.servers,
          );
          kept.add(authorization);
          unawaited(
            authorization.header.then(
              (_) {},
              onError: (Object _) => kept.remove(authorization),
            ),
          );
          return authorization;
        }
      } finally {
        planned.complete();
      }
      await _answerTo(pending, cancellation);
    }
  }

  /// Whether [blob], which [authorization] does not cover, waits for its
  /// signature, to share the next one with the blobs queued meanwhile. One that
  /// covers [maxBlobs] holds back none, as the next may be as full. Nor does
  /// one for other servers of [blob], which the signer may turn down: it would
  /// then be asked for the same blob again.
  bool _holdsBack(Authorization authorization, Coverage blob) {
    final servers = authorization._sharedBy;
    return servers != null &&
        !authorization._isAnswered &&
        authorization._sha256s.length < maxBlobs &&
        !authorization._sha256s.contains(blob.sha256) &&
        authorization._asked.elapsed < patience &&
        _sameServers(servers, blob.servers);
  }

  /// Completes once the signer answered for [authorization], [patience] has
  /// passed since it was asked, or [cancellation] completes.
  Future<void> _answerTo(
    Authorization authorization,
    Completer<void> cancellation,
  ) async {
    final overdue = Completer<void>();
    final timer = Timer(
      patience - authorization._asked.elapsed,
      overdue.complete,
    );
    await Future.any([
      authorization._answered,
      overdue.future,
      cancellation.future,
    ]);
    timer.cancel();
  }

  /// Records that [server] took the blob [sha256] at [now], or answered it
  /// 401, with an authorization of [account] that is [shared] with other blobs
  /// or not.
  ///
  /// A 401 to a shared one comes from a server that refuses the account, or
  /// that reads only one `x` tag. So that blob gets one covering it alone:
  /// once it is taken, the others each get theirs too, and once it is refused,
  /// they all go on sharing. What that told holds for [reuse].
  void answered(
    String account,
    String sha256,
    BlossomServerUrl server, {
    required bool accepted,
    required bool shared,
    required int now,
  }) {
    final suspect = _suspects[(account, server)];
    if (!shared) {
      if (suspect == null || suspect.readsOneTag != null) return;
      suspect.readsOneTag = accepted;
      if (!accepted) {
        // Kept, it would expire apart from the shared ones, and be signed
        // again on its own each time.
        _byAccount[account]?.removeWhere(
          (kept) => !kept.shared && kept._sha256s.contains(sha256),
        );
      }
    } else if (!accepted &&
        (suspect == null || !_isRecent(suspect.since, now))) {
      _suspects[(account, server)] = _Suspect(sha256, now);
    }
  }

  /// Forgets the suspects among the targets of [blob] that are due another
  /// look at [now], and has it ask those the blob asking is not owed to
  /// anymore.
  void _reviewSuspects(
    String account,
    Coverage blob,
    int now,
    bool Function(String sha256, BlossomServerUrl server) owes,
  ) {
    for (final server in blob.targets) {
      final suspect = _suspects[(account, server)];
      if (suspect == null) continue;
      if (!_isRecent(suspect.since, now)) {
        _suspects.remove((account, server));
      } else if (suspect.readsOneTag == null && !owes(suspect.asking, server)) {
        suspect.asking = blob.sha256;
      }
    }
  }

  /// Whether a target of [blob] reads only one `x` tag.
  bool _isApart(String account, Coverage blob) => blob.targets.any(
    (server) => _suspects[(account, server)]?.readsOneTag ?? false,
  );

  /// Whether [blob] asks one of its targets whether it does.
  bool _isAsking(String account, Coverage blob) => blob.targets.any(
    (server) => switch (_suspects[(account, server)]) {
      _Suspect(readsOneTag: null, :final asking) => asking == blob.sha256,
      _ => false,
    },
  );

  /// Whether what dates from [since] still holds at [now]. A clock set back
  /// before it starts over rather than trust it.
  static bool _isRecent(int since, int now) =>
      since <= now && now - since < reuse.inMilliseconds;

  static bool _sameServers(Set<BlossomServerUrl> a, Set<BlossomServerUrl> b) =>
      a.length == b.length && a.containsAll(b);
}

/// A server that answered 401 to an authorization covering several blobs.
final class _Suspect {
  /// The sha256 of the blob sent to it with an authorization covering it
  /// alone, to find out.
  String asking;

  final int since;

  /// Whether it reads only one `x` tag rather than refuse the account, null
  /// until it answers [asking].
  bool? readsOneTag;

  _Suspect(this.asking, this.since);
}

/// A kind 24242 authorization, signed or being signed.
final class Authorization {
  /// The `Authorization` header carrying it, once signed.
  final Future<String> header;

  final int signedAt;

  final Set<String> _sha256s;
  final Set<BlossomServerUrl> _targets;

  /// All the servers of the records it is for, or null when it was made for a
  /// blob apart from the others.
  final Set<BlossomServerUrl>? _sharedBy;

  final Stopwatch _asked = Stopwatch()..start();
  bool _isAnswered = false;

  /// Completes once [header] does, whether or not it was signed.
  late final Future<void> _answered;

  Authorization._(
    this.header,
    this._sha256s,
    this._targets,
    this.signedAt, {
    required Set<BlossomServerUrl>? sharedBy,
  }) : _sharedBy = sharedBy {
    void answered([Object? _]) => _isAnswered = true;
    _answered = header.then(answered, onError: answered);
  }

  /// Whether it covers other blobs than one.
  bool get shared => _sha256s.length > 1;

  bool _covers(Coverage blob) =>
      _sha256s.contains(blob.sha256) && _targets.containsAll(blob.targets);

  bool _reusableAt(int now) => Authorizations._isRecent(signedAt, now);
}
