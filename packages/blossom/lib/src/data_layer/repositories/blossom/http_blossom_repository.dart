import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:async/async.dart' show StreamGroup;
import 'package:crypto/crypto.dart' as crypto;
import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:http/http.dart' as http;

import '../../../domain_layer/entities/blob_upload_progress.dart';
import '../../../domain_layer/entities/blossom_authorization.dart';
import '../../../domain_layer/entities/blossom_blobs.dart';
import '../../../domain_layer/entities/blossom_hash_mismatch_exception.dart';
import '../../../domain_layer/entities/blossom_payment.dart';
import '../../../domain_layer/entities/blossom_request_exception.dart';
import '../../../domain_layer/entities/blossom_strategies.dart';
import '../../../domain_layer/entities/file_hash_progress.dart';
import '../../../domain_layer/entities/http_request_exception.dart';
import '../../../domain_layer/entities/operation_abort.dart';
import '../../../domain_layer/repositories/blossom_repository.dart';
import '../../http/blossom_http.dart';
import '../../io/file_io.dart';

Uint8List _bytes(List<int> chunk) =>
    chunk is Uint8List ? chunk : Uint8List.fromList(chunk);

/// base64url without padding [BUD-11]
String _authHeader(Nip01Event event) =>
    'Nostr ${base64Url.encode(utf8.encode(event.toJsonString())).replaceAll('=', '')}';

Uri _endpoint(BlossomServerUrl serverUrl, String path) =>
    Uri.parse('$serverUrl/$path');

/// `/<sha256>` on [serverUrl], the hash in lowercase as the paths want it
Uri _blobEndpoint(BlossomServerUrl serverUrl, String sha256) =>
    _endpoint(serverUrl, sha256.toLowerCase());

const _isWeb = bool.fromEnvironment('dart.library.js_interop');

/// how long what a server said it supports is believed
const _featuresLifetime = Duration(hours: 1);

/// the HTTP methods a comma separated [header] lists, in uppercase
Set<String> _methods(String? header) => {
  for (final method in (header ?? '').split(','))
    if (method.trim().isNotEmpty) method.trim().toUpperCase(),
};

/// the error for [serverUrl] serving bytes that hash to [actual] when asked for
/// the blob [sha256], null when they are that blob
BlossomHashMismatchException? _mismatch(
  BlossomServerUrl serverUrl,
  String sha256,
  String actual,
) => actual == sha256.toLowerCase()
    ? null
    : BlossomHashMismatchException(
        serverUrl: serverUrl,
        expected: sha256,
        actual: actual,
      );

/// [chunks] of the blob [sha256] from [serverUrl], ending with a
/// [BlossomHashMismatchException] when they hash to anything else
Stream<BlobResponse> _verified(
  Stream<BlobResponse> chunks,
  String sha256,
  BlossomServerUrl serverUrl,
) {
  late crypto.Digest digest;
  final hashing = crypto.sha256.startChunkedConversion(
    ChunkedConversionSink<crypto.Digest>.withCallback(
      (digests) => digest = digests.single,
    ),
  );
  var failed = false;

  return chunks.transform(
    StreamTransformer.fromHandlers(
      handleData: (chunk, sink) {
        hashing.add(chunk.data);
        sink.add(chunk);
      },
      handleError: (error, stackTrace, sink) {
        failed = true;
        sink.addError(error, stackTrace);
      },
      handleDone: (sink) {
        if (!failed) {
          hashing.close();
          final mismatch = _mismatch(serverUrl, sha256, digest.toString());
          if (mismatch != null) sink.addError(mismatch);
        }
        sink.close();
      },
    ),
  );
}

int? _statusCode(Object error) =>
    error is HttpRequestException ? error.statusCode : null;

/// the human readable explanation a server may give with an error [BUD-01]
String? _reason(Object error) =>
    error is HttpRequestException ? error.headers['x-reason'] : null;

BlobUploadResult _uploadFailure(BlossomServerUrl serverUrl, Object error) =>
    BlobUploadResult(
      serverUrl: serverUrl,
      success: false,
      error: error.toString(),
      statusCode: _statusCode(error),
      reason: _reason(error),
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

  /// Adds the failed upload to [results], unless it was aborted, which ends
  /// the whole operation instead.
  void recordUploadFailure(
    BlossomServerUrl serverUrl,
    List<BlobUploadResult> results,
  ) {
    final error = this.error;
    if (error == null) return;
    if (error is http.RequestAbortedException) raise();
    results.add(_uploadFailure(serverUrl, error));
  }
}

/// Whether a server refused the request's authorization, or the lack of one.
/// BUD-11 says 401 and some servers say 403. Whether a replay could change
/// anything is for [BlossomAuthorization.onRefusal] to say.
bool _isAuthRefusal(Object error) =>
    error is HttpRequestException &&
    (error.statusCode == 401 || error.statusCode == 403);

/// What to send [serverUrl] before it refuses: the upfront event, or the one
/// an earlier refusal from that same server already signed.
Nip01Event? _initial(BlossomAuthorization authorization, String serverUrl) =>
    authorization.upfront ?? authorization.resolvedFor(serverUrl);

