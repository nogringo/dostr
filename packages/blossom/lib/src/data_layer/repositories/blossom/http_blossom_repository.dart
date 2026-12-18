import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:http/http.dart' as http;

import '../../../domain_layer/entities/blob_upload_progress.dart';
import '../../../domain_layer/entities/blossom_authorization.dart';
import '../../../domain_layer/entities/blossom_blob_too_large_exception.dart';
import '../../../domain_layer/entities/blossom_blobs.dart';
import '../../../domain_layer/entities/blossom_hash_mismatch_exception.dart';
import '../../../domain_layer/entities/blossom_payment.dart';
import '../../../domain_layer/entities/blossom_request_exception.dart';
import '../../../domain_layer/entities/blossom_strategies.dart';
import '../../../domain_layer/entities/file_hash_progress.dart';
import '../../../domain_layer/entities/operation_abort.dart';
import '../../../domain_layer/repositories/blossom_repository.dart';
import '../../http/blossom_http.dart';
import '../../http/body_upload.dart';
import '../../io/file_io.dart';
import 'blossom_requests.dart';
import 'blossom_uploads.dart';

Uint8List _bytes(List<int> chunk) =>
    chunk is Uint8List ? chunk : Uint8List.fromList(chunk);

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
Stream<Uint8List> _verified(
  Stream<Uint8List> chunks,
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
        hashing.add(chunk);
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

/// The page of [limit] blobs at most that comes after the blob [cursor]
/// names, cut out of what a server answered. A server that knows nothing of
/// pages sends its whole list each time, the blob of [cursor] included.
List<BlobDescriptor> _pageOf(
  List<BlobDescriptor> blobs,
  String? cursor,
  int? limit,
) {
  final named = cursor == null
      ? -1
      : blobs.indexWhere((blob) => blob.sha256.toLowerCase() == cursor);
  final page = named < 0 ? blobs : blobs.sublist(named + 1);
  return limit == null || limit < 0 || page.length <= limit
      ? page
      : page.sublist(0, limit);
}

class HttpBlossomRepository implements BlossomRepository {
  final BlossomHttp _http;
  final BlossomRequests _requests;
  final BlossomUploads _uploads;
  final FileIO fileIO;

  /// how many times [abortPending] ran
  int _aborts = 0;

  /// [paymentHandler] pays a server that answers 402 [BUD-07]. Without one,
  /// such a server refused the request. [bodyUpload] sends the body of an
  /// upload in place of [client].
  ///
  /// A server that sent nothing for [responseTimeout] failed, with a
  /// [TimeoutException]: before its answer starts, unless the request is an
  /// upload or a mirror, which it answers once it has the blob, then between
  /// two parts of that answer. A server that took nothing of the body of an
  /// upload for that long failed the same. Without one, a server may take
  /// forever.
  factory HttpBlossomRepository({
    required http.Client client,
    required FileIO fileIO,
    BlossomPaymentHandler? paymentHandler,
    BodyUpload? bodyUpload,
    Duration? responseTimeout,
  }) {
    final blossomHttp = BlossomHttp(
      client,
      bodyUpload: bodyUpload,
      responseTimeout: responseTimeout,
    );
    final requests = BlossomRequests(blossomHttp, paymentHandler);
    return HttpBlossomRepository._(
      blossomHttp,
      requests,
      BlossomUploads(blossomHttp, requests),
      fileIO,
    );
  }

  HttpBlossomRepository._(
    this._http,
    this._requests,
    this._uploads,
    this.fileIO,
  );

  @override
  void abortPending() {
    _aborts++;
    _http.abortPending();
  }

  /// An operation makes its abort when it starts, and checks it after it
  /// waited on something other than a request, such as a signer.
  OperationAbort _abortFor(Future<void>? trigger) =>
      OperationAbort(() => _aborts, trigger);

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
    yield* _uploads.upload(
      sha256: sha256,
      dataStreamFactory: dataStreamFactory,
      contentLength: contentLength,
      authorization: authorization,
      contentType: contentType,
      serverUrls: serverUrls,
      strategy: strategy,
      serverMediaOptimisation: serverMediaOptimisation,
      mirrorAuthorization: mirrorAuthorization,
      abort: _abortFor(abortTrigger),
    );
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
      dataStreamFactory: () => fileIO.readFileAsStream(filePath),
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
      final response = await _requests.withRetries(
        authorization,
        serverUrl,
        abort,
        pays: false,
        (credentials) => _http.head(
          url: serverEndpoint(serverUrl, endpoint),
          headers: {
            ...uploadCheckHeaders(
              sha256: sha256,
              contentLength: contentLength,
              contentType: contentType,
            ),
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
        statusCode: statusCodeOf(e),
        reason: reasonOf(e),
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
  }) => _uploads.mirror(
    fileUrl: fileUrl,
    serverUrl: serverUrl,
    sha256: sha256,
    authorization: authorization,
    abort: _abortFor(abortTrigger),
  );

  /// What the first of [serverUrls] to serve [read] answered, or a
  /// [BlossomRequestException] saying why each one failed.
  Future<T> _firstToServe<T>(
    String operation,
    List<BlossomServerUrl> serverUrls,
    Future<T> Function(BlossomServerUrl serverUrl) read,
  ) async {
    final errors = <BlossomServerUrl, Object>{};

    for (final serverUrl in serverUrls) {
      try {
        return await read(serverUrl);
      } on http.RequestAbortedException {
        rethrow;
      } catch (e) {
        errors[serverUrl] = e;
      }
    }

    throw BlossomRequestException(operation, errors);
  }

  @override
  Future<BlobResponse> getBlob({
    required String sha256,
    required List<BlossomServerUrl> serverUrls,
    BlossomAuthorization authorization = const BlossomAuthorization.none(),
    int? maxBytes,
    Future<void>? abortTrigger,
  }) {
    final abort = _abortFor(abortTrigger);
    return _firstToServe('get', serverUrls, (serverUrl) async {
      final response = await _requests.withRetries(
        authorization,
        serverUrl,
        abort,
        (credentials) => _http.get(
          url: blobEndpoint(serverUrl, sha256),
          headers: credentials,
          maxBytes: maxBytes,
          abortTrigger: abort.trigger,
        ),
      );
      final data = response.bodyBytes;
      final mismatch = _mismatch(
        serverUrl,
        sha256,
        await fileIO.computeHash(data),
      );
      if (mismatch != null) throw mismatch;
      return BlobResponse(
        data: data,
        mimeType: response.headers['content-type'],
        contentLength: int.tryParse(response.headers['content-length'] ?? ''),
        verified: true,
      );
    });
  }

  @override
  Future<String> checkBlob({
    required String sha256,
    required List<BlossomServerUrl> serverUrls,
    BlossomAuthorization authorization = const BlossomAuthorization.none(),
    Future<void>? abortTrigger,
  }) {
    final abort = _abortFor(abortTrigger);
    return _firstToServe('check', serverUrls, (serverUrl) async {
      final blobUrl = blobEndpoint(serverUrl, sha256);
      await _requests.withRetries(
        authorization,
        serverUrl,
        abort,
        pays: false,
        (credentials) => _http.head(
          url: blobUrl,
          headers: credentials,
          abortTrigger: abort.trigger,
        ),
      );
      return blobUrl.toString();
    });
  }

  @override
  Future<BlobStream> getBlobStream({
    required String sha256,
    required List<BlossomServerUrl> serverUrls,
    BlossomAuthorization authorization = const BlossomAuthorization.none(),
    int? maxBytes,
    Future<void>? abortTrigger,
  }) {
    final abort = _abortFor(abortTrigger);
    return _firstToServe(
      'get',
      serverUrls,
      (serverUrl) =>
          _blobStreamFrom(serverUrl, sha256, authorization, abort, maxBytes),
    );
  }

  /// The blob as [serverUrl] sends it, read as the caller reads, ending with
  /// a [BlossomHashMismatchException] when the bytes are not the blob, or
  /// with a [BlossomBlobTooLargeException] when they are more than
  /// [maxBytes].
  Future<BlobStream> _blobStreamFrom(
    BlossomServerUrl serverUrl,
    String sha256,
    BlossomAuthorization authorization,
    OperationAbort abort,
    int? maxBytes,
  ) async {
    final response = await _requests.withRetries(
      authorization,
      serverUrl,
      abort,
      (credentials) => _http.getStream(
        url: blobEndpoint(serverUrl, sha256),
        headers: credentials,
        maxBytes: maxBytes,
        abortTrigger: abort.trigger,
      ),
    );
    return BlobStream(
      data: _verified(response.stream.map(_bytes), sha256, serverUrl),
      mimeType: response.headers['content-type'],
      contentLength: response.contentLength,
    );
  }

  @override
  Future<BlobListPage> listBlobs({
    required String pubkey,
    required List<BlossomServerUrl> serverUrls,
    String? cursor,
    int? limit,
    DateTime? since,
    DateTime? until,
    BlossomAuthorization authorization = const BlossomAuthorization.none(),
    Future<void>? abortTrigger,
  }) {
    final abort = _abortFor(abortTrigger);
    final after = cursor?.toLowerCase();
    final queryParams = <String, String>{
      'cursor': ?after,
      if (limit != null) 'limit': '$limit',
      if (since != null) 'since': '${since.millisecondsSinceEpoch ~/ 1000}',
      if (until != null) 'until': '${until.millisecondsSinceEpoch ~/ 1000}',
    };

    return _firstToServe('list', serverUrls, (serverUrl) async {
      final response = await _requests.withRetries(
        authorization,
        serverUrl,
        abort,
        (credentials) => _http.getList(
          url: serverEndpoint(
            serverUrl,
            'list/$pubkey',
          ).replace(queryParameters: queryParams),
          headers: credentials,
          abortTrigger: abort.trigger,
        ),
      );

      final List<dynamic> json = jsonDecode(response.body);
      return BlobListPage(
        serverUrl: serverUrl,
        blobs: _pageOf(
          json.map((j) => BlobDescriptor.fromJson(j)).toList(),
          after,
          limit,
        ),
      );
    });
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
      await _requests.withRetries(
        authorization,
        serverUrl,
        abort,
        (credentials) => _http.delete(
          url: blobEndpoint(serverUrl, sha256),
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
        statusCode: statusCodeOf(e),
        reason: reasonOf(e),
      );
    }
  }

  @override
  Future<BlobResponse> directDownload({
    required Uri url,
    int? maxBytes,
    Future<void>? abortTrigger,
  }) async {
    final response = await _http.get(
      url: url,
      maxBytes: maxBytes,
      abortTrigger: abortTrigger,
    );
    return BlobResponse(
      data: response.bodyBytes,
      mimeType: response.headers['content-type'],
      contentLength: int.tryParse(response.headers['content-length'] ?? ''),
    );
  }

  @override
  Future<void> directDownloadToFile({
    required Uri url,
    required String outputPath,
    int? maxBytes,
    Future<void>? abortTrigger,
  }) async {
    final response = await _http.getStream(
      url: url,
      maxBytes: maxBytes,
      abortTrigger: abortTrigger,
    );
    await fileIO.writeFileStream(outputPath, response.stream.map(_bytes));
  }

  @override
  Future<void> directCheck({required Uri url, Future<void>? abortTrigger}) =>
      _http.head(url: url, abortTrigger: abortTrigger);

  @override
  Future<void> downloadBlobToFile({
    required String sha256,
    required String outputPath,
    required List<BlossomServerUrl> serverUrls,
    BlossomAuthorization authorization = const BlossomAuthorization.none(),
    int? maxBytes,
    Future<void>? abortTrigger,
  }) async {
    final abort = _abortFor(abortTrigger);
    final errors = <BlossomServerUrl, Object>{};

    // nothing is saved before the bytes proved to be the blob, so a server
    // that fails midway or serves something else leaves the next one a clean
    // start
    for (final serverUrl in serverUrls) {
      final BlobStream blob;
      try {
        blob = await _blobStreamFrom(
          serverUrl,
          sha256,
          authorization,
          abort,
          maxBytes,
        );
      } on http.RequestAbortedException {
        rethrow;
      } catch (e) {
        errors[serverUrl] = e;
        continue;
      }

      Object? serverError;
      try {
        await fileIO.writeFileStream(
          outputPath,
          blob.data.handleError((Object error) {
            serverError = error;
            throw error;
          }),
        );
        return;
      } on http.RequestAbortedException {
        rethrow;
      } catch (_) {
        final failure = serverError;
        // a file that cannot be written fails the same on every server
        if (failure == null) rethrow;
        errors[serverUrl] = failure;
      }
    }

    throw BlossomRequestException('get', errors);
  }

  @override
  Future<void> report({
    required BlossomServerUrl serverUrl,
    required String sha256,
    required Nip01Event reportEvent,
    Future<void>? abortTrigger,
  }) => _http.put(
    url: serverEndpoint(serverUrl, 'report'),
    body: jsonEncode(reportEvent.toJson()),
    headers: {'Content-Type': 'application/json'},
    abortTrigger: abortTrigger,
  );

  @override
  Stream<FileHashProgress> computeFileHash(String filePath) {
    return fileIO.computeFileHash(filePath);
  }

  @override
  Future<String> computeHash(Uint8List data) => fileIO.computeHash(data);
}
