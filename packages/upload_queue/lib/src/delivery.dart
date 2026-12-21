import 'dart:async';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:http/http.dart' as http;

import 'authorizations.dart';
import 'blossom_http.dart' as blossom;
import 'queued_upload.dart';

/// What stops an attempt in flight.
final class Stops {
  /// Completed by `remove`, a `clear*` method or `dispose`: the attempt ends
  /// and records nothing.
  final cancelled = Completer<void>();

  final Set<void Function()> _abortsOffline = {};
  bool _wentOffline = false;

  /// Whether going offline aborted a request of the attempt, which then
  /// counts as offline.
  bool get wentOffline => _wentOffline;

  void cancel() {
    if (!cancelled.isCompleted) cancelled.complete();
  }

  /// Aborts the requests in flight. Those the attempt sends later run.
  void goOffline() {
    if (_abortsOffline.isEmpty) return;
    _wentOffline = true;
    for (final abort in [..._abortsOffline]) {
      abort();
    }
  }
}

/// What an attempt needs before it sends anything: the size of the blob, the
/// header of the kind 24242 event authorizing its upload, and whether that
/// event covers other blobs too.
typedef Authorized = ({int size, String header, bool shared});

/// The requests of the attempts of an `UploadQueue`: signs their
/// authorization, asks the servers which endpoints they take (BUD-01) and
/// checks a large blob with them (BUD-06), then sends it to them (BUD-13,
/// else BUD-02), or has them mirror it (BUD-13, else BUD-04).
class Delivery {
  final BlossomCache _cache;
  final http.Client _client;
  final AuthAccounts? _accounts;
  final LocalSignerFactory? _signerFactory;
  final int _checkMinSize;
  final Duration _checkTimeout;
  final Duration? _stallTimeout;
  final int? _mirrorMinSize;
  final int Function() _now;
  final Future<List<QueuedUpload>> Function(String account) _activeOf;
  final Authorizations _authorizations = Authorizations();

  /// The `OPTIONS /<sha256>` of each server, so that one is asked once
  /// while the queue runs, by the attempts sending to it at once included.
  final Map<BlossomServerUrl, Future<void>> _discoveries = {};

  /// Whether each server takes `PUT /<sha256>` uploads (BUD-13), as its
  /// `OPTIONS` said or a path upload found out. `PUT /upload` while unknown.
  final Map<BlossomServerUrl, bool> _pathUpload = {};

  /// Whether each server takes `POST /<sha256>` mirrors (BUD-13), as its
  /// `OPTIONS` said or a mirror request found out. Tried while unknown.
  final Map<BlossomServerUrl, bool> _pathMirror = {};

  /// The servers that answered a BUD-04 mirror request as if they lacked it.
  final Set<BlossomServerUrl> _withoutLegacyMirror = {};

  /// [activeOf] gives the records still to send of an account, in the order
  /// they were queued, which an authorization of that account may cover.
  Delivery({
    required BlossomCache cache,
    required http.Client client,
    required AuthAccounts? accounts,
    required LocalSignerFactory? signerFactory,
    required int checkMinSize,
    required Duration checkTimeout,
    required Duration? stallTimeout,
    required int? mirrorMinSize,
    required int Function() now,
    required Future<List<QueuedUpload>> Function(String account) activeOf,
  }) : _cache = cache,
       _client = client,
       _accounts = accounts,
       _signerFactory = signerFactory,
       _checkMinSize = checkMinSize,
       _checkTimeout = checkTimeout,
       _stallTimeout = stallTimeout,
       _mirrorMinSize = mirrorMinSize,
       _now = now,
       _activeOf = activeOf;

  /// Authorizes the upload of [record]'s blob to [targets], once the blob is
  /// found in the cache, so that no signer is asked for a blob that is gone.
  /// Returns null when [cancellation] completes before the signer answers.
  Future<Authorized?> authorize(
    QueuedUpload record,
    List<BlossomServerUrl> targets,
    Completer<void> cancellation,
  ) async {
    final descriptor = await _cache.head(record.sha256);
    if (descriptor == null) throw const MissingBlob();
    final header = await _header(record, targets, cancellation);
    return header == null
        ? null
        : (size: descriptor.size, header: header.header, shared: header.shared);
  }

  /// Whether a blob of [size] bytes is mirrored between servers rather than
  /// uploaded to each.
  bool mirrors(int size) => switch (_mirrorMinSize) {
    final min? => size >= min,
    null => false,
  };