/// What one request to one server proves itself with: its authorization, and
/// the proof of a payment once the server asked for one.
class _Credentials {
  final BlossomAuthorization _authorization;
  final BlossomServerUrl _serverUrl;

  /// null when a refusal for want of payment is final
  final BlossomPaymentHandler? _paymentHandler;

  Nip01Event? _authEvent;
  BlossomPayment? _payment;
  bool _authorizedAgain = false;

  _Credentials(this._authorization, this._serverUrl, this._paymentHandler)
    : _authEvent = _initial(_authorization, _serverUrl);

  Map<String, String> get headers => {
    if (_authEvent case final event?) 'Authorization': _authHeader(event),
    if (_payment case final payment?) payment.header: payment.proof,
  };

  /// Whether the request [error] refused may be sent again, with another
  /// authorization or with a payment. Each is tried once.
  Future<bool> renewAfter(Object error) async {
    if (error is! HttpRequestException) return false;

    if (_isAuthRefusal(error)) {
      if (_authorizedAgain) return false;
      final signed = await _authorization.onRefusal(
        _serverUrl,
        refused: _authEvent,
      );
      if (signed == null) return false;
      _authorizedAgain = true;
      _authEvent = signed;
      return true;
    }

    final handler = _paymentHandler;
    if (error.statusCode != 402 || handler == null || _payment != null) {
      return false;
    }
    final cashu = error.headers['x-cashu'];
    final lightning = error.headers['x-lightning'];
    if (cashu == null && lightning == null) return false;
    _payment = await handler(
      BlossomPaymentRequest(
        serverUrl: _serverUrl,
        method: error.method,
        url: error.uri,
        cashu: cashu,
        lightning: lightning,
        reason: error.headers['x-reason'],
      ),
    );
    return _payment != null;
  }
}

class HttpBlossomRepository implements BlossomRepository {
  final BlossomHttp _http;
  final FileIO fileIO;
  final BlossomPaymentHandler? _paymentHandler;

  /// how many times [abortPending] ran
  int _aborts = 0;

  /// the methods each server said it supports on `/<sha256>`, and when
  final Map<BlossomServerUrl, ({DateTime asked, Set<String> methods})>
  _blobMethods = {};

  /// [paymentHandler] pays a server that answers 402 [BUD-07]. Without one,
  /// such a server refused the request.
  HttpBlossomRepository({
    required http.Client client,
    required this.fileIO,
    BlossomPaymentHandler? paymentHandler,
  }) : _http = BlossomHttp(client),
       _paymentHandler = paymentHandler;

  @override
  void abortPending() {
    _aborts++;
    _http.abortPending();
  }

  /// An operation makes its abort when it starts, and checks it after it
  /// waited on something other than a request, such as a signer.
  OperationAbort _abortFor(Future<void>? trigger) =>
      OperationAbort(() => _aborts, trigger);

  /// Sends, and sends again when the server refused the request and the
  /// authorization has another event to offer, or the payment handler paid.
  ///
  /// [pays] is false for a request that only asks, such as a HEAD: a 402
  /// there says the request that follows wants paying [BUD-07].
  Future<T> _withRetries<T>(
    BlossomAuthorization authorization,
    BlossomServerUrl serverUrl,
    OperationAbort abort,
    Future<T> Function(Map<String, String> credentials) send, {
    bool pays = true,
  }) async {
    abort.throwIfAborted();
    final credentials = _Credentials(
      authorization,
      serverUrl,
      pays ? _paymentHandler : null,
    );
    while (true) {
      try {
        return await send(credentials.headers);
      } catch (e) {
        if (!await credentials.renewAfter(e)) rethrow;
        abort.throwIfAborted();
      }
    }
  }

  /// The HTTP methods [serverUrl] says it supports on `/<sha256>` [BUD-01],
  /// none when it does not answer the question, as a server older than
  /// BUD-13 does not.
  Future<Set<String>> _blobMethodsOf(
    BlossomServerUrl serverUrl,
    String sha256,
    OperationAbort abort,
  ) async {
    final known = _blobMethods[serverUrl];
    if (known != null &&
        DateTime.now().difference(known.asked) < _featuresLifetime) {
      return known.methods;
    }

    abort.throwIfAborted();
    Set<String> methods;
    try {
      final response = await _http.options(
        url: _blobEndpoint(serverUrl, sha256),
        abortTrigger: abort.trigger,
      );
      final allow = _methods(response.headers['allow']);
      final cors = response.headers['access-control-allow-methods'];
      // a browser shows a page the Allow header alone, and enforces the other
      // list itself
      methods = cors == null && _isWeb
          ? allow
          : allow.intersection(_methods(cors));
    } on http.RequestAbortedException {
      rethrow;
    } on HttpRequestException {
      methods = const {};
    } catch (_) {
      // no answer says nothing about the server, so it is asked again
      return const {};
    }
    _blobMethods[serverUrl] = (asked: DateTime.now(), methods: methods);
    return methods;
  }

