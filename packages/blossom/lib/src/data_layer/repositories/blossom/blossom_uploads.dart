import 'dart:async';
import 'dart:convert';

import 'package:async/async.dart' show StreamGroup;
import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:http/http.dart' as http;

import '../../../domain_layer/entities/blob_upload_progress.dart';
import '../../../domain_layer/entities/blossom_authorization.dart';
import '../../../domain_layer/entities/blossom_blobs.dart';
import '../../../domain_layer/entities/blossom_strategies.dart';
import '../../../domain_layer/entities/operation_abort.dart';
import '../../../domain_layer/repositories/blossom_repository.dart';
import '../../http/blossom_http.dart';
import 'blossom_requests.dart';

/// From this size on, sending the blob twice costs more than asking first
/// whether the server would take it.
const _checkFirstThreshold = 1024 * 1024;

BlobUploadResult _uploadFailure(BlossomServerUrl serverUrl, Object error) =>
    BlobUploadResult(
      serverUrl: serverUrl,
      success: false,
      error: error.toString(),
      statusCode: statusCodeOf(error),
      reason: reasonOf(error),
    );

/// The blob [response] describes, null when it names none: a body that is
/// not a descriptor, or one without a url or a sha256.
BlobDescriptor? _descriptorOf(http.Response response) {
  final Object? json;
  try {
    json = jsonDecode(response.body);
  } on FormatException {
    return null;
  }
  if (json is! Map<String, dynamic>) return null;
  final descriptor = BlobDescriptor.fromJson(json);
  return descriptor.url.isEmpty || descriptor.sha256.isEmpty
      ? null
      : descriptor;
}

/// What the 2xx [response] of [serverUrl] to an upload or a mirror says. The
/// status alone does not make a success: the server must describe the blob
/// it holds, and that blob must be [sha256] when the hash is known, which it
/// is not after a media upload.
BlobUploadResult _uploadResult(
  BlossomServerUrl serverUrl,
  http.Response response, {
  required String? sha256,
}) {
  final descriptor = _descriptorOf(response);
  final String? error;
  if (descriptor == null) {
    error =
        '$serverUrl answered ${response.statusCode} without describing '
        'the blob';
  } else if (sha256 != null &&
      descriptor.sha256.toLowerCase() != sha256.toLowerCase()) {
    error =
        '$serverUrl answered with the blob ${descriptor.sha256} for '
        '$sha256';
  } else {
    error = null;
  }
  return BlobUploadResult(
    serverUrl: serverUrl,
    success: error == null,
    descriptor: error == null ? descriptor : null,
    error: error,
    statusCode: response.statusCode,
  );
}

/// Whether a server whose mirror failed may still take the blob itself. Not
/// when it gave no answer, nor when an upload would get the same one: it
/// refuses who asks (401, 403), wants paying (402), refuses the blob (413,
/// 415) or the pace (429).
bool _mayTakeUpload(BlobUploadResult mirror) => switch (mirror.statusCode) {
  null || 401 || 402 || 403 || 413 || 415 || 429 => false,
  _ => true,
};

/// The first error of a stream delegated with `yield*`. Unlike `await for`,
/// which only notices a cancelled listener at the next event, `yield*` cancels
/// the stream at once, even while it waits on a server. But it forwards errors
/// instead of raising them in the generator, so they are kept here.
class _Caught {
  Object? error;
  StackTrace? _stackTrace;

  Stream<T> from<T>(Stream<T> stream) =>
      stream.handleError((Object error, StackTrace stackTrace) {
        this.error ??= error;
        _stackTrace ??= stackTrace;
      });

  Never raise() => Error.throwWithStackTrace(error!, _stackTrace!);

  void raiseIfAny() {
    if (error != null) raise();
  }
}

