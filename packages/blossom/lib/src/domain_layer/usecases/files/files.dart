import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:http/http.dart' show RequestAbortedException;

import '../../entities/blossom_blob_too_large_exception.dart';
import '../../entities/blossom_blobs.dart';
import '../../entities/blossom_file.dart';
import '../../entities/blossom_request_exception.dart';
import '../../entities/blossom_strategies.dart';
import '../../entities/blossom_uri.dart';
import 'blob_upload.dart';
import 'blossom.dart';
import 'blossom_exceptions.dart';

/// The blob a url names, and where it says to look for it.
class _Blob {
  final String sha256;

  /// the servers the url names, which a read tries first
  final List<String> servers;

  /// the users the url says uploaded the blob, whose server lists a read
  /// tries next
  final List<String> authors;

  /// the url when it is a `blossom:` URI, null when it is an http one
  final BlossomUri? uri;

  const _Blob(
    this.sha256, {
    required this.servers,
    this.authors = const [],
    this.uri,
  });
}

/// whether [error] says no server served the blob, rather than that the read
/// was cancelled or could not be authorised
bool _noServerServed(Object error) =>
    error is BlossomRequestException || error is BlossomNoServerListException;

/// The most bytes a read of [blob] takes: [maxBytes], or the size a
/// `blossom:` URI says the blob has when that is less.
int? _limitOf(_Blob blob, int? maxBytes) {
  final size = blob.uri?.size;
  if (size == null || maxBytes == null) return size ?? maxBytes;
  return size < maxBytes ? size : maxBytes;
}

/// Uploads, downloads and deletes files with a simpler API than [Blossom]: it
/// takes any url, and goes through Blossom only when the url names a blob.
///
/// A url names a blob when it is a `blossom:` URI [BUD-10], or an http url
/// whose path holds a sha256, such as `https://cdn.example.com/<sha256>.pdf`.
/// When it holds several, the last one names the blob [BUD-03].
///
/// Every method takes the `abortTrigger` of [Blossom].
class Files {
  final Blossom _blossom;

  Files(this._blossom);

  /// The blob [url] names, null when it names none. Throws a
  /// [FormatException] for a `blossom:` URI that cannot be read.
  static _Blob? _blobOf(String url) {
    if (url.trimLeft().toLowerCase().startsWith('blossom:')) {
      final uri = BlossomUri.parse(url);
      return _Blob(
        uri.sha256,
        servers: uri.serverUrls,
        authors: uri.authors,
        uri: uri,
      );
    }

    final match = Blossom.sha256MatchIn(url);
    if (match == null) return null;
    return _Blob(
      match.group(1)!.toLowerCase(),
      servers: [url.substring(0, match.start)],
    );
  }

  /// Runs [read] on the servers [blob] names, then on [serverUrls], then on
  /// the server list of each of [blob]'s authors and of [pubkey], each list
  /// being read only once what came before did not have the blob.
  Future<T> _read<T>(
    _Blob blob,
    List<String>? serverUrls,
    String? pubkey,
    Future<T> Function(List<String> serverUrls, String? owner) read,
  ) async {
    final owners = {...blob.authors, ?pubkey}.toList();
    final servers = [...blob.servers, ...?serverUrls];
    final failures = <BlossomRequestException>[];

    Object? first;
    StackTrace? firstStackTrace;
    for (var i = 0; i == 0 || i < owners.length; i++) {
      try {
        return await read(
          i == 0 ? servers : const [],
          owners.elementAtOrNull(i),
        );
      } catch (error, stackTrace) {
        if (error is! BlossomRequestException &&
            error is! BlossomNoServerListException) {
          rethrow;
        }
        if (error is BlossomRequestException) failures.add(error);
        first ??= error;
        firstStackTrace ??= stackTrace;
      }
    }

    if (failures.length < 2) {
      Error.throwWithStackTrace(
        failures.firstOrNull ?? first!,
        firstStackTrace!,
      );
    }
    throw BlossomRequestException(failures.first.operation, {
      for (final failure in failures) ...failure.errors,
    });
  }

  /// Uploads [file]: the [BlobUpload] says how each server answered once it
  /// is [BlobUpload.done], and where it stands meanwhile. The parameters are
  /// those of [Blossom.uploadBlob].
  ///
  /// Without [serverUrls], it goes to the logged-in account's server list
  /// (kind 10063), and [BlobUpload.done] fails with a
  /// [BlossomNoServerListException] when there is none.
  BlobUpload upload({
    required BlossomFile file,
    List<String>? serverUrls,
    UploadStrategy strategy = UploadStrategy.mirrorAfterSuccess,
    bool serverMediaOptimisation = false,
    AuthPolicy? auth,
    List<String>? pinFor,
    Future<void>? abortTrigger,
  }) {
    return _blossom.uploadBlob(
      data: file.data,
      serverUrls: serverUrls,
      contentType: file.mimeType,
      strategy: strategy,
      serverMediaOptimisation: serverMediaOptimisation,
      auth: auth,
      precomputedSha256: file.sha256,
      pinFor: pinFor,
      abortTrigger: abortTrigger,
    );
  }

