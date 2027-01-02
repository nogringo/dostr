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

  /// Whether going offline aborted a request of the attempt since [resume],
  /// which then counts as offline.
  bool get wentOffline => _wentOffline;

  /// Requests go out again after none was in flight.
  void resume() => _wentOffline = false;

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
/// header of the kind 24242 event authorizing its upload, whether that event
/// covers other blobs too, and when it was signed.
typedef Authorized = ({int size, String header, bool shared, int signedAt});

/// Runs [requests] once [server] can take them, with an authorization that is
/// not about to expire, unless the attempt is to leave it out or is cancelled
/// by then. One [resumed] goes before the blobs that server was not asked about
/// yet.
typedef InTurn =
    Future<void> Function(
      BlossomServerUrl server,
      Future<void> Function(Authorized authorized) requests, {
      bool resumed,
    });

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
  final QueuedUpload? Function(String key) _toSend;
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

  /// The servers that denied the last blob of an account, null for the
  /// throwaway keys: they are asked before they are sent another one, whatever
  /// its size.
  final Set<(String? account, BlossomServerUrl)> _denying = {};

  /// Completed as each upload in progress of a blob to mirror ends, by record
  /// key.
  final Map<String, Set<Future<void>>> _uploading = {};

  /// [activeOf] gives the records still to send of an account, in the order
  /// they were queued, which an authorization of that account may cover.
  /// [toSend] gives the record of a key while it is still to send.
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
    required QueuedUpload? Function(String key) toSend,
  }) : _cache = cache,
       _client = client,
       _accounts = accounts,
       _signerFactory = signerFactory,
       _checkMinSize = checkMinSize,
       _checkTimeout = checkTimeout,
       _stallTimeout = stallTimeout,
       _mirrorMinSize = mirrorMinSize,
       _now = now,
       _activeOf = activeOf,
       _toSend = toSend;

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
        : (
            size: descriptor.size,
            header: header.header,
            shared: header.shared,
            signedAt: header.signedAt,
          );
  }

  /// Whether [authorized] is to be signed again before the blob is sent.
  bool isExpiring(Authorized authorized) =>
      Authorizations.isExpiring(authorized.signedAt, _now());

  /// Whether a blob of [size] bytes is mirrored between servers rather than
  /// uploaded to each.
  bool mirrors(int size) => switch (_mirrorMinSize) {
    final min? => size >= min,
    null => false,
  };

  /// Sends [record]'s blob of [size] bytes to [targets], each [inTurn] and as
  /// soon as it told the endpoints it takes and, when the blob is large or the
  /// server denied it or the last one, answered the check, so that a silent
  /// server holds back none of the others. Gives what completes once each of
  /// them is done with, or fails with a [MissingBlob]. Hands each server's
  /// answer to [onAnswer] as soon as it comes back, with whether the blob was
  /// uploaded for it, and the bytes each upload sent so far to [onProgress].
  ///
  /// A blob of at least `mirrorMinSize` bytes is mirrored to [targets] from
  /// [sources], the servers that hold it by then, or else from the first target
  /// ready for it once it took the upload. A target that does not mirror it
  /// gets the upload. Waiting for an upload to mirror it from takes no turn.
  Map<BlossomServerUrl, Future<void>> send(
    QueuedUpload record,
    List<BlossomServerUrl> targets,
    int size,
    Stops stops,
    Future<void> Function(
      BlossomServerUrl server,
      blossom.BlossomAnswer answer, {
      required bool uploaded,
    })
    onAnswer, {
    required InTurn inTurn,
    required List<BlossomServerUrl> Function() sources,
    void Function(BlossomServerUrl server, int sent)? onProgress,
  }) {
    final account = record.account;

    Future<void> answered(
      BlossomServerUrl server,
      Authorized authorized,
      blossom.BlossomAnswer answer, {
      bool uploaded = false,
    }) {
      if (answer.isDenial || (uploaded && answer.isUploadDenial)) {
        _denying.add((account, server));
      } else if (answer.isSuccess) {
        _denying.remove((account, server));
      }
      if (account != null && (answer.isSuccess || answer.statusCode == 401)) {
        _authorizations.answered(
          account,
          record.sha256,
          server,
          accepted: answer.isSuccess,
          shared: authorized.shared,
          now: _now(),
        );
      }
      return onAnswer(server, answer, uploaded: uploaded);
    }

    bool checks(BlossomServerUrl server) =>
        size >= _checkMinSize ||
        _denying.contains((account, server)) ||
        record.denials.containsKey(server);

    /// Whether [server] is to get the blob, once it was asked what it takes.
    Future<bool> ready(BlossomServerUrl server, Authorized authorized) async {
      final (stopped, _) = await (
        checks(server)
            ? _check(record, server, size, authorized.header, stops)
            : Future<blossom.BlossomAnswer?>.value(),
        _discover(record, server, stops),
      ).wait;
      if (stops.cancelled.isCompleted) return false;
      if (stopped == null) return true;
      await answered(server, authorized, stopped);
      return false;
    }

    Future<blossom.BlossomAnswer?> upload(
      BlossomServerUrl server,
      Authorized authorized,
    ) async {
      final answer = await _upload(
        record,
        server,
        authorized,
        stops,
        onProgress == null ? null : (sent) => onProgress(server, sent),
      );
      if (answer != null) {
        await answered(server, authorized, answer, uploaded: true);
      }
      return answer;
    }

    if (!mirrors(size)) {
      return {
        for (final server in targets)
          server: inTurn(server, (authorized) async {
            if (await ready(server, authorized)) {
              await upload(server, authorized);
            }
          }),
      };
    }

    final key = record.key;

    /// The url the first upload of this attempt gave the blob, or none when it
    /// failed.
    List<String>? uploaded;

    Future<void> uploadToMirror(
      BlossomServerUrl server,
      Authorized authorized,
    ) async {
      final ended = Completer<void>();
      (_uploading[key] ??= {}).add(ended.future);
      try {
        final answer = await upload(server, authorized);
        uploaded ??= [
          if (answer != null && answer.isSuccess)
            answer.url ?? blossom.blobUrl(server, record.sha256),
        ];
      } finally {
        final others = _uploading[key]!..remove(ended.future);
        if (others.isEmpty) _uploading.remove(key);
        ended.complete();
      }
    }

    /// Has [server] mirror the blob, or uploads it there, unless uploads in
    /// progress may give where to mirror it from: gives these then.
    Future<Set<Future<void>>?> sendOrWait(
      BlossomServerUrl server,
      Authorized authorized,
    ) async {
      var urls = [...?uploaded];
      if (urls.isEmpty) {
        urls = [
          for (final source in sources())
            blossom.blobUrl(source, record.sha256),
        ];
      }
      if (urls.isNotEmpty) {
        final answer = await _mirror(
          record,
          server,
          urls,
          authorized.header,
          stops,
        );
        if (answer == null) return null;
        if (answer.isSuccess || answer.isRefusal) {
          await answered(server, authorized, answer);
          return null;
        }
      } else if (uploaded == null) {
        if (_uploading[key] case final uploads?) return {...uploads};
      }
      await uploadToMirror(server, authorized);
      return null;
    }

    Future<void> sendInTurns(BlossomServerUrl server) async {
      Set<Future<void>>? uploads;
      await inTurn(server, (authorized) async {
        if (await ready(server, authorized)) {
          uploads = await sendOrWait(server, authorized);
        }
      });
      while (uploads != null && !stops.cancelled.isCompleted) {
        await Future.any([...uploads!, stops.cancelled.future]);
        uploads = null;
        await inTurn(server, resumed: true, (authorized) async {
          uploads = await sendOrWait(server, authorized);
        });
      }
    }

    return {for (final server in targets) server: sendInTurns(server)};
  }

  /// Sends [record]'s blob to [server], aborted once it makes no progress for
  /// `stallTimeout`: at `PUT /<sha256>` when the server takes it, at
  /// `PUT /upload` otherwise, or when the path upload finds it lacking.
  /// Resolves to null when [stops] cancels it. Throws a [MissingBlob] when the
  /// cache fails to read the blob, or gives it with another size than its
  /// descriptor says, which tells nothing of the server.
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
      final body = await _read(record.sha256);
      MissingBlob? unreadable;
      final answer = await blossom.upload(
        _client,
        server,
        body: _whole(
          body,
          authorized.size,
        ).handleError((Object error) => throw unreadable = MissingBlob(error)),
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
      // Whatever the answer, the server did not get the whole blob.
      if (unreadable case final failure?) throw failure;
      return answer;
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

  Future<Stream<List<int>>> _read(String sha256) async {
    final Stream<List<int>>? body;
    try {
      body = await _cache.getStream(sha256);
    } catch (e) {
      throw MissingBlob(e);
    }
    return body ?? (throw const MissingBlob());
  }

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

  /// The header of the kind 24242 event the requests of this attempt carry,
  /// whether it covers other blobs, and when it was signed. A record queued under an
  /// account shares one with the other records of the account that have the
  /// same servers, see [Authorizations]. One queued under none is signed by a
  /// new throwaway key. Returns null when [cancellation] completes before the
  /// signer answers.
  Future<({String header, bool shared, int signedAt})?> _header(
    QueuedUpload record,
    List<BlossomServerUrl> targets,
    Completer<void> cancellation,
  ) async {
    final account = record.account;
    if (account == null) {
      final signer = _signerFactory!.createWithNewKeyPair();
      final signedAt = _now();
      final header = await _orCancelled(
        _sign(signer, signer.publicKey, [record.sha256], targets, signedAt),
        cancellation,
      );
      return header == null
          ? null
          : (header: header, shared: false, signedAt: signedAt);
    }
    final authorization = await _authorizations.cover(
      account,
      (
        sha256: record.sha256,
        servers: record.servers.toSet(),
        targets: targets.toSet(),
      ),
      now: _now,
      others: () => _coverable(account),
      owes: (sha256, server) => switch (_toSend(
        QueuedUpload.keyFor(sha256: sha256, account: account),
      )) {
        null => false,
        final record => _targetsOf(record).contains(server),
      },
      sign: (sha256s, targets, signedAt) async => _sign(
        _accounts?.getAccount(account) ??
            (throw StateError('no account $account to sign with')),
        account,
        sha256s,
        targets,
        signedAt,
      ),
      cancellation: cancellation,
    );
    if (authorization == null) return null;
    final header = await _orCancelled(authorization.header, cancellation);
    return header == null
        ? null
        : (
            header: header,
            shared: authorization.shared,
            signedAt: authorization.signedAt,
          );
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
              sha256: record.sha256,
              servers: record.servers.toSet(),
              targets: _targetsOf(record),
            ),
    ];
  }

  static Set<BlossomServerUrl> _targetsOf(QueuedUpload record) => {
    ...record.remainingServers,
    ...?record.forcedServers,
  };

  /// The header of the authorization of [sha256s] on [servers] that [signer]
  /// signs as [pubkey] at [signedAt].
  Future<String> _sign(
    NostrSigner signer,
    String pubkey,
    List<String> sha256s,
    Iterable<BlossomServerUrl> servers,
    int signedAt,
  ) async {
    final event = blossom.uploadAuthorization(
      pubkey: pubkey,
      sha256s: sha256s,
      domains: blossom.serverDomains(servers),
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

  /// Asks [server], unless it told already, which endpoints it takes at
  /// `/<sha256>` (BUD-01). A server that gives no answer, or is busy or
  /// broken, is asked again at the next attempt, and one without a usable
  /// answer keeps the endpoints of BUD-02 and the mirror requests that find
  /// out. Returns early once [stops] cancels the attempt.
  Future<void> _discover(
    QueuedUpload record,
    BlossomServerUrl server,
    Stops stops,
  ) {
    final discovery = _discoveries[server] ??=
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
          if (answer == null || answer.isPassing) {
            _discoveries.remove(server);
          } else if (answer.methods case final methods?) {
            _pathUpload[server] = methods.contains('PUT');
            _pathMirror[server] = methods.contains('POST');
          }
        });
    return Future.any([discovery, stops.cancelled.future]);
  }

  /// Asks [server] about [record]'s blob before it is sent (BUD-06), and
  /// gives the answer that stops its upload: a refusal for good, or a denial
  /// the upload would get too. Any other answer, failure or timeout
  /// included, gives null and lets the upload go ahead.
  Future<blossom.BlossomAnswer?> _check(
    QueuedUpload record,
    BlossomServerUrl server,
    int size,
    String authorization,
    Stops stops,
  ) async {
    final answer = await _send(
      (abort, _) => blossom.checkUpload(
        _client,
        server,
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
    );
    return answer != null && (answer.isRefusal || answer.isDenial)
        ? answer
        : null;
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

/// [body], failing when it gives fewer or more bytes than [size].
Stream<List<int>> _whole(Stream<List<int>> body, int size) {
  var read = 0;
  return StreamTransformer<List<int>, List<int>>.fromHandlers(
    handleData: (chunk, sink) {
      read += chunk.length;
      if (read > size) {
        sink.addError('more than the $size bytes expected');
      } else {
        sink.add(chunk);
      }
    },
    handleDone: (sink) {
      if (read < size) sink.addError('$read bytes instead of $size');
      sink.close();
    },
    // Not `body.transform`, which throws on a `Stream<Uint8List>`.
  ).bind(body);
}

/// The blob of a record is no longer in the cache, or cannot be read from it
/// whole.
class MissingBlob implements Exception {
  const MissingBlob([this.cause]);

  /// What reading the blob failed with, or null when the cache lacks it.
  final Object? cause;

  @override
  String toString() => cause == null
      ? 'blob bytes missing from cache'
      : 'blob bytes unreadable in cache: $cause';
}