/// One blob going out to several servers: what is sent, and how each server
/// answered so far.
class _Upload {
  final String sha256;
  final Stream<List<int>> Function() dataStreamFactory;
  final int contentLength;
  final String? contentType;
  final BlossomAuthorization authorization;
  final bool serverMediaOptimisation;
  final OperationAbort abort;

  /// the phases its strategy goes through, see [BlobUploadProgress.phases]
  final List<UploadPhase> phases;

  final results = <BlobUploadResult>[];

  _Upload({
    required this.sha256,
    required this.dataStreamFactory,
    required this.contentLength,
    required this.contentType,
    required this.authorization,
    required this.serverMediaOptimisation,
    required this.abort,
    required this.phases,
  });

  /// the server that took the blob, null while none did
  BlobUploadResult? get taken =>
      results.where((result) => result.success).firstOrNull;

  BlobUploadProgress progress({
    BlossomServerUrl? server,
    required int sentBytes,
    required double progressPhase,
    UploadPhase phase = UploadPhase.uploading,
    int? mirrorsTotal,
    int? mirrorsCompleted,
  }) => BlobUploadProgress(
    currentServer: server,
    sentBytes: sentBytes,
    totalBytes: contentLength,
    completedUploads: List.of(results),
    phase: phase,
    phases: phases,
    progressPhase: progressPhase,
    mirrorsTotal: mirrorsTotal,
    mirrorsCompleted: mirrorsCompleted,
  );

  /// the last progress of the upload, about no server
  BlobUploadProgress get done => BlobUploadProgress(
    sentBytes: taken == null ? 0 : contentLength,
    totalBytes: contentLength,
    completedUploads: List.of(results),
    phase: phases.last,
    phases: phases,
    progressPhase: 1,
    isComplete: true,
  );
}

/// Sends a blob to several servers with an [UploadStrategy], and has a server
/// mirror one.
class BlossomUploads {
  final BlossomHttp _http;
  final BlossomRequests _requests;

  BlossomUploads(this._http, this._requests);

  /// See [BlossomRepository.uploadBlob].
  Stream<BlobUploadProgress> upload({
    required String sha256,
    required Stream<List<int>> Function() dataStreamFactory,
    required int contentLength,
    required BlossomAuthorization authorization,
    required List<BlossomServerUrl> serverUrls,
    required UploadStrategy strategy,
    required bool serverMediaOptimisation,
    required OperationAbort abort,
    String? contentType,
    BlossomMirrorAuthorization? mirrorAuthorization,
  }) {
    final mirrors = strategy == UploadStrategy.mirrorAfterSuccess;
    final upload = _Upload(
      sha256: sha256,
      dataStreamFactory: dataStreamFactory,
      contentLength: contentLength,
      contentType: contentType,
      authorization: authorization,
      serverMediaOptimisation: serverMediaOptimisation,
      abort: abort,
      phases: [
        UploadPhase.uploading,
        if (mirrors && serverUrls.length > 1) UploadPhase.mirroring,
      ],
    );
    return switch (strategy) {
      UploadStrategy.allSimultaneous => _uploadToAll(upload, serverUrls),
      UploadStrategy.mirrorAfterSuccess ||
      UploadStrategy.firstSuccess => _uploadInTurn(
        upload,
        serverUrls,
        mirrors: mirrors,
        mirrorAuthorization: mirrorAuthorization,
      ),
    };
  }

  /// Tries the servers in turn until one takes the blob. With [mirrors], the
  /// servers after it then mirror it.
  Stream<BlobUploadProgress> _uploadInTurn(
    _Upload upload,
    List<BlossomServerUrl> serverUrls, {
    required bool mirrors,
    BlossomMirrorAuthorization? mirrorAuthorization,
  }) async* {
    for (final serverUrl in serverUrls) {
      final caught = _Caught();
      yield* caught.from(_uploadAttempt(upload, serverUrl));
      caught.raiseIfAny();
      if (upload.taken != null) break;
    }

    final taken = upload.taken;
    if (mirrors && taken != null) {
      final remaining = serverUrls.sublist(
        serverUrls.indexOf(taken.serverUrl) + 1,
      );
      if (remaining.isNotEmpty) {
        final caught = _Caught();
        yield* caught.from(
          _mirrorFrom(upload, taken, remaining, mirrorAuthorization),
        );
        caught.raiseIfAny();
      }
    }

    yield upload.done;
  }