  @override
  Stream<BlobUploadProgress> uploadBlob({
    required String sha256,
    required Stream<List<int>> Function() dataStreamFactory,
    required int contentLength,
    required BlossomAuthorization authorization,
    String? contentType,
    required List<BlossomServerUrl> serverUrls,
    UploadStrategy strategy = UploadStrategy.mirrorAfterSuccess,
    bool serverMediaOptimisation = false,
    BlossomMirrorAuthorization? mirrorAuthorization,
    Future<void>? abortTrigger,
  }) async* {
    final abort = _abortFor(abortTrigger);
    switch (strategy) {
      case UploadStrategy.mirrorAfterSuccess:
        yield* _uploadWithMirroring(
          sha256: sha256,
          dataStreamFactory: dataStreamFactory,
          contentLength: contentLength,
          serverUrls: serverUrls,
          contentType: contentType,
          authorization: authorization,
          serverMediaOptimisation: serverMediaOptimisation,
          mirrorAuthorization: mirrorAuthorization,
          abort: abort,
        );
      case UploadStrategy.allSimultaneous:
        yield* _uploadToAllServers(
          sha256: sha256,
          dataStreamFactory: dataStreamFactory,
          contentLength: contentLength,
          serverUrls: serverUrls,
          contentType: contentType,
          authorization: authorization,
          serverMediaOptimisation: serverMediaOptimisation,
          abort: abort,
        );
      case UploadStrategy.firstSuccess:
        yield* _uploadToFirstSuccess(
          sha256: sha256,
          dataStreamFactory: dataStreamFactory,
          contentLength: contentLength,
          serverUrls: serverUrls,
          contentType: contentType,
          authorization: authorization,
          serverMediaOptimisation: serverMediaOptimisation,
          abort: abort,
        );
    }
  }

  @override
  Stream<BlobUploadProgress> uploadBlobFromFile({
    required String sha256,
    required String filePath,
    required BlossomAuthorization authorization,
    String? contentType,
    required List<BlossomServerUrl> serverUrls,
    UploadStrategy strategy = UploadStrategy.mirrorAfterSuccess,
    bool serverMediaOptimisation = false,
    BlossomMirrorAuthorization? mirrorAuthorization,
    Future<void>? abortTrigger,
  }) async* {
    final totalSize = await fileIO.getFileSize(filePath);

    yield* uploadBlob(
      sha256: sha256,
      dataStreamFactory: () =>
          fileIO.readFileAsStream(filePath, chunkSize: 1024 * 1024),
      contentLength: totalSize,
      serverUrls: serverUrls,
      contentType: contentType,
      authorization: authorization,
      strategy: strategy,
      serverMediaOptimisation: serverMediaOptimisation,
      mirrorAuthorization: mirrorAuthorization,
      abortTrigger: abortTrigger,
    );
  }

  Stream<BlobUploadProgress> _uploadWithMirroring({
    required String sha256,
    required Stream<List<int>> Function() dataStreamFactory,
    required int contentLength,
    required BlossomAuthorization authorization,
    required List<BlossomServerUrl> serverUrls,
    required OperationAbort abort,
    String? contentType,
    bool serverMediaOptimisation = false,
    BlossomMirrorAuthorization? mirrorAuthorization,
  }) async* {
    final phases = [
      UploadPhase.uploading,
      if (serverUrls.length > 1) UploadPhase.mirroring,
    ];
    final results = <BlobUploadResult>[];
    BlobUploadResult? successfulUpload;

    // Try servers until we get a successful upload
    for (final serverUrl in serverUrls) {
      final caught = _Caught();
      yield* caught.from(
        _uploadAttempt(
          serverUrl: serverUrl,
          sha256: sha256,
          results: results,
          onSuccess: (result) => successfulUpload = result,
          dataStreamFactory: dataStreamFactory,
          contentLength: contentLength,
          contentType: contentType,
          authorization: authorization,
          serverMediaOptimisation: serverMediaOptimisation,
          phases: phases,
          abort: abort,
        ),
      );
      // e.g. a host lookup failure
      caught.recordUploadFailure(serverUrl, results);

      if (successfulUpload != null) break;
    }

    // If we found a working server, mirror to all other servers that haven't been tried yet
    final uploaded = successfulUpload;
    if (uploaded != null) {
      final successIndex = serverUrls.indexOf(uploaded.serverUrl);
      final remainingServers = serverUrls.sublist(successIndex + 1);

      if (remainingServers.isNotEmpty) {
        final descriptor = uploaded.descriptor!;
        var mirrorsCompleted = 0;
        final mirrorsTotal = remainingServers.length;

        yield BlobUploadProgress(
          currentServer: uploaded.serverUrl,
          sentBytes: contentLength,
          totalBytes: contentLength,
          completedUploads: List.from(results),
          phase: UploadPhase.mirroring,
          phases: phases,
          progressPhase: 0,
          mirrorsTotal: mirrorsTotal,
          mirrorsCompleted: mirrorsCompleted,
        );

        // the blob is already up, so a mirror that cannot be authorised is a
        // failed mirror rather than a failed upload
        BlossomAuthorization? mirrorAuth;
        Object? mirrorAuthError;
        try {
          mirrorAuth = mirrorAuthorization == null
              ? authorization
              : await mirrorAuthorization(descriptor.sha256);
        } on http.RequestAbortedException {
          rethrow;
        } catch (error) {
          mirrorAuthError = error;
        }
        abort.throwIfAborted();

        final mirrors = StreamGroup.merge([
          for (final url in remainingServers)
            if (mirrorAuth == null)
              Stream.value(_uploadFailure(url, mirrorAuthError!))
            else
              _mirrorOrUpload(
                fileUrl: descriptor.url,
                serverUrl: url,
                sha256: descriptor.sha256,
                authorization: mirrorAuth,
                // an optimised blob is the server's: there is nothing to
                // send in its place
                dataStreamFactory: serverMediaOptimisation
                    ? null
                    : dataStreamFactory,
                contentLength: contentLength,
                contentType: contentType,
                abort: abort,
              ),
        ]);
        // each server turns its failures into results, so only an abort
        // errors here
        final caught = _Caught();
        yield* caught.from(
          mirrors.map((mirrorResult) {
            results.add(mirrorResult);
            mirrorsCompleted++;

            return BlobUploadProgress(
              currentServer: mirrorResult.serverUrl,
              sentBytes: contentLength,
              totalBytes: contentLength,
              completedUploads: List.from(results),
              phase: UploadPhase.mirroring,
              phases: phases,
              progressPhase: mirrorsCompleted / mirrorsTotal,
              mirrorsTotal: mirrorsTotal,
              mirrorsCompleted: mirrorsCompleted,
            );
          }),
        );
        if (caught.error != null) caught.raise();
      }
    }

    // Emit final progress
    yield BlobUploadProgress(
      sentBytes: uploaded != null ? contentLength : 0,
      totalBytes: contentLength,
      completedUploads: results,
      phase: UploadPhase.mirroring,
      phases: phases,
      progressPhase: 1,
      isComplete: true,
    );
  }