  /// Uploads the file at [filePath], see [Blossom.uploadBlobFromFile].
  ///
  /// Native platforms only (Windows, macOS, Linux, Android, iOS). In a
  /// browser, use [uploadFromStream].
  BlobUpload uploadFromFile({
    required String filePath,
    List<String>? serverUrls,
    String? contentType,
    UploadStrategy strategy = UploadStrategy.mirrorAfterSuccess,
    bool serverMediaOptimisation = false,
    AuthPolicy? auth,
    List<String>? pinFor,
    Future<void>? abortTrigger,
  }) {
    return _blossom.uploadBlobFromFile(
      filePath: filePath,
      serverUrls: serverUrls,
      contentType: contentType,
      strategy: strategy,
      serverMediaOptimisation: serverMediaOptimisation,
      auth: auth,
      pinFor: pinFor,
      abortTrigger: abortTrigger,
    );
  }

  /// Uploads the [contentLength] bytes [openRead] reads, on every platform,
  /// such as a file the app picked, see [Blossom.uploadBlobFromStream].
  BlobUpload uploadFromStream({
    required Stream<List<int>> Function() openRead,
    required int contentLength,
    List<String>? serverUrls,
    String? contentType,
    UploadStrategy strategy = UploadStrategy.mirrorAfterSuccess,
    bool serverMediaOptimisation = false,
    AuthPolicy? auth,
    List<String>? pinFor,
    Future<void>? abortTrigger,
  }) {
    return _blossom.uploadBlobFromStream(
      openRead: openRead,
      contentLength: contentLength,
      serverUrls: serverUrls,
      contentType: contentType,
      strategy: strategy,
      serverMediaOptimisation: serverMediaOptimisation,
      auth: auth,
      pinFor: pinFor,
      abortTrigger: abortTrigger,
    );
  }

  /// Deletes the blob from [serverUrls], or from the logged-in account's
  /// server list (kind 10063), and says how each server answered, see
  /// [Blossom.deleteBlob].
  ///
  /// Name the uploader with [auth]: a server deletes a blob for nobody else.
  /// Without it, and without an `AuthHandler` to agree to the logged-in
  /// account, it throws a [BlossomAuthUnavailableException] before anything
  /// is sent.
  Future<List<BlobDeleteResult>> delete({
    required String sha256,
    List<String>? serverUrls,
    AuthPolicy? auth,
    Future<void>? abortTrigger,
  }) {
    return _blossom.deleteBlob(
      sha256: sha256,
      serverUrls: serverUrls,
      auth: auth,
      abortTrigger: abortTrigger,
    );
  }

  /// Downloads [url].
  ///
  /// A url naming a blob is read from the servers it names first, then from
  /// [serverUrls], then from the server lists (kind 10063) of the authors it
  /// names and of [pubkeyToFetchUserServerList], each read only once the
  /// others did not have the blob. Bytes that do not hash to the blob's
  /// sha256 are refused, see [Blossom.getBlob].
  ///
  /// Any other url is fetched as it is. So is an http url that looks like a
  /// blob's once no server served that blob, since it may name something
  /// else, as a NIP-96 url holding the hash of the original file does. What
  /// it serves is then not checked, and [BlobResponse.verified] says so.
  ///
  /// With [strict], a url that names a blob gives that blob or fails: it is
  /// never fetched as it is, so the bytes always hash to its sha256.
  ///
  /// The download is held in memory, so give [maxBytes] for a url nobody
  /// vouches for: a server that serves more bytes than that, or says it
  /// will, fails with a [BlossomBlobTooLargeException], and a blob moves on
  /// to the next server. A `blossom:` URI that says the size of its blob
  /// (`sz`) is read up to that size, or up to [maxBytes] when that is less.
  ///
  /// [auth] says which identity the download may be attributed to, see
  /// [AuthPolicy]. A url fetched as it is never gets it. [authForAnyBlob] is
  /// that of [Blossom.getBlob].
  Future<BlobResponse> download({
    required String url,
    List<String>? serverUrls,
    String? pubkeyToFetchUserServerList,
    AuthPolicy? auth,
    bool authForAnyBlob = false,
    bool strict = false,
    int? maxBytes,
    Future<void>? abortTrigger,
  }) async {
    final blob = _blobOf(url);
    if (blob == null) {
      return _blossom.directDownload(
        url: Uri.parse(url),
        maxBytes: maxBytes,
        abortTrigger: abortTrigger,
      );
    }

    try {
      return await _read(
        blob,
        serverUrls,
        pubkeyToFetchUserServerList,
        (servers, owner) => _blossom.getBlob(
          sha256: blob.sha256,
          serverUrls: servers,
          pubkeyToFetchUserServerList: owner,
          auth: auth,
          authForAnyBlob: authForAnyBlob,
          maxBytes: _limitOf(blob, maxBytes),
          abortTrigger: abortTrigger,
        ),
      );
    } catch (error, stackTrace) {
      if (strict || blob.uri != null || !_noServerServed(error)) rethrow;
      try {
        return await _blossom.directDownload(
          url: Uri.parse(url),
          maxBytes: maxBytes,
          abortTrigger: abortTrigger,
        );
      } on RequestAbortedException {
        rethrow;
      } catch (_) {
        Error.throwWithStackTrace(error, stackTrace);
      }
    }
  }