  /// Sends the blob to every server at once. Each progress is about one
  /// server, and says how far they all went together: the mean of how far
  /// each one went, a server that answered being done.
  Stream<BlobUploadProgress> _uploadToAll(
    _Upload upload,
    List<BlossomServerUrl> serverUrls,
  ) async* {
    yield upload.progress(sentBytes: 0, progressPhase: 0);

    final shares = <BlossomServerUrl, double>{};
    BlobUploadProgress together(
      BlossomServerUrl serverUrl,
      BlobUploadProgress progress,
    ) {
      final answered = upload.results.any(
        (result) => result.serverUrl == serverUrl,
      );
      shares[serverUrl] = answered ? 1 : progress.progressPhase;
      return upload.progress(
        server: serverUrl,
        sentBytes: progress.sentBytes,
        progressPhase:
            shares.values.fold(0.0, (sum, share) => sum + share) /
            serverUrls.length,
      );
    }

    final caught = _Caught();
    yield* caught.from(
      StreamGroup.merge(
        serverUrls.map(
          (serverUrl) => _uploadAttempt(
            upload,
            serverUrl,
          ).map((progress) => together(serverUrl, progress)),
        ),
      ),
    );
    caught.raiseIfAny();

    yield upload.done;
  }

  /// One server's turn: its progress, then its result among those of
  /// [upload], a failure included, so only an abort errors here.
  Stream<BlobUploadProgress> _uploadAttempt(
    _Upload upload,
    BlossomServerUrl serverUrl,
  ) async* {
    final caught = _Caught();
    yield* caught.from(
      _uploadToServer(
        serverUrl: serverUrl,
        sha256: upload.sha256,
        dataStreamFactory: upload.dataStreamFactory,
        contentLength: upload.contentLength,
        contentType: upload.contentType,
        authorization: upload.authorization,
        serverMediaOptimisation: upload.serverMediaOptimisation,
        abort: upload.abort,
      ).map((progress) {
        final response = progress.response;
        if (progress.isComplete && response != null) {
          upload.results.add(
            _uploadResult(
              serverUrl,
              response,
              sha256: upload.serverMediaOptimisation ? null : upload.sha256,
            ),
          );
        }
        return upload.progress(
          server: serverUrl,
          sentBytes: progress.sentBytes,
          progressPhase: progress.progress,
        );
      }),
    );

    final error = caught.error;
    if (error == null) return;
    if (error is http.RequestAbortedException) caught.raise();
    // e.g. a host lookup failure
    upload.results.add(_uploadFailure(serverUrl, error));
    yield upload.progress(server: serverUrl, sentBytes: 0, progressPhase: 0);
  }