  Stream<BlobUploadProgress> _uploadToAllServers({
    required String sha256,
    required Stream<List<int>> Function() dataStreamFactory,
    required int contentLength,
    required List<BlossomServerUrl> serverUrls,
    required BlossomAuthorization authorization,
    required OperationAbort abort,
    String? contentType,
    bool serverMediaOptimisation = false,
  }) async* {
    const phases = [UploadPhase.uploading];
    final results = <BlobUploadResult>[];

    Stream<BlobUploadProgress> uploadTo(BlossomServerUrl serverUrl) async* {
      final caught = _Caught();
      yield* caught.from(
        _uploadToServer(
          serverUrl: serverUrl,
          sha256: sha256,
          dataStreamFactory: dataStreamFactory,
          contentLength: contentLength,
          contentType: contentType,
          authorization: authorization,
          serverMediaOptimisation: serverMediaOptimisation,
          abort: abort,
        ).map((progress) {
          if (progress.isComplete && progress.response != null) {
            results.add(
              _uploadResult(
                serverUrl,
                progress.response!,
                sha256: serverMediaOptimisation ? null : sha256,
              ),
            );
          }
          return BlobUploadProgress(
            currentServer: serverUrl,
            sentBytes: progress.sentBytes,
            totalBytes: contentLength,
            completedUploads: List.from(results),
            phase: UploadPhase.uploading,
            phases: phases,
            progressPhase: progress.progress,
          );
        }),
      );
      if (caught.error == null) return;
      // e.g. a host lookup failure
      caught.recordUploadFailure(serverUrl, results);
      yield BlobUploadProgress(
        currentServer: serverUrl,
        sentBytes: 0,
        totalBytes: contentLength,
        completedUploads: List.from(results),
        phase: UploadPhase.uploading,
        phases: phases,
        progressPhase: 0,
      );
    }

    yield BlobUploadProgress(
      sentBytes: 0,
      totalBytes: contentLength,
      completedUploads: [],
      phase: UploadPhase.uploading,
      phases: phases,
      progressPhase: 0,
    );

    // each server turns its failures into results, so only an abort errors here
    final caught = _Caught();
    yield* caught.from(StreamGroup.merge(serverUrls.map(uploadTo)));
    if (caught.error != null) caught.raise();

    yield BlobUploadProgress(
      sentBytes: contentLength,
      totalBytes: contentLength,
      completedUploads: List.from(results),
      phase: UploadPhase.mirroring,
      phases: phases,
      progressPhase: 1,
      isComplete: true,
    );
  }