  /// Sends [record]'s blob to [targets] with [authorized], once each told
  /// the endpoints it takes, and checking it with them first when it is
  /// large. Hands each server's answer to [onAnswer] as soon as it comes
  /// back, so a slower server never holds back the others, and the bytes
  /// each upload sent so far to [onProgress]. Returns early once [stops]
  /// cancels it.
  ///
  /// A blob of at least `mirrorMinSize` bytes is mirrored to [targets] from
  /// [sources], servers that hold it already, or else from the first target
  /// once it took the upload. A target that does not mirror it gets the
  /// upload.
  Future<void> send(
    QueuedUpload record,
    List<BlossomServerUrl> targets,
    Authorized authorized,
    Stops stops,
    Future<void> Function(BlossomServerUrl server, blossom.BlossomAnswer answer)
    onAnswer, {
    List<BlossomServerUrl> sources = const [],
    void Function(BlossomServerUrl server, int sent)? onProgress,
  }) async {
    final size = authorized.size;
    final (stopped, _) = await (
      size < _checkMinSize
          ? Future.value(const <BlossomServerUrl, blossom.BlossomAnswer>{})
          : _check(record, targets, size, authorized.header, stops),
      _discover(record, targets, stops),
    ).wait;
    if (stops.cancelled.isCompleted) return;

    Future<void> answered(
      BlossomServerUrl server,
      blossom.BlossomAnswer answer,
    ) {
      if (answer.statusCode == 401 && authorized.shared) {
        _authorizations.alone(record.key);
      }
      return onAnswer(server, answer);
    }

    for (final MapEntry(key: server, value: answer) in stopped.entries) {
      await answered(server, answer);
    }
    final open = [
      for (final server in targets)
        if (!stopped.containsKey(server)) server,
    ];

    Future<blossom.BlossomAnswer?> upload(BlossomServerUrl server) async {
      final answer = await _upload(
        record,
        server,
        authorized,
        stops,
        onProgress == null ? null : (sent) => onProgress(server, sent),
      );
      if (answer != null) await answered(server, answer);
      return answer;
    }

    if (!mirrors(size) || open.isEmpty) {
      await Future.wait(open.map(upload));
      return;
    }
    var from = [
      for (final server in sources) blossom.blobUrl(server, record.sha256),
    ];
    var rest = open;
    if (from.isEmpty) {
      final first = open.first;
      final answer = await upload(first);
      rest = open.sublist(1);
      if (answer == null) return;
      if (!answer.isSuccess) {
        await Future.wait(rest.map(upload));
        return;
      }
      from = [answer.url ?? blossom.blobUrl(first, record.sha256)];
    }

    Future<void> mirrorOrUpload(BlossomServerUrl server) async {
      final answer = await _mirror(
        record,
        server,
        from,
        authorized.header,
        stops,
      );
      if (answer == null) return;
      if (answer.isSuccess || answer.isRefusal) {
        await answered(server, answer);
      } else {
        await upload(server);
      }
    }

    await Future.wait(rest.map(mirrorOrUpload));
  }

  /// Sends [record]'s blob to [server], aborted once it makes no progress for
  /// `stallTimeout`: at `PUT /<sha256>` when the server takes it, at
  /// `PUT /upload` otherwise, or when the path upload finds it lacking.
  /// Resolves to null when [stops] cancels it.
  Future<blossom.BlossomAnswer?> _upload(
    QueuedUpload record,
    BlossomServerUrl server,
    Authorized authorized,
    Stops stops,
    void Function(int sent)? onProgress,
  ) async {
    if (_pathUpload[server] ?? false) {
      final answer = await _put(
        record,
        server,
        authorized,
        stops,
        onProgress,
        path: true,
      );
      if (answer == null || !answer.isUnsupported) return answer;
      _pathUpload[server] = false;
    }
    return _put(record, server, authorized, stops, onProgress, path: false);
  }

  Future<blossom.BlossomAnswer?> _put(
    QueuedUpload record,
    BlossomServerUrl server,
    Authorized authorized,
    Stops stops,
    void Function(int sent)? onProgress, {
    required bool path,
  }) => _send(
    (abort, progress) async {
      final body = await _cache.getStream(record.sha256);
      if (body == null) throw const MissingBlob();
      return blossom.upload(
        _client,
        server,
        body: body,
        size: authorized.size,
        sha256: record.sha256,
        contentType: record.contentType,
        authorization: authorized.header,
        path: path,
        abort: abort,
        onProgress: (sent) {
          progress();
          onProgress?.call(sent);
        },
      );
    },
    stops,
    idle: switch (_stallTimeout) {
      final after? => (
        after: after,
        error: 'no progress for ${after.inSeconds}s',
      ),
      null => null,
    },
  );