  /// Downloads [url] to [outputPath] without holding it in memory. In a
  /// browser it opens the download dialog, [outputPath] naming the file.
  ///
  /// Servers are tried as in [download], and a url is fetched as it is in
  /// the same cases, unless [strict] says a url that names a blob must give
  /// that blob. Nothing is saved from a server whose bytes do not hash to the
  /// blob's sha256, see [Blossom.downloadBlobToFile].
  ///
  /// Completes with whether the bytes it saved hashed to the sha256 [url]
  /// names: false for a url fetched as it is, which nothing checks.
  ///
  /// [maxBytes] is that of [download], for the disk this time.
  ///
  /// [auth] says which identity the download may be attributed to, see
  /// [AuthPolicy]. A url fetched as it is never gets it. [authForAnyBlob] is
  /// that of [Blossom.getBlob].
  Future<bool> downloadToFile({
    required String url,
    required String outputPath,
    AuthPolicy? auth,
    bool authForAnyBlob = false,
    List<String>? serverUrls,
    String? pubkeyToFetchUserServerList,
    bool strict = false,
    int? maxBytes,
    Future<void>? abortTrigger,
  }) async {
    final blob = _blobOf(url);
    if (blob == null) {
      await _blossom.directDownloadToFile(
        url: Uri.parse(url),
        outputPath: outputPath,
        maxBytes: maxBytes,
        abortTrigger: abortTrigger,
      );
      return false;
    }

    try {
      await _read(
        blob,
        serverUrls,
        pubkeyToFetchUserServerList,
        (servers, owner) => _blossom.downloadBlobToFile(
          sha256: blob.sha256,
          outputPath: outputPath,
          auth: auth,
          authForAnyBlob: authForAnyBlob,
          serverUrls: servers,
          pubkeyToFetchUserServerList: owner,
          maxBytes: _limitOf(blob, maxBytes),
          abortTrigger: abortTrigger,
        ),
      );
      return true;
    } catch (error, stackTrace) {
      if (strict || blob.uri != null || !_noServerServed(error)) rethrow;
      try {
        await _blossom.directDownloadToFile(
          url: Uri.parse(url),
          outputPath: outputPath,
          maxBytes: maxBytes,
          abortTrigger: abortTrigger,
        );
        return false;
      } on RequestAbortedException {
        rethrow;
      } catch (_) {
        Error.throwWithStackTrace(error, stackTrace);
      }
    }
  }

  /// A url [url] can be read from, without downloading it.
  ///
  /// A url that names no blob is returned as it is, unchecked. For one that
  /// does, servers are tried as in [download]: the answer is [url] itself
  /// when its own server has the blob, else the url of another server that
  /// has it, ending with the extension of a `blossom:` URI.
  ///
  /// An http url that looks like a blob's is asked as it is once no server
  /// has that blob, as [download] fetches it, and is the answer when it can
  /// be read. Throws a [BlossomRequestException] when it cannot either, and
  /// without asking with [strict], which answers with a url of that blob or
  /// fails.
  ///
  /// [auth] says which identity the check may be attributed to, see
  /// [AuthPolicy]. A url asked as it is never gets it. [authForAnyBlob] is
  /// that of [Blossom.getBlob].
  Future<String> checkUrl({
    required String url,
    List<String>? serverUrls,
    String? pubkeyToFetchUserServerList,
    AuthPolicy? auth,
    bool authForAnyBlob = false,
    bool strict = false,
    Future<void>? abortTrigger,
  }) async {
    final blob = _blobOf(url);
    if (blob == null) return url;

    final String alive;
    try {
      alive = await _read(
        blob,
        serverUrls,
        pubkeyToFetchUserServerList,
        (servers, owner) => _blossom.checkBlob(
          sha256: blob.sha256,
          serverUrls: servers,
          pubkeyToFetchUserServerList: owner,
          auth: auth,
          authForAnyBlob: authForAnyBlob,
          abortTrigger: abortTrigger,
        ),
      );
    } catch (error, stackTrace) {
      if (strict || blob.uri != null || !_noServerServed(error)) rethrow;
      try {
        await _blossom.directCheck(
          url: Uri.parse(url),
          abortTrigger: abortTrigger,
        );
        return url;
      } on RequestAbortedException {
        rethrow;
      } catch (_) {
        Error.throwWithStackTrace(error, stackTrace);
      }
    }
    final uri = blob.uri;
    if (uri != null) return '$alive.${uri.extension}';

    // the url as given keeps its extension
    final server = BlossomServerUrl.tryParse(blob.servers.single);
    return alive == '$server/${blob.sha256}' ? url : alive;
  }
}