  Stream<BlobUploadProgress> _uploadToFirstSuccess({
    required String sha256,
    required Stream<List<int>> Function() dataStreamFactory,
    required int contentLength,
    required List<BlossomServerUrl> serverUrls,
    required BlossomAuthorization authorization,
    required OperationAbort abort,
    String? contentType,
    bool serverMediaOptimisation = false,
  }) async* {
    const phases = [UploadPhase.uploading];
    final results = <BlobUploadResult>[];

    for (final url in serverUrls) {
      BlobUploadResult? success;
      final caught = _Caught();
      yield* caught.from(
        _uploadAttempt(
          serverUrl: url,
          sha256: sha256,
          results: results,
          onSuccess: (result) => success = result,
          dataStreamFactory: dataStreamFactory,
          contentLength: contentLength,
          contentType: contentType,
          authorization: authorization,
          serverMediaOptimisation: serverMediaOptimisation,
          phases: phases,
          abort: abort,
        ),
      );
      // e.g. a host lookup failure
      caught.recordUploadFailure(url, results);

      if (success != null) {
        yield BlobUploadProgress(
          currentServer: url,
          sentBytes: contentLength,
          totalBytes: contentLength,
          completedUploads: results,
          phase: UploadPhase.mirroring,
          phases: phases,
          progressPhase: 1,
          isComplete: true,
        );
        return;
      }
    }

    // All servers failed
    yield BlobUploadProgress(
      sentBytes: 0,
      totalBytes: contentLength,
      completedUploads: results,
      phase: UploadPhase.mirroring,
      phases: phases,
      progressPhase: 1,
      isComplete: true,
    );
  }

  /// One server's turn in a sequential upload. Its result goes to [results],
  /// and to [onSuccess] when the server took the blob.
  Stream<BlobUploadProgress> _uploadAttempt({
    required BlossomServerUrl serverUrl,
    required String sha256,
    required List<BlobUploadResult> results,
    required void Function(BlobUploadResult result) onSuccess,
    required Stream<List<int>> Function() dataStreamFactory,
    required int contentLength,
    required BlossomAuthorization authorization,
    required List<UploadPhase> phases,
    required OperationAbort abort,
    String? contentType,
    bool serverMediaOptimisation = false,
  }) =>
      _uploadToServer(
        serverUrl: serverUrl,
        sha256: sha256,
        dataStreamFactory: dataStreamFactory,
        contentLength: contentLength,
        contentType: contentType,
        authorization: authorization,
        serverMediaOptimisation: serverMediaOptimisation,
        abort: abort,
      ).map((progress) {
        final update = BlobUploadProgress(
          currentServer: serverUrl,
          sentBytes: progress.sentBytes,
          totalBytes: contentLength,
          completedUploads: results,
          phase: UploadPhase.uploading,
          phases: phases,
          progressPhase: progress.progress,
        );
        if (progress.isComplete && progress.response != null) {
          final result = _uploadResult(
            serverUrl,
            progress.response!,
            sha256: serverMediaOptimisation ? null : sha256,
          );
          results.add(result);
          if (result.success) onSuccess(result);
        }
        return update;
      });