  /// Has [server] fetch [record]'s blob [from] the servers that hold it:
  /// with BUD-13, or BUD-04 for a server that lacks it, as its `OPTIONS` or
  /// a request found out. A server that lacks both gets an answer saying so,
  /// and is not asked again. Resolves to null when [stops] cancels it.
  Future<blossom.BlossomAnswer?> _mirror(
    QueuedUpload record,
    BlossomServerUrl server,
    List<String> from,
    String authorization,
    Stops stops,
  ) async {
    final idle = switch (_stallTimeout) {
      final after? => (
        after: after,
        error: 'no answer within ${after.inSeconds}s',
      ),
      null => null,
    };
    if (_pathMirror[server] ?? true) {
      final answer = await _send(
        (abort, _) => blossom.mirror(
          _client,
          server,
          sha256: record.sha256,
          sources: from,
          authorization: authorization,
          abort: abort,
        ),
        stops,
        idle: idle,
      );
      if (answer == null || !answer.isUnsupported) return answer;
      _pathMirror[server] = false;
    }
    if (!_withoutLegacyMirror.contains(server)) {
      final answer = await _send(
        (abort, _) => blossom.legacyMirror(
          _client,
          server,
          sha256: record.sha256,
          source: from.first,
          authorization: authorization,
          abort: abort,
        ),
        stops,
        idle: idle,
      );
      if (answer == null || !answer.isUnsupported) return answer;
      _withoutLegacyMirror.add(server);
    }
    return const blossom.BlossomAnswer(error: 'mirroring not supported');
  }

  /// The header of the kind 24242 event every request of this attempt
  /// carries, and whether it covers other blobs. A record queued under an
  /// account shares one with the other records of the account, see
  /// [Authorizations]. One queued under none is signed by a new throwaway
  /// key. Returns null when [cancellation] completes before the signer
  /// answers.
  Future<({String header, bool shared})?> _header(
    QueuedUpload record,
    List<BlossomServerUrl> targets,
    Completer<void> cancellation,
  ) async {
    final domains = blossom.serverDomains(targets);
    final account = record.account;
    if (account == null) {
      final signer = _signerFactory!.createWithNewKeyPair();
      final header = await _orCancelled(
        _sign(signer, signer.publicKey, [record.sha256], domains, _now()),
        cancellation,
      );
      return header == null ? null : (header: header, shared: false);
    }
    final authorization = await _orCancelled(
      _authorizations.cover(
        account,
        (key: record.key, sha256: record.sha256, domains: domains),
        now: _now,
        others: () => _coverable(account),
        sign: (sha256s, domains, signedAt) async => _sign(
          _accounts?.getAccount(account) ??
              (throw StateError('no account $account to sign with')),
          account,
          sha256s,
          domains,
          signedAt,
        ),
      ),
      cancellation,
    );
    if (authorization == null) return null;
    final header = await _orCancelled(authorization.header, cancellation);
    return header == null
        ? null
        : (header: header, shared: authorization.shared);
  }

  /// The blobs an authorization of [account] may cover besides the one it is
  /// signed for: those of its records with servers to send to, the records
  /// due first.
  Future<List<Coverage>> _coverable(String account) async {
    final now = _now();
    final active = [
      for (final record in await _activeOf(account))
        if (record.owesServers) record,
    ];
    return [
      for (final due in [true, false])
        for (final record in active)
          if ((record.nextAttemptAt <= now) == due)
            (
              key: record.key,
              sha256: record.sha256,
              domains: blossom.serverDomains({
                ...record.remainingServers,
                ...?record.forcedServers,
              }),
            ),
    ];
  }

  /// The header of the authorization of [sha256s] on [domains] that [signer]
  /// signs as [pubkey] at [signedAt].
  Future<String> _sign(
    NostrSigner signer,
    String pubkey,
    List<String> sha256s,
    Set<String> domains,
    int signedAt,
  ) async {
    final event = blossom.uploadAuthorization(
      pubkey: pubkey,
      sha256s: sha256s,
      domains: domains,
      createdAt: signedAt ~/ 1000,
      validity: Authorizations.validity,
    );
    final signed = await signer.sign(event);
    if (signed.pubkey != event.pubkey) {
      throw StateError('signed as ${signed.pubkey} instead of ${event.pubkey}');
    }
    return blossom.authorizationHeader(signed);
  }

