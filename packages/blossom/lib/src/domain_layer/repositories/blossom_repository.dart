import 'dart:typed_data';

import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_nip01/dostr_nip01.dart';

import '../entities/blob_upload_progress.dart';
import '../entities/blossom_authorization.dart';
import '../entities/blossom_blob_too_large_exception.dart';
import '../entities/blossom_blobs.dart';
import '../entities/blossom_hash_mismatch_exception.dart';
import '../entities/blossom_request_exception.dart';
import '../entities/blossom_strategies.dart';
import '../entities/file_hash_progress.dart';

/// The authorization the mirrors of the blob a server answered with, whose
/// hash is [sha256], go out with.
typedef BlossomMirrorAuthorization =
    Future<BlossomAuthorization> Function(String sha256);

/// Every operation ends with a `RequestAbortedException` once its
/// `abortTrigger` completes, with a value or an error, as [abortPending] ends
/// them all: the request it waits on is aborted, and no other server is tried.
///
/// A read that takes a `maxBytes` takes no more bytes than that from a
/// server: one that serves more, or says it will, failed with a
/// [BlossomBlobTooLargeException].
abstract class BlossomRepository {
  /// Uploads the blob [sha256] with [strategy], and reports the progress.
  ///
  /// [dataStreamFactory] must be able to produce the body more than once: it
  /// is called once per server, and once more each time a server refuses the
  /// body it was sent for want of an authorization or of a payment.
  ///
  /// A server that takes `PUT /<sha256>` [BUD-13] is sent the blob there, and
  /// any other on `PUT /upload` [BUD-02]. With [serverMediaOptimisation] the
  /// blob goes to `PUT /media` [BUD-05], and the server answers with another
  /// blob.
  ///
  /// [mirrorAuthorization], when given, authorises the mirrors of
  /// [UploadStrategy.mirrorAfterSuccess] instead of [authorization]. A
  /// [serverMediaOptimisation] upload needs it: a mirror wants an `upload`
  /// event naming the hash the server answered with, not the `media` one
  /// naming the hash that was sent.
  ///
  /// A blob of 1 MiB or more is first described to a server that says it
  /// answers `HEAD /upload` [BUD-06], which spares sending it to one that
  /// would refuse it, and sending it twice to one that wants an
  /// authorization or a payment.
  ///
  /// A 2xx answer is a success only when it describes the blob, and that
  /// blob is [sha256] unless [serverMediaOptimisation] made another.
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
  });

  /// Asks each server whether it would accept the upload, without sending the
  /// blob [BUD-06]. With [serverMediaOptimisation] it asks `/media` [BUD-05].
  Future<List<BlobUploadCheck>> checkUpload({
    required String sha256,
    required int contentLength,
    required List<BlossomServerUrl> serverUrls,
    required BlossomAuthorization authorization,
    String? contentType,
    bool serverMediaOptimisation = false,
    Future<void>? abortTrigger,
  });

  /// Uploads the file at [filePath], whose hash is [sha256], reading it in
  /// chunks so it is never held whole in memory. See [uploadBlob] for the
  /// other parameters.
  ///
  /// Native platforms only: a browser has no file paths, so there it fails
  /// with an [UnsupportedError]. Upload with [uploadBlob] instead.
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
  });

  /// Gets the blob from the first server that serves it, or throws a
  /// [BlossomRequestException]. Its bytes hashed to [sha256], so it is
  /// [BlobResponse.verified].
  ///
  /// When a server is cut, the next one that has the blob goes on from there.
  /// A server whose bytes do not hash to [sha256] fails with a
  /// [BlossomHashMismatchException]. One that ended what others started is
  /// asked for the whole blob first, since the start may be what is wrong.
  Future<BlobResponse> getBlob({
    required String sha256,
    required List<BlossomServerUrl> serverUrls,
    BlossomAuthorization authorization = const BlossomAuthorization.none(),
    int? maxBytes,
    Future<void>? abortTrigger,
  });

  /// Downloads the blob to [outputPath] from the first server that serves
  /// it, or throws a [BlossomRequestException]. In a browser it opens the
  /// download dialog, [outputPath] naming the file.
  ///
  /// A server that is cut, or whose bytes do not hash to [sha256], is moved on
  /// from as in [getBlob]: nothing is saved before the bytes proved to be the
  /// blob. A file that cannot be written fails with its own error, and no
  /// other server is tried.
  Future<void> downloadBlobToFile({
    required String sha256,
    required String outputPath,
    required List<BlossomServerUrl> serverUrls,
    BlossomAuthorization authorization = const BlossomAuthorization.none(),
    int? maxBytes,
    Future<void>? abortTrigger,
  });

  /// The url of the blob on the first server that has it, or a
  /// [BlossomRequestException] when none has it.
  Future<String> checkBlob({
    required String sha256,
    required List<BlossomServerUrl> serverUrls,
    BlossomAuthorization authorization = const BlossomAuthorization.none(),
    Future<void>? abortTrigger,
  });

  /// Downloads [url] as it is, without Blossom. Nothing checks what it
  /// serves, so the answer is not [BlobResponse.verified].
  Future<BlobResponse> directDownload({
    required Uri url,
    int? maxBytes,
    Future<void>? abortTrigger,
  });

  /// Downloads [url] to [outputPath] as it is, without Blossom.
  Future<void> directDownloadToFile({
    required Uri url,
    required String outputPath,
    int? maxBytes,
    Future<void>? abortTrigger,
  });

  /// Asks [url] as it is whether it can be read, without Blossom and without
  /// downloading it. Throws an `HttpRequestException` when it refused.
  Future<void> directCheck({required Uri url, Future<void>? abortTrigger});

  /// Streams the blob from the first server that has it, in the chunks the
  /// server sends, read as the caller reads them. When that server is cut,
  /// the next one that has the blob goes on from there.
  ///
  /// [resumeFrom] reads the start of the blob the caller already has, and
  /// [BlobStream.data] is what comes after it. A server that does not send a
  /// part of a blob sends it whole, and its start is dropped.
  ///
  /// [BlobStream.data] ends with a [BlossomHashMismatchException] when the
  /// bytes, those of [resumeFrom] included, do not hash to [sha256], and with
  /// a [BlossomBlobTooLargeException] once they are more than [maxBytes].
  Future<BlobStream> getBlobStream({
    required String sha256,
    required List<BlossomServerUrl> serverUrls,
    BlossomAuthorization authorization = const BlossomAuthorization.none(),
    Stream<List<int>> Function()? resumeFrom,
    int? maxBytes,
    Future<void>? abortTrigger,
  });

  /// Lists the blobs [pubkey] uploaded, as the first server that answers
  /// knows them, or throws a [BlossomRequestException] [BUD-12].
  ///
  /// A page holds at most [limit] blobs, the latest upload first, and starts
  /// after the blob whose sha256 is [cursor]. It names the server that
  /// answered, which the next page is asked from. A server that knows
  /// nothing of pages sends its whole list each time, and the page is cut
  /// out of it.
  Future<BlobListPage> listBlobs({
    required String pubkey,
    required List<BlossomServerUrl> serverUrls,
    String? cursor,
    int? limit,
    DateTime? since,
    DateTime? until,
    BlossomAuthorization authorization = const BlossomAuthorization.none(),
    Future<void>? abortTrigger,
  });

  /// Deletes the blob from every server, and says how each one answered.
  Future<List<BlobDeleteResult>> deleteBlob({
    required String sha256,
    required List<BlossomServerUrl> serverUrls,
    required BlossomAuthorization authorization,
    Future<void>? abortTrigger,
  });

  /// Sends [reportEvent], a signed NIP-56 report of the blob [sha256], to
  /// [serverUrl] [BUD-09]. Throws an `HttpRequestException` when the server
  /// refused it.
  Future<void> report({
    required String sha256,
    required Nip01Event reportEvent,
    required BlossomServerUrl serverUrl,
    Future<void>? abortTrigger,
  });

  /// Asks [serverUrl] to fetch the blob [sha256] from [fileUrl] instead of
  /// being sent it: with `POST /<sha256>` when the server takes it [BUD-13],
  /// with `PUT /mirror` otherwise [BUD-04].
  Future<BlobUploadResult> mirrorToServer({
    required String fileUrl,
    required BlossomServerUrl serverUrl,
    required String sha256,
    required BlossomAuthorization authorization,
    Future<void>? abortTrigger,
  });

  /// Hashes the file at [filePath], reading it in chunks, and reports the
  /// progress. The last event carries [FileHashProgress.hash].
  ///
  /// Native platforms only, as [uploadBlobFromFile].
  Stream<FileHashProgress> computeFileHash(String filePath);

  /// The hex sha256 of [data], in lowercase. A large blob is hashed away from
  /// the isolate that asks, so an app stays responsive meanwhile.
  Future<String> computeHash(Uint8List data);

  /// Ends the operations in flight with a `RequestAbortedException`: the
  /// request each one waits on is aborted, and none sends another, so no
  /// other server is tried. Operations started later run as usual.
  void abortPending();
}