  /// Sends the blob [sha256] to [serverUrl]: to `/media` with
  /// [serverMediaOptimisation] [BUD-05], else to `/<sha256>` when the server
  /// takes it there [BUD-13], else to `/upload` [BUD-02].
  Stream<UploadProgress> _uploadToServer({
    required BlossomServerUrl serverUrl,
    required String sha256,
    required Stream<List<int>> Function() dataStreamFactory,
    required int contentLength,
    required OperationAbort abort,
    BlossomAuthorization authorization = const BlossomAuthorization.none(),
    String? contentType,
    bool serverMediaOptimisation = false,
  }) async* {
    final byPath =
        !serverMediaOptimisation &&
        (await _blobMethodsOf(serverUrl, sha256, abort)).contains('PUT');
    final endpoint = byPath
        ? _blobEndpoint(serverUrl, sha256)
        : _endpoint(serverUrl, serverMediaOptimisation ? 'media' : 'upload');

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
    final credentials = _Credentials(authorization, serverUrl, _paymentHandler);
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

  @override
  Future<List<BlobUploadCheck>> checkUpload({
    required String sha256,
    required int contentLength,
    required List<BlossomServerUrl> serverUrls,
    required BlossomAuthorization authorization,
    String? contentType,
    bool serverMediaOptimisation = false,
    Future<void>? abortTrigger,
  }) {
    final abort = _abortFor(abortTrigger);
    return Future.wait(
      serverUrls.map(
        (serverUrl) => _checkUploadOnServer(
          serverUrl: serverUrl,
          sha256: sha256,
          contentLength: contentLength,
          authorization: authorization,
          contentType: contentType,
          serverMediaOptimisation: serverMediaOptimisation,
          abort: abort,
        ),
      ),
    );
  }

  Future<BlobUploadCheck> _checkUploadOnServer({
    required BlossomServerUrl serverUrl,
    required String sha256,
    required int contentLength,
    required BlossomAuthorization authorization,
    required OperationAbort abort,
    String? contentType,
    bool serverMediaOptimisation = false,
  }) async {
    final endpoint = serverMediaOptimisation ? 'media' : 'upload';
    try {
      final response = await _withRetries(
        authorization,
        serverUrl,
        abort,
        pays: false,
        (credentials) => _http.head(
          url: _endpoint(serverUrl, endpoint),
          headers: {
            'X-SHA-256': sha256.toLowerCase(),
            'X-Content-Length': '$contentLength',
            'X-Content-Type': ?contentType,
            ...credentials,
          },
          abortTrigger: abort.trigger,
        ),
      );
      return BlobUploadCheck(
        serverUrl: serverUrl,
        statusCode: response.statusCode,
      );
    } on http.RequestAbortedException {
      rethrow;
    } catch (e) {
      return BlobUploadCheck(
        serverUrl: serverUrl,
        statusCode: _statusCode(e),
        reason: _reason(e),
        error: e.toString(),
      );
    }
  }

  @override
  Future<BlobUploadResult> mirrorToServer({
    required String fileUrl,
    required BlossomServerUrl serverUrl,
    required String sha256,
    required BlossomAuthorization authorization,
    Future<void>? abortTrigger,
  }) => _mirrorToServer(
    fileUrl: fileUrl,
    serverUrl: serverUrl,
    sha256: sha256,
    authorization: authorization,
    abort: _abortFor(abortTrigger),
  );

  Future<BlobUploadResult> _mirrorToServer({
    required String fileUrl,
    required BlossomServerUrl serverUrl,
    required String sha256,
    required BlossomAuthorization authorization,
    required OperationAbort abort,
  }) async {
    try {
      final byPath = (await _blobMethodsOf(
        serverUrl,
        sha256,
        abort,
      )).contains('POST');
      final response = await _withRetries(
        authorization,
        serverUrl,
        abort,
        (credentials) => byPath
            ? _http.post(
                url: _blobEndpoint(serverUrl, sha256),
                body: fileUrl,
                headers: {
                  ...credentials,
                  'Content-Type': 'text/plain; charset=utf-8',
                },
                abortTrigger: abort.trigger,
              )
            : _http.put(
                url: _endpoint(serverUrl, 'mirror'),
                body: jsonEncode({'url': fileUrl}),
                headers: {...credentials, 'Content-Type': 'application/json'},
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
    final mirrored = await _mirrorToServer(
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

  @override
  Future<BlobResponse> getBlob({
    required String sha256,
    required List<BlossomServerUrl> serverUrls,
    BlossomAuthorization authorization = const BlossomAuthorization.none(),
    int? start,
    int? end,
    Future<void>? abortTrigger,
  }) => _getBlob(
    sha256: sha256,
    serverUrls: serverUrls,
    authorization: authorization,
    start: start,
    end: end,
    abort: _abortFor(abortTrigger),
  );

  Future<BlobResponse> _getBlob({
    required String sha256,
    required List<BlossomServerUrl> serverUrls,
    required BlossomAuthorization authorization,
    required OperationAbort abort,
    int? start,
    int? end,
  }) async {
    final errors = <BlossomServerUrl, Object>{};

    for (final url in serverUrls) {
      try {
        final response = await _withRetries(
          authorization,
          url,
          abort,
          (credentials) => _http.get(
            url: _blobEndpoint(url, sha256),
            headers: {
              // without an end, the range runs to the end of the blob
              if (start != null) 'range': 'bytes=$start-${end ?? ''}',
              ...credentials,
            },
            abortTrigger: abort.trigger,
          ),
        );
        final data = response.bodyBytes;
        if (start == null) {
          final mismatch = _mismatch(
            url,
            sha256,
            await fileIO.computeHash(data),
          );
          if (mismatch != null) throw mismatch;
        }
        return BlobResponse(
          data: data,
          mimeType: response.headers['content-type'],
          contentLength: int.tryParse(response.headers['content-length'] ?? ''),
          contentRange: response.headers['content-range'] ?? '',
        );
      } on http.RequestAbortedException {
        rethrow;
      } catch (e) {
        errors[url] = e;
      }
    }

    throw BlossomRequestException('get', errors);
  }

  @override
  Future<String> checkBlob({
    required String sha256,
    required List<BlossomServerUrl> serverUrls,
    BlossomAuthorization authorization = const BlossomAuthorization.none(),
    Future<void>? abortTrigger,
  }) async {
    final abort = _abortFor(abortTrigger);
    final errors = <BlossomServerUrl, Object>{};

    for (final url in serverUrls) {
      final blobUrl = _blobEndpoint(url, sha256);
      try {
        await _withRetries(
          authorization,
          url,
          abort,
          pays: false,
          (credentials) => _http.head(
            url: blobUrl,
            headers: credentials,
            abortTrigger: abort.trigger,
          ),
        );
        return blobUrl.toString();
      } on http.RequestAbortedException {
        rethrow;
      } catch (e) {
        errors[url] = e;
      }
    }

    throw BlossomRequestException('check', errors);
  }

  @override
  Future<({bool supported, int? contentLength})> supportsRangeRequests({
    required String sha256,
    required BlossomServerUrl serverUrl,
    BlossomAuthorization authorization = const BlossomAuthorization.none(),
    Future<void>? abortTrigger,
  }) => _supportsRangeRequests(
    sha256: sha256,
    serverUrl: serverUrl,
    authorization: authorization,
    abort: _abortFor(abortTrigger),
  );

  Future<({bool supported, int? contentLength})> _supportsRangeRequests({
    required String sha256,
    required BlossomServerUrl serverUrl,
    required BlossomAuthorization authorization,
    required OperationAbort abort,
  }) async {
    try {
      final response = await _withRetries(
        authorization,
        serverUrl,
        abort,
        pays: false,
        (credentials) => _http.head(
          url: _blobEndpoint(serverUrl, sha256),
          headers: credentials,
          abortTrigger: abort.trigger,
        ),
      );

      final acceptRanges = response.headers['accept-ranges'];
      final contentLength = int.tryParse(
        response.headers['content-length'] ?? '',
      );
      return (
        supported: acceptRanges?.toLowerCase() == 'bytes',
        contentLength: contentLength,
      );
    } on http.RequestAbortedException {
      rethrow;
    } catch (e) {
      return (supported: false, contentLength: null);
    }
  }

  @override
  Future<Stream<BlobResponse>> getBlobStream({
    required String sha256,
    required List<BlossomServerUrl> serverUrls,
    BlossomAuthorization authorization = const BlossomAuthorization.none(),
    int chunkSize = 1024 * 1024, // 1MB chunks
    Future<void>? abortTrigger,
  }) => _getBlobStream(
    sha256: sha256,
    serverUrls: serverUrls,
    authorization: authorization,
    chunkSize: chunkSize,
    abort: _abortFor(abortTrigger),
  );

  Future<Stream<BlobResponse>> _getBlobStream({
    required String sha256,
    required List<BlossomServerUrl> serverUrls,
    required BlossomAuthorization authorization,
    required OperationAbort abort,
    int chunkSize = 1024 * 1024,
  }) async {
    // Find a server that supports range requests
    BlossomServerUrl? supportedServer;
    int? contentLength;

    for (final url in serverUrls) {
      try {
        final rangeResponse = await _supportsRangeRequests(
          sha256: sha256,
          serverUrl: url,
          authorization: authorization,
          abort: abort,
        );
        if (rangeResponse.supported) {
          supportedServer = url;
          contentLength = rangeResponse.contentLength;
          break;
        }
      } on http.RequestAbortedException {
        rethrow;
      } catch (_) {
        continue;
      }
    }

    if (supportedServer == null || contentLength == null) {
      return _wholeBlobStream(
        sha256: sha256,
        serverUrls: serverUrls,
        authorization: authorization,
        abort: abort,
      );
    }

    return _verified(
      _chunkedBlobStream(
        sha256: sha256,
        serverUrl: supportedServer,
        authorization: authorization,
        contentLength: contentLength,
        chunkSize: chunkSize,
        abort: abort,
      ),
      sha256,
      supportedServer,
    );
  }

  /// Fetches one range at a time, as the caller reads, so a large blob is
  /// never held whole in memory.
  Stream<BlobResponse> _chunkedBlobStream({
    required String sha256,
    required BlossomServerUrl serverUrl,
    required int contentLength,
    required int chunkSize,
    required BlossomAuthorization authorization,
    required OperationAbort abort,
  }) async* {
    int offset = 0;
    while (offset < contentLength) {
      final end = (offset + chunkSize - 1).clamp(0, contentLength - 1);
      final chunk = await _getBlob(
        sha256: sha256,
        serverUrls: [serverUrl],
        authorization: authorization,
        start: offset,
        end: end,
        abort: abort,
      );
      // stop rather than ask forever: the hash check fails the short blob
      if (chunk.data.isEmpty) return;
      yield chunk;
      // a server may send less than the range, or ignore it and send the whole
      // blob
      offset += chunk.data.length;
    }
  }

  /// Streams the whole blob from the first server that has it, as the caller
  /// reads, for servers without range requests.
  Future<Stream<BlobResponse>> _wholeBlobStream({
    required String sha256,
    required List<BlossomServerUrl> serverUrls,
    required BlossomAuthorization authorization,
    required OperationAbort abort,
  }) async {
    final errors = <BlossomServerUrl, Object>{};

    for (final url in serverUrls) {
      try {
        final response = await _withRetries(
          authorization,
          url,
          abort,
          (credentials) => _http.getStream(
            url: _blobEndpoint(url, sha256),
            headers: credentials,
            abortTrigger: abort.trigger,
          ),
        );
        return _verified(
          response.stream.map(
            (chunk) => BlobResponse(
              data: _bytes(chunk),
              mimeType: response.headers['content-type'],
              contentLength: response.contentLength,
              contentRange: response.headers['content-range'] ?? '',
            ),
          ),
          sha256,
          url,
        );
      } on http.RequestAbortedException {
        rethrow;
      } catch (e) {
        errors[url] = e;
      }
    }

    throw BlossomRequestException('get', errors);
  }

  @override
  Future<List<BlobDescriptor>> listBlobs({
    required String pubkey,
    required List<BlossomServerUrl> serverUrls,
    String? cursor,
    int? limit,
    DateTime? since,
    DateTime? until,
    BlossomAuthorization authorization = const BlossomAuthorization.none(),
    Future<void>? abortTrigger,
  }) async {
    final abort = _abortFor(abortTrigger);
    final errors = <BlossomServerUrl, Object>{};
    final queryParams = <String, String>{
      if (cursor != null) 'cursor': cursor.toLowerCase(),
      if (limit != null) 'limit': '$limit',
      if (since != null) 'since': '${since.millisecondsSinceEpoch ~/ 1000}',
      if (until != null) 'until': '${until.millisecondsSinceEpoch ~/ 1000}',
    };

    for (final url in serverUrls) {
      try {
        final response = await _withRetries(
          authorization,
          url,
          abort,
          (credentials) => _http.get(
            url: _endpoint(
              url,
              'list/$pubkey',
            ).replace(queryParameters: queryParams),
            headers: credentials,
            abortTrigger: abort.trigger,
          ),
        );

        final List<dynamic> json = jsonDecode(response.body);
        return json.map((j) => BlobDescriptor.fromJson(j)).toList();
      } on http.RequestAbortedException {
        rethrow;
      } catch (e) {
        errors[url] = e;
      }
    }

    throw BlossomRequestException('list', errors);
  }

  @override
  Future<List<BlobDeleteResult>> deleteBlob({
    required String sha256,
    required List<BlossomServerUrl> serverUrls,
    required BlossomAuthorization authorization,
    Future<void>? abortTrigger,
  }) {
    final abort = _abortFor(abortTrigger);
    return Future.wait(
      serverUrls.map(
        (url) => _deleteFromServer(
          serverUrl: url,
          sha256: sha256,
          authorization: authorization,
          abort: abort,
        ),
      ),
    );
  }

  Future<BlobDeleteResult> _deleteFromServer({
    required BlossomServerUrl serverUrl,
    required String sha256,
    required BlossomAuthorization authorization,
    required OperationAbort abort,
  }) async {
    try {
      await _withRetries(
        authorization,
        serverUrl,
        abort,
        (credentials) => _http.delete(
          url: _blobEndpoint(serverUrl, sha256),
          headers: credentials,
          abortTrigger: abort.trigger,
        ),
      );
      return BlobDeleteResult(serverUrl: serverUrl, success: true);
    } on http.RequestAbortedException {
      rethrow;
    } catch (e) {
      return BlobDeleteResult(
        serverUrl: serverUrl,
        success: false,
        error: e.toString(),
      );
    }
  }

  @override
  Future<BlobResponse> directDownload({
    required Uri url,
    Future<void>? abortTrigger,
  }) async {
    final response = await _http.get(url: url, abortTrigger: abortTrigger);
    return BlobResponse(
      data: response.bodyBytes,
      mimeType: response.headers['content-type'],
      contentLength: int.tryParse(response.headers['content-length'] ?? ''),
      contentRange: response.headers['content-range'] ?? '',
    );
  }

  @override
  Future<void> directDownloadToFile({
    required Uri url,
    required String outputPath,
    Future<void>? abortTrigger,
  }) async {
    final response = await _http.getStream(
      url: url,
      abortTrigger: abortTrigger,
    );
    await fileIO.writeFileStream(outputPath, response.stream.map(_bytes));
  }

  @override
  Future<void> downloadBlobToFile({
    required String sha256,
    required String outputPath,
    required List<BlossomServerUrl> serverUrls,
    BlossomAuthorization authorization = const BlossomAuthorization.none(),
    Future<void>? abortTrigger,
  }) async {
    final abort = _abortFor(abortTrigger);
    final errors = <BlossomServerUrl, Object>{};

    // nothing is saved before the bytes proved to be the blob, so a server
    // that fails midway or serves something else leaves the next one a clean
    // start
    for (final url in serverUrls) {
      try {
        final stream = await _getBlobStream(
          sha256: sha256,
          serverUrls: [url],
          authorization: authorization,
          abort: abort,
        );
        await fileIO.writeFileStream(
          outputPath,
          stream.map((response) => response.data),
        );
        return;
      } on BlossomRequestException catch (e) {
        errors.addAll(e.errors);
      } on BlossomHashMismatchException catch (e) {
        errors[url] = e;
      }
    }

    throw BlossomRequestException('get', errors);
  }

  @override
  Future<int> report({
    required BlossomServerUrl serverUrl,
    required String sha256,
    required Nip01Event reportEvent,
    Future<void>? abortTrigger,
  }) async {
    final response = await _http.put(
      url: _endpoint(serverUrl, 'report'),
      body: jsonEncode(reportEvent.toJson()),
      headers: {'Content-Type': 'application/json'},
      abortTrigger: abortTrigger,
    );
    return response.statusCode;
  }

  @override
  Stream<FileHashProgress> computeFileHash(String filePath) {
    return fileIO.computeFileHash(filePath);
  }

  @override
  Future<String> computeHash(Uint8List data) => fileIO.computeHash(data);
}