  /// Has [servers] mirror the blob [taken] describes, all at once. Each
  /// server turns its failures into results, so only an abort errors here.
  Stream<BlobUploadProgress> _mirrorFrom(
    _Upload upload,
    BlobUploadResult taken,
    List<BlossomServerUrl> servers,
    BlossomMirrorAuthorization? mirrorAuthorization,
  ) async* {
    final descriptor = taken.descriptor!;
    var mirrorsCompleted = 0;

    BlobUploadProgress mirrored(BlossomServerUrl server) => upload.progress(
      server: server,
      sentBytes: upload.contentLength,
      phase: UploadPhase.mirroring,
      progressPhase: mirrorsCompleted / servers.length,
      mirrorsTotal: servers.length,
      mirrorsCompleted: mirrorsCompleted,
    );

    yield mirrored(taken.serverUrl);

    // the blob is already up, so a mirror that cannot be authorised is a
    // failed mirror rather than a failed upload
    BlossomAuthorization? authorization;
    Object? authorizationError;
    try {
      authorization = mirrorAuthorization == null
          ? upload.authorization
          : await mirrorAuthorization(descriptor.sha256);
    } on http.RequestAbortedException {
      rethrow;
    } catch (error) {
      authorizationError = error;
    }
    upload.abort.throwIfAborted();

    yield* StreamGroup.merge([
      for (final serverUrl in servers)
        if (authorization == null)
          Stream.value(_uploadFailure(serverUrl, authorizationError!))
        else
          _mirrorOrUpload(
            fileUrl: descriptor.url,
            serverUrl: serverUrl,
            sha256: descriptor.sha256,
            authorization: authorization,
            // an optimised blob is the server's: there is nothing to send
            // in its place
            dataStreamFactory: upload.serverMediaOptimisation
                ? null
                : upload.dataStreamFactory,
            contentLength: upload.contentLength,
            contentType: upload.contentType,
            abort: upload.abort,
          ),
    ]).map((result) {
      upload.results.add(result);
      mirrorsCompleted++;
      return mirrored(result.serverUrl);
    });
  }

  /// Sends the blob [sha256] to [serverUrl]: to `/media` with
  /// [serverMediaOptimisation] [BUD-05], else to `/<sha256>` when the server
  /// takes it there [BUD-13], else to `/upload` [BUD-02].
  Stream<UploadProgress> _uploadToServer({
    required BlossomServerUrl serverUrl,
    required String sha256,
    required Stream<List<int>> Function() dataStreamFactory,
    required int contentLength,
    required BlossomAuthorization authorization,
    required OperationAbort abort,
    String? contentType,
    bool serverMediaOptimisation = false,
  }) async* {
    final byPath =
        !serverMediaOptimisation &&
        (await _requests.blobMethodsOf(
          serverUrl,
          sha256,
          abort,
        )).contains('PUT');
    final checked = serverMediaOptimisation ? 'media' : 'upload';
    final endpoint = byPath
        ? blobEndpoint(serverUrl, sha256)
        : serverEndpoint(serverUrl, checked);

    Stream<UploadProgress> send(Map<String, String> credentials) =>
        _http.putStream(
          url: endpoint,
          body: dataStreamFactory(),
          headers: {
            'Content-Type': ?contentType,
            ...credentials,
            'Content-Length': '$contentLength',
            // where the path does not name the blob, this header does
            if (!byPath) 'X-SHA-256': sha256.toLowerCase(),
          },
          contentLength: contentLength,
          abortTrigger: abort.trigger,
        );

    abort.throwIfAborted();
    final credentials = _requests.credentials(authorization, serverUrl);
    if (contentLength >= _checkFirstThreshold) {
      await _checkBeforeSending(
        serverUrl: serverUrl,
        checked: checked,
        upload: endpoint,
        credentials: credentials,
        sha256: sha256,
        contentLength: contentLength,
        contentType: contentType,
        abort: abort,
      );
    }
    while (true) {
      final caught = _Caught();
      // the body is read from scratch each time, so progress starts over
      yield* caught.from(send(credentials.headers));
      final error = caught.error;
      if (error == null) return;
      if (!await credentials.renewAfter(error)) caught.raise();
      abort.throwIfAborted();
    }
  }