  /// [work], or null once [cancellation] completes first.
  static Future<T?> _orCancelled<T extends Object>(
    Future<T> work,
    Completer<void> cancellation,
  ) => Future.any<T?>([work, cancellation.future.then((_) => null)]);

  /// Asks the [targets] not asked yet which endpoints they take at
  /// `/<sha256>` (BUD-01). A server without an answer is asked again at the
  /// next attempt, and one without a usable answer keeps the endpoints of
  /// BUD-02 and the mirror requests that find out. Returns early once
  /// [stops] cancels the attempt.
  Future<void> _discover(
    QueuedUpload record,
    List<BlossomServerUrl> targets,
    Stops stops,
  ) {
    final discoveries = [
      for (final server in targets)
        _discoveries[server] ??=
            _send(
              (abort, _) => blossom.discover(
                _client,
                server,
                sha256: record.sha256,
                abort: abort,
              ),
              stops,
              idle: (
                after: _checkTimeout,
                error: 'no answer within ${_checkTimeout.inSeconds}s',
              ),
            ).then((answer) {
              if (answer?.statusCode == null) {
                _discoveries.remove(server);
              } else if (answer!.methods case final methods?) {
                _pathUpload[server] = methods.contains('PUT');
                _pathMirror[server] = methods.contains('POST');
              }
            }),
    ];
    return Future.any([Future.wait(discoveries), stops.cancelled.future]);
  }

  /// Asks [targets] about [record]'s blob before it is sent (BUD-06), and
  /// gives the answers that stop its upload: a refusal for good, or a denial
  /// the upload would get too. Any other answer, failure or timeout
  /// included, lets the upload go ahead.
  Future<Map<BlossomServerUrl, blossom.BlossomAnswer>> _check(
    QueuedUpload record,
    List<BlossomServerUrl> targets,
    int size,
    String authorization,
    Stops stops,
  ) async {
    final answers = await Future.wait([
      for (final target in targets)
        _send(
          (abort, _) => blossom.checkUpload(
            _client,
            target,
            sha256: record.sha256,
            size: size,
            contentType: record.contentType,
            authorization: authorization,
            abort: abort,
          ),
          stops,
          idle: (
            after: _checkTimeout,
            error: 'no answer within ${_checkTimeout.inSeconds}s',
          ),
        ),
    ]);
    return {
      for (final (i, answer) in answers.indexed)
        if (answer != null && (answer.isRefusal || answer.isDenial))
          targets[i]: answer,
    };
  }

  /// Sends one [request], aborted once [stops] cancels the attempt or the
  /// device goes offline, or once [idle] passes without the request calling
  /// its `progress`. Resolves to null
  /// when cancelled, and stops waiting then even for a client that ignores
  /// the abort.
  Future<blossom.BlossomAnswer?> _send(
    Future<blossom.BlossomAnswer> Function(
      Future<void> abort,
      void Function() progress,
    )
    request,
    Stops stops, {
    ({Duration after, String error})? idle,
  }) {
    final stop = Completer<blossom.BlossomAnswer?>();
    void stopWith(blossom.BlossomAnswer? answer) {
      if (!stop.isCompleted) stop.complete(answer);
    }

    Timer? timer;
    void progress() {
      if (idle == null || stop.isCompleted) return;
      timer?.cancel();
      timer = Timer(
        idle.after,
        () => stopWith(blossom.BlossomAnswer(error: idle.error)),
      );
    }

    void abortOffline() => stopWith(
      const blossom.BlossomAnswer(error: 'aborted: the device went offline'),
    );

    progress();
    stops.cancelled.future.then((_) => stopWith(null));
    stops._abortsOffline.add(abortOffline);
    return Future.any([
      stop.future,
      request(stop.future, progress),
    ]).whenComplete(() {
      timer?.cancel();
      stops._abortsOffline.remove(abortOffline);
    });
  }
}

/// The blob of a record is no longer in the cache.
class MissingBlob implements Exception {
  const MissingBlob();

  @override
  String toString() => 'blob bytes missing from cache';
}