  /// Asks [serverUrl] whether it would take the upload before the body goes
  /// out, when it says it answers `HEAD /[checked]` [BUD-06]. A refusal
  /// [credentials] can answer, with an authorization or a payment, is
  /// answered here, so the body is sent once. Any other one throws: the
  /// upload would be refused the same.
  Future<void> _checkBeforeSending({
    required BlossomServerUrl serverUrl,
    required String checked,
    required Uri upload,
    required BlossomCredentials credentials,
    required String sha256,
    required int contentLength,
    required String? contentType,
    required OperationAbort abort,
  }) async {
    final methods = await _requests.endpointMethodsOf(
      serverUrl,
      checked,
      abort,
    );
    if (!methods.contains('HEAD')) return;

    while (true) {
      abort.throwIfAborted();
      try {
        await _http.head(
          url: serverEndpoint(serverUrl, checked),
          headers: {
            ...uploadCheckHeaders(
              sha256: sha256,
              contentLength: contentLength,
              contentType: contentType,
            ),
            ...credentials.headers,
          },
          abortTrigger: abort.trigger,
        );
        return;
      } catch (error) {
        final status = statusCodeOf(error);
        // it said it answers and does not, so the upload itself will tell
        if (status == 404 || status == 405) return;
        final renewed = await credentials.renewAfter(
          error,
          paying: (method: 'PUT', url: upload),
        );
        if (!renewed) rethrow;
        // a HEAD is not asked again with the proof of a payment [BUD-07]
        if (status == 402) return;
      }
    }
  }

  /// See [BlossomRepository.mirrorToServer].
  Future<BlobUploadResult> mirror({
    required String fileUrl,
    required BlossomServerUrl serverUrl,
    required String sha256,
    required BlossomAuthorization authorization,
    required OperationAbort abort,
  }) async {
    try {
      final byPath = (await _requests.blobMethodsOf(
        serverUrl,
        sha256,
        abort,
      )).contains('POST');
      final response = await _requests.withRetries(
        authorization,
        serverUrl,
        abort,
        (credentials) => byPath
            ? _http.post(
                url: blobEndpoint(serverUrl, sha256),
                body: fileUrl,
                headers: {
                  ...credentials,
                  'Content-Type': 'text/plain; charset=utf-8',
                },
                timed: false,
                abortTrigger: abort.trigger,
              )
            : _http.put(
                url: serverEndpoint(serverUrl, 'mirror'),
                body: jsonEncode({'url': fileUrl}),
                headers: {...credentials, 'Content-Type': 'application/json'},
                timed: false,
                abortTrigger: abort.trigger,
              ),
      );
      return _uploadResult(serverUrl, response, sha256: sha256);
    } on http.RequestAbortedException {
      rethrow;
    } catch (e) {
      return _uploadFailure(serverUrl, e);
    }
  }

  /// Has [serverUrl] mirror the blob, then sends it the blob itself when the
  /// mirror failed on a server that [_mayTakeUpload], such as one without
  /// BUD-04 or one that could not reach [fileUrl]. Without
  /// [dataStreamFactory] there is no blob to send, and a failed mirror stays
  /// one.
  Stream<BlobUploadResult> _mirrorOrUpload({
    required String fileUrl,
    required BlossomServerUrl serverUrl,
    required String sha256,
    required BlossomAuthorization authorization,
    required Stream<List<int>> Function()? dataStreamFactory,
    required int contentLength,
    required OperationAbort abort,
    String? contentType,
  }) async* {
    final mirrored = await mirror(
      fileUrl: fileUrl,
      serverUrl: serverUrl,
      sha256: sha256,
      authorization: authorization,
      abort: abort,
    );
    if (mirrored.success ||
        dataStreamFactory == null ||
        !_mayTakeUpload(mirrored)) {
      yield mirrored;
      return;
    }

    final caught = _Caught();
    yield* caught.from(
      _uploadToServer(
            serverUrl: serverUrl,
            sha256: sha256,
            dataStreamFactory: dataStreamFactory,
            contentLength: contentLength,
            contentType: contentType,
            authorization: authorization,
            abort: abort,
          )
          .where((progress) => progress.isComplete && progress.response != null)
          .map(
            (progress) =>
                _uploadResult(serverUrl, progress.response!, sha256: sha256),
          ),
    );
    final error = caught.error;
    if (error is http.RequestAbortedException) caught.raise();
    if (error != null) yield _uploadFailure(serverUrl, error);
  }
}
