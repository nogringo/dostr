import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:http/http.dart' as http;

import '../../../config/blossom_defaults.dart';
import '../../../data_layer/http/body_upload_platform.dart';
import '../../../data_layer/io/file_io_platform.dart';
import '../../../data_layer/repositories/blossom/http_blossom_repository.dart';
import '../../entities/blob_upload_progress.dart';
import '../../entities/blossom_authorization.dart';
import '../../entities/blossom_blob_too_large_exception.dart';
import '../../entities/blossom_blobs.dart';
import '../../entities/blossom_hash_mismatch_exception.dart';
import '../../entities/blossom_payment.dart';
import '../../entities/blossom_request_exception.dart';
import '../../entities/blossom_strategies.dart';
import '../../entities/file_hash_progress.dart';
import '../../entities/http_request_exception.dart';
import '../../entities/operation_abort.dart';
import '../../repositories/blossom_repository.dart';
import 'blob_upload.dart';
import 'blossom_auth_plan.dart';
import 'blossom_exceptions.dart';

/// Sends the blob [sha256] as [plan] says, its mirrors authorised by
/// [mirrorAuthorization] when there is one, until [abortTrigger] completes.
typedef _UploadStart =
    Stream<BlobUploadProgress> Function(
      BlossomAuthPlan plan,
      String sha256,
      BlossomMirrorAuthorization? mirrorAuthorization,
      Future<void> abortTrigger,
    );

/// The servers in [pubkey]'s Blossom server list (kind 10063, BUD-03), or
/// null when they have none.
typedef BlossomServerListResolver =
    Future<List<String>?> Function(String pubkey);

final _hex64 = RegExp(r'^[0-9a-f]{64}$');

/// [value] in lowercase, as the paths and the events want it, or a
/// [FormatException] when it is not the 64 hex characters of a [what]: it
/// goes into the path of a request as it is.
String _hex(String value, String what) {
  final hex = value.toLowerCase();
  if (!_hex64.hasMatch(hex)) throw FormatException('Not a $what', value);
  return hex;
}

/// [pubkeys] in lowercase, each once, or a [FormatException] for one that is
/// not a pubkey
List<String> _pubkeys(List<String>? pubkeys) => {
  for (final pubkey in pubkeys ?? const <String>[]) _hex(pubkey, 'pubkey'),
}.toList();

/// The servers of [servers] that [BlossomServerUrl.tryParse] accepts,
/// normalized, less those [seen] or an earlier one already names. The ones it
/// keeps join [seen].
List<BlossomServerUrl> _distinctServers(
  Iterable<String> servers, [
  Set<BlossomServerUrl>? seen,
]) {
  final named = seen ?? {};
  return [
    for (final server in servers.map(BlossomServerUrl.tryParse).nonNulls)
      if (named.add(server)) server,
  ];
}

/// The servers a call named, as [_distinctServers] keeps them, or a
/// [BlossomNoServerListException] when it keeps none
List<BlossomServerUrl> _givenServers(Iterable<String> servers) {
  final kept = _distinctServers(servers);
  if (kept.isEmpty) throw const BlossomNoServerListException();
  return kept;
}

/// The sha256 of [data], which must be [contentLength] bytes long, reported
/// as it is read
Stream<FileHashProgress> _hashOf(
  Stream<List<int>> data,
  int contentLength,
) async* {
  late Digest digest;
  final hashing = sha256.startChunkedConversion(
    ChunkedConversionSink<Digest>.withCallback(
      (digests) => digest = digests.single,
    ),
  );
  var processedBytes = 0;
  yield FileHashProgress(processedBytes: 0, totalBytes: contentLength);
  await for (final chunk in data) {
    hashing.add(chunk);
    processedBytes += chunk.length;
    yield FileHashProgress(
      processedBytes: processedBytes,
      totalBytes: contentLength,
    );
  }
  hashing.close();
  if (processedBytes != contentLength) {
    throw ArgumentError.value(
      contentLength,
      'contentLength',
      'is not the $processedBytes bytes openRead read',
    );
  }
  yield FileHashProgress(
    processedBytes: processedBytes,
    totalBytes: contentLength,
    isComplete: true,
    hash: digest.toString(),
  );
}

/// Every Blossom operation, on the servers the caller names or on a user's
/// server list (kind 10063). `Files` wraps it in a simpler API that takes
/// urls.
///
/// Every operation takes an `abortTrigger`. Once it completes, with a value
/// or an error, that operation ends with a `RequestAbortedException` (from
/// `package:http`) as [abortPending] would end it, and the others go on.
///
/// A sha256 or a pubkey that is not 64 hex characters fails with a
/// [FormatException] before anything is sent.
class Blossom {
  /// kind of the authorization events [BUD-11]
  static const kBlossomAuthorization = blossomAuthorizationKind;

  /// kind of the reports [NIP-56]
  static const int kReport = 1984;

  /// kind of a user's server list [BUD-03]
  static const kBlossomUserServerList = 10063;

  /// Matches a sha256 in a blob url, which may end with a file extension
  /// [BUD-01], a query or a fragment. A url may hold several, such as a
  /// pubkey before the hash: [sha256MatchIn] gives the one that names the
  /// blob.
  static final sha256Regex = RegExp(r'/([a-fA-F0-9]{64})(?=[./?#]|$)');

  /// The match of [sha256Regex] that names the blob of [url], the last one
  /// [BUD-03], null when [url] holds none. Its first group is the sha256.
  static RegExpMatch? sha256MatchIn(String url) =>
      sha256Regex.allMatches(url).lastOrNull;

  final BlossomServerListResolver? _getUserServerList;
  final BlossomRepository _blossomImpl;
  final AuthAccounts? _accounts;
  final BlossomAuthPlanner _auth;

  /// the client this instance made, which [close] closes
  final http.Client? _ownedClient;

  /// [accounts] gives the logged-in account, [signerFactory] makes the
  /// throwaway keys, and [getUserServerList] reads a user's kind 10063 list.
  /// A read needs none of them: without [accounts] nobody is logged in, and
  /// without [getUserServerList] nobody has a list. An operation that signs
  /// with a throwaway key throws a [StateError] without [signerFactory].
  ///
  /// It talks to the servers over HTTP with [httpClient], or with a client of
  /// its own that [close] closes. In a browser, an upload goes through
  /// [httpClient] too when one is given, and the `BrowserClient` of
  /// `package:http` reads a whole body into memory before it sends anything:
  /// see [uploadBlobFromStream]. [paymentHandler] pays a server that asks
  /// for it [BUD-07]: without one, such a server refused the request.
  /// [blossomRepository] replaces that HTTP layer, [responseTimeout]
  /// included, and can be given with none of them.
  ///
  /// A server that sent nothing for [responseTimeout], which is
  /// [defaultBlossomResponseTimeout] unless given, failed with a
  /// `TimeoutException`, so a read moves on to the next server. It times the
  /// wait for the answer to start, then each wait for more of it, never the
  /// answer as a whole: a large blob takes as long as it needs while it keeps
  /// coming. The answer to an upload or to a mirror may take any time to
  /// start, since a server gives it once it has the blob: end those with an
  /// `abortTrigger`. An upload is timed while its body goes out instead, and
  /// failed once the server took nothing of it for that long.
  ///
  /// [authExpiration] is how long a signed kind 24242 event stays valid,
  /// [defaultBlossomAuthExpiration] unless given. An operation that outlives
  /// it signs a new one when a server refuses the expired one.
  factory Blossom({
    AuthAccounts? accounts,
    LocalSignerFactory? signerFactory,
    BlossomServerListResolver? getUserServerList,
    AuthHandler? authHandler,
    http.Client? httpClient,
    BlossomPaymentHandler? paymentHandler,
    Duration? responseTimeout,
    BlossomRepository? blossomRepository,
    Duration authExpiration = defaultBlossomAuthExpiration,
  }) {
    if (blossomRepository != null &&
        (httpClient != null ||
            paymentHandler != null ||
            responseTimeout != null)) {
      throw ArgumentError(
        'Blossom takes a blossomRepository, or an httpClient, a '
        'paymentHandler and a responseTimeout, not both',
      );
    }
    final ownedClient = httpClient == null && blossomRepository == null
        ? http.Client()
        : null;
    return Blossom._(
      accounts: accounts,
      signerFactory: signerFactory,
      getUserServerList: getUserServerList,
      authHandler: authHandler,
      blossomRepository:
          blossomRepository ??
          HttpBlossomRepository(
            client: httpClient ?? ownedClient!,
            fileIO: createFileIO(),
            paymentHandler: paymentHandler,
            responseTimeout: responseTimeout ?? defaultBlossomResponseTimeout,
            // a client the caller gave sends every request, uploads included
            bodyUpload: httpClient == null ? createBodyUpload() : null,
          ),
      ownedClient: ownedClient,
      authExpiration: authExpiration,
    );
  }

  Blossom._({
    required AuthAccounts? accounts,
    required LocalSignerFactory? signerFactory,
    required BlossomServerListResolver? getUserServerList,
    required AuthHandler? authHandler,
    required BlossomRepository blossomRepository,
    required http.Client? ownedClient,
    required Duration authExpiration,
  }) : _accounts = accounts,
       _auth = BlossomAuthPlanner(
         accounts: accounts,
         signerFactory: signerFactory,
         authHandler: authHandler,
         authExpiration: authExpiration,
       ),
       _getUserServerList = getUserServerList,
       _blossomImpl = blossomRepository,
       _ownedClient = ownedClient;

  /// how many times [abortPending] ran
  int _aborts = 0;

  /// Ends the operations in flight with a `RequestAbortedException` (from
  /// `package:http`), including those still waiting on relays, on the
  /// [AuthHandler] or on a signer: none sends a request afterwards. This
  /// instance stays usable.
  void abortPending() {
    _aborts++;
    _blossomImpl.abortPending();
  }

  /// Ends the operations in flight, as [abortPending] does, and closes the
  /// HTTP client this instance made. A client given to the constructor stays
  /// open: it is the caller's to close. This instance is unusable afterwards.
  void close() {
    abortPending();
    _ownedClient?.close();
  }

  /// An operation makes its abort when it starts, and checks it after it
  /// waited on something other than a request, such as a signer.
  OperationAbort _abortFor(Future<void>? trigger) =>
      OperationAbort(() => _aborts, trigger);

  /// The four read operations authorise the same way: a `get` event naming the
  /// blob, and anonymous unless the caller asked otherwise. With [anyBlob] the
  /// event names no blob, and the reads that follow use it again.
  ///
  /// They start with [serverUrls], else with [pubkeyToFetchUserServerList]'s
  /// list. Given both, that list is read only once none of [serverUrls] served
  /// the blob, or right away when [serverUrls] names no server. Unlike a
  /// write, a read is about somebody else's blob as often as not, so it never
  /// guesses whose list to read.
  Future<BlossomAuthPlan> _readAuthPlan({
    required AuthPolicy? auth,
    required String sha256,
    required bool anyBlob,
    required List<String>? serverUrls,
    required String? pubkeyToFetchUserServerList,
    required OperationAbort abort,
  }) {
    final owner = pubkeyToFetchUserServerList;
    final tried = <BlossomServerUrl>{};
    var listRead = false;
    return _auth.plan(
      auth: auth,
      authorisesByDefault: false,
      operation: "get",
      buildEvent: (pubkey, servers) => _auth.event(
        content: "get",
        pubkey: pubkey,
        type: "get",
        blobSha256: anyBlob ? null : sha256,
        servers: servers,
      ),
      keepsSignature: anyBlob,
      resolveServers: () async {
        final given = _distinctServers(serverUrls ?? const [], tried);
        if (given.isNotEmpty) return given;
        if (owner == null) throw const BlossomNoServerListException();
        listRead = true;
        return _distinctServers(await _userServerList(owner), tried);
      },
      resolveNextServers: serverUrls == null || owner == null
          ? null
          : () async => listRead
                ? const []
                : _distinctServers(await _serverListOf(owner) ?? [], tried),
      abort: abort,
    );
  }

  /// Runs [read] on the servers [plan] starts with, then on its next ones if
  /// none of the first served the blob. An authorization names the servers it
  /// is for, so the next ones get one of their own: under
  /// [AuthPolicy.require], that is a second signature.
  Future<T> _read<T>(
    BlossomAuthPlan plan,
    OperationAbort abort,
    Future<T> Function(
      BlossomAuthorization authorization,
      List<BlossomServerUrl> servers,
    )
    read,
  ) async {
    try {
      return await read(plan.authorization, plan.servers);
    } on BlossomRequestException catch (first) {
      final nextServers = plan.nextServers;
      if (nextServers == null) rethrow;
      final servers = await nextServers();
      abort.throwIfAborted();
      if (servers.isEmpty) rethrow;
      final authorization = await plan.authorize(plan.buildEvent, servers);
      abort.throwIfAborted();
      try {
        return await read(authorization, servers);
      } on BlossomRequestException catch (next) {
        throw BlossomRequestException(first.operation, {
          ...first.errors,
          ...next.errors,
        });
      }
    }
  }

  /// Runs [read] for the blob [sha256], with the authorization and on the
  /// servers [_readAuthPlan] resolves, moving on to its next ones as [_read]
  /// does.
  Future<T> _readBlob<T>({
    required String sha256,
    required AuthPolicy? auth,
    required bool authForAnyBlob,
    required List<String>? serverUrls,
    required String? pubkeyToFetchUserServerList,
    required Future<void>? abortTrigger,
    required Future<T> Function(
      String sha256,
      BlossomAuthorization authorization,
      List<BlossomServerUrl> servers,
    )
    read,
  }) async {
    final hash = _hex(sha256, 'sha256');
    final abort = _abortFor(abortTrigger);
    final plan = await _readAuthPlan(
      auth: auth,
      sha256: hash,
      anyBlob: authForAnyBlob,
      serverUrls: serverUrls,
      pubkeyToFetchUserServerList: pubkeyToFetchUserServerList,
      abort: abort,
    );
    return _read(
      plan,
      abort,
      (authorization, servers) => read(hash, authorization, servers),
    );
  }

  /// An event authorising a [type] write of the blob [sha256], such as an
  /// `upload` or a `media` one, which the servers keep for [pinFor]
  BlossomAuthEventBuilder _writeEvent(
    String type,
    String sha256, [
    List<String> pinFor = const [],
  ]) =>
      (pubkey, servers) => _auth.event(
        content: type,
        pubkey: pubkey,
        type: type,
        blobSha256: sha256,
        pinFor: pinFor,
        servers: servers,
      );

  /// Uploads, and the checks before them, authorise the same way: an `upload`
  /// event naming the blob, or a `media` one for [BUD-05].
  Future<BlossomAuthPlan> _uploadAuthPlan({
    required AuthPolicy? auth,
    required String sha256,
    required bool media,
    required List<String> pinFor,
    required List<String>? serverUrls,
    required String? pubkeyToFetchUserServerList,
    required OperationAbort abort,
  }) {
    final authType = media ? "media" : "upload";
    return _auth.plan(
      auth: auth,
      authorisesByDefault: true,
      operation: authType,
      buildEvent: _writeEvent(authType, sha256, pinFor),
      resolveServers: () => _resolveWriteServers(
        serverUrls: serverUrls,
        explicitPubkey: pubkeyToFetchUserServerList,
        listOwner: auth?.signer?.publicKey,
      ),
      abort: abort,
    );
  }

  /// What the mirrors of a [media] upload go out with: a mirror wants an
  /// `upload` event naming the hash the server answered with [BUD-11], which
  /// the `media` event the upload signed is not.
  BlossomMirrorAuthorization? _mirrorAuthorization(
    BlossomAuthPlan plan, {
    required bool media,
    required List<String> pinFor,
  }) => media
      ? (sha256) =>
            plan.authorize(_writeEvent("upload", sha256, pinFor), plan.servers)
      : null;

  /// The servers a write talks to, each once: an explicit list, else an
  /// explicit pubkey's kind 10063 list, else the identity the policy names,
  /// else the logged-in account's.
  ///
  /// That last fallback applies even under [AuthPolicy.never]. Reading a
  /// public kind 10063 from relays tells the blossom servers nothing, and
  /// never() is a statement about the `Authorization` header, not about which
  /// nostr list may be read.
  Future<List<BlossomServerUrl>> _resolveWriteServers({
    required List<String>? serverUrls,
    required String? explicitPubkey,
    required String? listOwner,
  }) async {
    if (serverUrls != null) return _givenServers(serverUrls);

    final owner =
        explicitPubkey ?? listOwner ?? _accounts?.getLoggedAccount()?.publicKey;
    if (owner == null) throw const BlossomNoServerListException();
    return _userServerList(owner);
  }

  /// [pubkey]'s server list as [getUserServerList] reads it, null without one
  Future<List<String>?> _serverListOf(String pubkey) async =>
      await _getUserServerList?.call(pubkey);

  /// [pubkey]'s servers, normalized and each once, or a
  /// [BlossomNoServerListException] when it has none
  Future<List<BlossomServerUrl>> _userServerList(String pubkey) async {
    final servers = _distinctServers(await _serverListOf(pubkey) ?? []);
    if (servers.isEmpty) throw BlossomNoServerListException(pubkey);
    return servers;
  }

  /// Asks each server whether it would accept this upload, before any byte of
  /// the blob is sent [BUD-06]. Servers and authorization resolve as in
  /// [uploadBlob], so the answer is about the identity the upload will use.
  ///
  /// Only a hint: BUD-06 is optional, so a server without it answers something
  /// like 404, and an accepted check does not promise the upload. A server
  /// that wants the upload paid answers 402 [BUD-07], and one that would not
  /// keep the blob for one of [pinFor] answers 403 [BUD Blob pinning].
  Future<List<BlobUploadCheck>> checkUpload({
    required String sha256,
    required int contentLength,
    String? contentType,
    List<String>? serverUrls,
    bool serverMediaOptimisation = false,
    AuthPolicy? auth,
    String? pubkeyToFetchUserServerList,
    List<String>? pinFor,
    Future<void>? abortTrigger,
  }) async {
    final hash = _hex(sha256, 'sha256');
    final plan = await _uploadAuthPlan(
      auth: auth,
      sha256: hash,
      media: serverMediaOptimisation,
      pinFor: _pubkeys(pinFor),
      serverUrls: serverUrls,
      pubkeyToFetchUserServerList: pubkeyToFetchUserServerList,
      abort: _abortFor(abortTrigger),
    );

    return _blossomImpl.checkUpload(
      sha256: hash,
      contentLength: contentLength,
      serverUrls: plan.servers,
      authorization: plan.authorization,
      contentType: contentType,
      serverMediaOptimisation: serverMediaOptimisation,
      abortTrigger: abortTrigger,
    );
  }

  /// Uploads [data] with [strategy]. The [BlobUpload] says how each server
  /// answered once it is [BlobUpload.done], and where it stands meanwhile.
  ///
  /// Without [serverUrls], it goes to the server list (kind 10063) of
  /// [pubkeyToFetchUserServerList], else of the identity [auth] names, else
  /// of the logged-in account. [BlobUpload.done] fails with a
  /// [BlossomNoServerListException] when there is no server to send it to.
  ///
  /// A server that takes `PUT /<sha256>` is sent the blob there [BUD-13], and
  /// any other on `PUT /upload` [BUD-02]. With [serverMediaOptimisation] the
  /// server optimises the media [BUD-05], and answers with another blob,
  /// whose hash is not that of [data].
  ///
  /// A blob of 1 MiB or more is first described to a server that says it
  /// answers `HEAD /upload` [BUD-06]. One that would refuse it is not sent
  /// it, and one that wants an authorization or a payment gets it with the
  /// blob, which then goes out once.
  ///
  /// With [UploadStrategy.mirrorAfterSuccess], a server that could not
  /// mirror the blob is sent it instead, unless it refused who asks or the
  /// blob itself. After a [serverMediaOptimisation] upload there is nothing
  /// to send: the optimised blob is the server's.
  ///
  /// A server succeeded only when it answered with the blob it holds, which
  /// must be [data] unless [serverMediaOptimisation] made another. Check
  /// [BlobUploadResult.success]: a server that failed is a result, not an
  /// error, even when they all did.
  ///
  /// [precomputedSha256] is the hex sha256 of [data], which is then not
  /// hashed here, and the upload has no [UploadPhase.hashing] phase. A
  /// server refuses an upload whose hash is wrong.
  ///
  /// [auth] says which identity the upload may be attributed to, see
  /// [AuthPolicy]. Without it the upload authorises as the logged-in account
  /// on the servers an [AuthHandler] agrees to, or as a throwaway key when
  /// there is no handler or no account. A blob uploaded as a throwaway key
  /// belongs to nobody: a server that deletes a blob for its uploader alone
  /// will not delete that one, so name the account to keep that right.
  ///
  /// [pinFor] names the pubkeys the servers keep the blob for, each in a `p`
  /// tag of the authorization [BUD Blob pinning], such as the user whose
  /// inbox servers the blob is sent to [BUD Inbox servers]. A server keeps it
  /// for them and not for who signs the upload, and one that refuses one of
  /// them answers 403. Without [pinFor], or with an empty one, it keeps the
  /// blob for who signs the upload. A server that knows nothing of pins
  /// ignores the tags.
  ///
  /// [BlobUpload.done] fails with a [BlossomAuthUnavailableException],
  /// before anything is sent, if [auth] requires an identity that cannot
  /// sign or no server may see.
  BlobUpload uploadBlob({
    required Uint8List data,
    List<String>? serverUrls,
    String? contentType,
    UploadStrategy strategy = UploadStrategy.mirrorAfterSuccess,
    bool serverMediaOptimisation = false,
    AuthPolicy? auth,
    String? pubkeyToFetchUserServerList,
    String? precomputedSha256,
    List<String>? pinFor,
    Future<void>? abortTrigger,
  }) => _upload(
    hash: () async* {
      yield FileHashProgress(processedBytes: 0, totalBytes: data.length);
      yield FileHashProgress(
        processedBytes: data.length,
        totalBytes: data.length,
        isComplete: true,
        hash: await _blossomImpl.computeHash(data),
      );
    },
    upload: (plan, hash, mirrorAuthorization, abortTrigger) =>
        _blossomImpl.uploadBlob(
          sha256: hash,
          dataStreamFactory: () => Stream.value(data),
          contentLength: data.length,
          serverUrls: plan.servers,
          authorization: plan.authorization,
          contentType: contentType,
          strategy: strategy,
          serverMediaOptimisation: serverMediaOptimisation,
          mirrorAuthorization: mirrorAuthorization,
          abortTrigger: abortTrigger,
        ),
    serverUrls: serverUrls,
    strategy: strategy,
    serverMediaOptimisation: serverMediaOptimisation,
    auth: auth,
    pubkeyToFetchUserServerList: pubkeyToFetchUserServerList,
    precomputedSha256: precomputedSha256,
    pinFor: pinFor,
    abortTrigger: abortTrigger,
  );

  /// Uploads the file at [filePath], read in chunks so a large file is never
  /// held whole in memory.
  ///
  /// Native platforms only (Windows, macOS, Linux, Android, iOS): a browser
  /// has no file paths, so there [BlobUpload.done] fails with an
  /// [UnsupportedError]. Upload the file the app picked with
  /// [uploadBlobFromStream] instead.
  ///
  /// [precomputedSha256] is the hex sha256 of the file, which skips the
  /// [UploadPhase.hashing] phase. The other parameters are those of
  /// [uploadBlob].
  BlobUpload uploadBlobFromFile({
    required String filePath,
    List<String>? serverUrls,
    String? contentType,
    UploadStrategy strategy = UploadStrategy.mirrorAfterSuccess,
    bool serverMediaOptimisation = false,
    AuthPolicy? auth,
    String? pubkeyToFetchUserServerList,
    String? precomputedSha256,
    List<String>? pinFor,
    Future<void>? abortTrigger,
  }) => _upload(
    hash: () => _blossomImpl.computeFileHash(filePath),
    upload: (plan, hash, mirrorAuthorization, abortTrigger) =>
        _blossomImpl.uploadBlobFromFile(
          sha256: hash,
          filePath: filePath,
          serverUrls: plan.servers,
          authorization: plan.authorization,
          contentType: contentType,
          strategy: strategy,
          serverMediaOptimisation: serverMediaOptimisation,
          mirrorAuthorization: mirrorAuthorization,
          abortTrigger: abortTrigger,
        ),
    serverUrls: serverUrls,
    strategy: strategy,
    serverMediaOptimisation: serverMediaOptimisation,
    auth: auth,
    pubkeyToFetchUserServerList: pubkeyToFetchUserServerList,
    precomputedSha256: precomputedSha256,
    pinFor: pinFor,
    abortTrigger: abortTrigger,
  );

  /// Uploads the [contentLength] bytes [openRead] reads, on every platform,
  /// without holding them in memory. It takes what a file picker gives, such
  /// as `PlatformFile.readAsByteStream` of `file_picker` or `XFile.openRead`.
  ///
  /// In a browser each chunk is handed to the browser as it is read, which
  /// keeps the blob out of the Dart heap, and the progress is what the
  /// browser says went out. That holds for the client this instance makes:
  /// an `httpClient` given to the constructor sends the body its own way.
  ///
  /// [openRead] must read the same bytes from the start on every call: it is
  /// called once to hash them, unless [precomputedSha256] is given, then once
  /// per server, and once more each time a server refuses the body it was
  /// sent for want of an authorization or of a payment, see [uploadBlob].
  /// Hashing fails with an [ArgumentError] when it reads another length than
  /// [contentLength].
  ///
  /// The other parameters are those of [uploadBlobFromFile].
  BlobUpload uploadBlobFromStream({
    required Stream<List<int>> Function() openRead,
    required int contentLength,
    List<String>? serverUrls,
    String? contentType,
    UploadStrategy strategy = UploadStrategy.mirrorAfterSuccess,
    bool serverMediaOptimisation = false,
    AuthPolicy? auth,
    String? pubkeyToFetchUserServerList,
    String? precomputedSha256,
    List<String>? pinFor,
    Future<void>? abortTrigger,
  }) => _upload(
    hash: () => _hashOf(openRead(), contentLength),
    upload: (plan, hash, mirrorAuthorization, abortTrigger) =>
        _blossomImpl.uploadBlob(
          sha256: hash,
          dataStreamFactory: openRead,
          contentLength: contentLength,
          serverUrls: plan.servers,
          authorization: plan.authorization,
          contentType: contentType,
          strategy: strategy,
          serverMediaOptimisation: serverMediaOptimisation,
          mirrorAuthorization: mirrorAuthorization,
          abortTrigger: abortTrigger,
        ),
    serverUrls: serverUrls,
    strategy: strategy,
    serverMediaOptimisation: serverMediaOptimisation,
    auth: auth,
    pubkeyToFetchUserServerList: pubkeyToFetchUserServerList,
    precomputedSha256: precomputedSha256,
    pinFor: pinFor,
    abortTrigger: abortTrigger,
  );

  /// Starts the upload [_uploadWithProgress] describes, which the
  /// [BlobUpload.abort] of what it answers ends as [abortTrigger] does.
  BlobUpload _upload({
    required Stream<FileHashProgress> Function() hash,
    required _UploadStart upload,
    required List<String>? serverUrls,
    required UploadStrategy strategy,
    required bool serverMediaOptimisation,
    required AuthPolicy? auth,
    required String? pubkeyToFetchUserServerList,
    required String? precomputedSha256,
    required List<String>? pinFor,
    required Future<void>? abortTrigger,
  }) {
    final aborted = Completer<void>();
    void abort() {
      if (!aborted.isCompleted) aborted.complete();
    }

    if (abortTrigger != null) {
      unawaited(
        abortTrigger.then((_) => abort(), onError: (Object _) => abort()),
      );
    }
    return BlobUpload(
      _uploadWithProgress(
        hash: hash,
        upload: upload,
        serverUrls: serverUrls,
        strategy: strategy,
        serverMediaOptimisation: serverMediaOptimisation,
        auth: auth,
        pubkeyToFetchUserServerList: pubkeyToFetchUserServerList,
        precomputedSha256: precomputedSha256,
        pinFor: pinFor,
        abortTrigger: aborted.future,
      ),
      onAbort: abort,
    );
  }

  /// Hashes with [hash] unless [precomputedSha256] is given, then runs
  /// [upload] on the servers and authorization the hash resolves, the hashing
  /// taking the first share of the progress.
  Stream<BlobUploadProgress> _uploadWithProgress({
    required Stream<FileHashProgress> Function() hash,
    required _UploadStart upload,
    required List<String>? serverUrls,
    required UploadStrategy strategy,
    required bool serverMediaOptimisation,
    required AuthPolicy? auth,
    required String? pubkeyToFetchUserServerList,
    required String? precomputedSha256,
    required List<String>? pinFor,
    required Future<void> abortTrigger,
  }) async* {
    final abort = _abortFor(abortTrigger);
    final pinned = _pubkeys(pinFor);
    String? blobHash = precomputedSha256 == null
        ? null
        : _hex(precomputedSha256, 'sha256');
    final hashes = blobHash == null;

    if (hashes) {
      // the servers are not resolved yet, so assume the mirrors take place:
      // progress may then skip ahead, but never back
      final phases = [
        UploadPhase.hashing,
        UploadPhase.uploading,
        if (strategy == UploadStrategy.mirrorAfterSuccess &&
            (serverUrls == null || _distinctServers(serverUrls).length > 1))
          UploadPhase.mirroring,
      ];
      await for (final hashProgress in hash()) {
        abort.throwIfAborted();
        yield BlobUploadProgress(
          sentBytes: hashProgress.processedBytes,
          totalBytes: hashProgress.totalBytes,
          completedUploads: const [],
          phase: UploadPhase.hashing,
          phases: phases,
          progressPhase: hashProgress.progress,
        );

        if (hashProgress.isComplete && hashProgress.hash != null) {
          blobHash = hashProgress.hash;
        }
      }

      if (blobHash == null) {
        throw StateError('hashing ended without giving the hash');
      }
    }
    abort.throwIfAborted();

    final plan = await _uploadAuthPlan(
      auth: auth,
      sha256: blobHash,
      media: serverMediaOptimisation,
      pinFor: pinned,
      serverUrls: serverUrls,
      pubkeyToFetchUserServerList: pubkeyToFetchUserServerList,
      abort: abort,
    );

    final uploading = upload(
      plan,
      blobHash,
      _mirrorAuthorization(
        plan,
        media: serverMediaOptimisation,
        pinFor: pinned,
      ),
      abortTrigger,
    );
    yield* hashes
        ? uploading.map(
            (progress) =>
                progress.withPhases([UploadPhase.hashing, ...progress.phases]),
          )
        : uploading;
  }

  /// Asks each of [targetServerUrls] to fetch the blob [blossomUrl] names
  /// instead of being sent it, and says how each one answered.
  ///
  /// [blossomUrl] is the url of the blob on a server that has it, such as
  /// `https://cdn.example.com/<sha256>.pdf`. A server that takes
  /// `POST /<sha256>` is asked there [BUD-13], and any other on
  /// `PUT /mirror` [BUD-04].
  ///
  /// [auth] says which identity the mirror may be attributed to, see
  /// [AuthPolicy]. Without it the mirror authorises as the logged-in account
  /// on the servers an [AuthHandler] agrees to, or as a throwaway key when
  /// there is no handler or no account.
  ///
  /// [pinFor] names the pubkeys the servers keep the blob for, as in
  /// [uploadBlob].
  ///
  /// Throws a [FormatException] if [blossomUrl] names no sha256, and a
  /// [BlossomNoServerListException] if [targetServerUrls] names no server
  /// [BlossomServerUrl.tryParse] accepts.
  Future<List<BlobUploadResult>> mirrorToServers({
    required Uri blossomUrl,
    required List<String> targetServerUrls,
    AuthPolicy? auth,
    List<String>? pinFor,
    Future<void>? abortTrigger,
  }) async {
    final sha256Match = sha256MatchIn(blossomUrl.toString());
    if (sha256Match == null) {
      throw FormatException('No sha256 in the blob url', blossomUrl.toString());
    }

    final hash = sha256Match.group(1)!.toLowerCase();

    final plan = await _auth.plan(
      auth: auth,
      authorisesByDefault: true,
      operation: "upload",
      buildEvent: _writeEvent("upload", hash, _pubkeys(pinFor)),
      resolveServers: () async => _givenServers(targetServerUrls),
      abort: _abortFor(abortTrigger),
    );

    return Future.wait(
      plan.servers.map(
        (serverUrl) => _blossomImpl.mirrorToServer(
          fileUrl: blossomUrl.toString(),
          serverUrl: serverUrl,
          sha256: hash,
          authorization: plan.authorization,
          abortTrigger: abortTrigger,
        ),
      ),
    );
  }

  /// Gets the blob from the first server that serves it, or throws a
  /// [BlossomRequestException] when none did. A server whose bytes do not
  /// hash to [sha256] fails with a [BlossomHashMismatchException], so the
  /// blob is always [BlobResponse.verified].
  ///
  /// When a server is cut, the next of [serverUrls], or of the server list
  /// being read, goes on from there. If the bytes of several servers do not
  /// make the blob, the last of them is asked for the whole of it, since
  /// nothing says which part is wrong.
  ///
  /// [serverUrls] are tried first. [pubkeyToFetchUserServerList]'s server
  /// list (kind 10063) is read when [serverUrls] names no server, or once none
  /// of them served the blob. Throws [BlossomNoServerListException] when there
  /// is no server to try.
  ///
  /// The blob is held in memory, so give [maxBytes] when the servers are not
  /// ones to trust with it: a server that serves more bytes than that, or
  /// says it will, fails with a [BlossomBlobTooLargeException] and is moved
  /// on from like any other.
  ///
  /// [auth] says which identity the download may be attributed to, see
  /// [AuthPolicy]. Without it the download stays anonymous.
  ///
  /// With [authForAnyBlob], the authorization names no blob [BUD-11], so its
  /// servers take it for any blob they serve that identity, and it is kept:
  /// until it expires, the reads that ask for the same as the same identity
  /// on the same servers send it again rather than sign another. Reading one
  /// blob after the other from a server that serves them to their recipient
  /// alone, such as an inbox server [BUD Inbox servers], then costs one
  /// signature, where a remote signer would prompt for each blob.
  Future<BlobResponse> getBlob({
    required String sha256,
    AuthPolicy? auth,
    bool authForAnyBlob = false,
    List<String>? serverUrls,
    String? pubkeyToFetchUserServerList,
    int? maxBytes,
    Future<void>? abortTrigger,
  }) => _readBlob(
    sha256: sha256,
    auth: auth,
    authForAnyBlob: authForAnyBlob,
    serverUrls: serverUrls,
    pubkeyToFetchUserServerList: pubkeyToFetchUserServerList,
    abortTrigger: abortTrigger,
    read: (hash, authorization, servers) => _blossomImpl.getBlob(
      sha256: hash,
      authorization: authorization,
      serverUrls: servers,
      maxBytes: maxBytes,
      abortTrigger: abortTrigger,
    ),
  );

  /// Downloads the blob to [outputPath] without holding it in memory. In a
  /// browser it opens the download dialog, [outputPath] naming the file.
  ///
  /// Servers resolve as in [getBlob], and a server that is cut, or whose
  /// bytes do not hash to [sha256], is moved on from as there: nothing
  /// is saved before the bytes proved to be the blob. A file that cannot be
  /// written fails with its own error, and no other server is tried.
  ///
  /// [maxBytes] is that of [getBlob], for the disk this time.
  ///
  /// [auth] says which identity the download may be attributed to, see
  /// [AuthPolicy]. Without it the download stays anonymous. [authForAnyBlob]
  /// is that of [getBlob].
  Future<void> downloadBlobToFile({
    required String sha256,
    required String outputPath,
    AuthPolicy? auth,
    bool authForAnyBlob = false,
    List<String>? serverUrls,
    String? pubkeyToFetchUserServerList,
    int? maxBytes,
    Future<void>? abortTrigger,
  }) => _readBlob(
    sha256: sha256,
    auth: auth,
    authForAnyBlob: authForAnyBlob,
    serverUrls: serverUrls,
    pubkeyToFetchUserServerList: pubkeyToFetchUserServerList,
    abortTrigger: abortTrigger,
    read: (hash, authorization, servers) => _blossomImpl.downloadBlobToFile(
      sha256: hash,
      outputPath: outputPath,
      authorization: authorization,
      serverUrls: servers,
      maxBytes: maxBytes,
      abortTrigger: abortTrigger,
    ),
  );

  /// The url of the blob on the first server that has it, such as
  /// `https://cdn.example.com/<sha256>`, without downloading it, or a
  /// [BlossomRequestException] when none has it. A video player that takes a
  /// url can be given it.
  ///
  /// Servers resolve as in [getBlob].
  ///
  /// [auth] says which identity the check may be attributed to, see
  /// [AuthPolicy]. Without it the check stays anonymous. [authForAnyBlob] is
  /// that of [getBlob].
  Future<String> checkBlob({
    required String sha256,
    AuthPolicy? auth,
    bool authForAnyBlob = false,
    List<String>? serverUrls,
    String? pubkeyToFetchUserServerList,
    Future<void>? abortTrigger,
  }) => _readBlob(
    sha256: sha256,
    auth: auth,
    authForAnyBlob: authForAnyBlob,
    serverUrls: serverUrls,
    pubkeyToFetchUserServerList: pubkeyToFetchUserServerList,
    abortTrigger: abortTrigger,
    read: (hash, authorization, servers) => _blossomImpl.checkBlob(
      sha256: hash,
      authorization: authorization,
      serverUrls: servers,
      abortTrigger: abortTrigger,
    ),
  );

  /// Streams the blob in the chunks the server sends, read as the caller
  /// reads them, so a large file such as a video is never held whole in
  /// memory.
  ///
  /// Servers resolve as in [getBlob]. When the one that sends the blob is
  /// cut, the next of [serverUrls], or of the server list being read, goes on
  /// from there, and [BlobStream.data] ends with the error of the cut when
  /// none does.
  ///
  /// [resumeFrom] goes on with a download that was cut: it reads the start of
  /// the blob the caller kept, such as the `openRead` of a partial file, and
  /// [BlobStream.data] is what comes after it, to append there. It is read
  /// before a server is asked, once more for the server list that follows
  /// [serverUrls], and an error it gives fails the call. Any server that has
  /// the blob can go on. One that does not send a part of a blob [BUD-01]
  /// sends it whole, and its start is dropped.
  ///
  /// [BlobStream.data] ends with a [BlossomHashMismatchException] when the
  /// bytes, those of [resumeFrom] included, do not hash to [sha256]: by then
  /// they were handed over, so no other server is tried. Drop what was kept
  /// too, since nothing says which part is wrong. Read with [getBlob] or
  /// [downloadBlobToFile] for bytes that are checked first.
  ///
  /// With [maxBytes], a server that says it will serve more is moved on
  /// from, and [BlobStream.data] ends with a [BlossomBlobTooLargeException]
  /// once one that did not say so serves more.
  ///
  /// The [BlobStream] holds its connection until [BlobStream.data] was read
  /// to the end, its subscription was cancelled or [abortTrigger] completed,
  /// so do not leave one unread: let go of it with
  /// `data.listen(null).cancel()`.
  ///
  /// [auth] says which identity the download may be attributed to, see
  /// [AuthPolicy]. Without it the download stays anonymous. [authForAnyBlob]
  /// is that of [getBlob].
  Future<BlobStream> getBlobStream({
    required String sha256,
    AuthPolicy? auth,
    bool authForAnyBlob = false,
    List<String>? serverUrls,
    String? pubkeyToFetchUserServerList,
    Stream<List<int>> Function()? resumeFrom,
    int? maxBytes,
    Future<void>? abortTrigger,
  }) => _readBlob(
    sha256: sha256,
    auth: auth,
    authForAnyBlob: authForAnyBlob,
    serverUrls: serverUrls,
    pubkeyToFetchUserServerList: pubkeyToFetchUserServerList,
    abortTrigger: abortTrigger,
    read: (hash, authorization, servers) => _blossomImpl.getBlobStream(
      sha256: hash,
      authorization: authorization,
      serverUrls: servers,
      resumeFrom: resumeFrom,
      maxBytes: maxBytes,
      abortTrigger: abortTrigger,
    ),
  );

  /// Lists the blobs [pubkey] uploaded, as the first server that answers
  /// knows them [BUD-12]. The endpoint is optional and unrecommended, so many
  /// servers do not have it.
  ///
  /// A page holds at most [limit] blobs, the latest upload first. For the
  /// next page, give its [BlobListPage.nextCursor] as [cursor] and its
  /// [BlobListPage.serverUrl] as [serverUrls], since another server would
  /// not know the blob the cursor names. A server that knows nothing of
  /// pages sends its whole list each time: the page is cut out of it, so
  /// the pages still come to an end. [since] and [until] narrow the upload
  /// dates, where the server supports them.
  ///
  /// Without [serverUrls], it asks the servers of [pubkey]'s list (kind
  /// 10063), and throws a [BlossomNoServerListException] when there is none.
  ///
  /// [auth] says which identity the listing may be attributed to, see
  /// [AuthPolicy]. Without it the listing authorises as the logged-in account
  /// on the servers an [AuthHandler] agrees to, since a server rarely lists a
  /// pubkey's blobs to a stranger, or as a throwaway key when there is no
  /// handler or no account.
  Future<BlobListPage> listBlobs({
    required String pubkey,
    List<String>? serverUrls,
    AuthPolicy? auth,
    String? cursor,
    int? limit,
    DateTime? since,
    DateTime? until,
    Future<void>? abortTrigger,
  }) async {
    final uploader = _hex(pubkey, 'pubkey');
    final plan = await _auth.plan(
      auth: auth,
      authorisesByDefault: true,
      operation: "list",
      buildEvent: (owner, servers) => _auth.event(
        content: "List Blobs",
        pubkey: owner,
        type: "list",
        servers: servers,
      ),
      resolveServers: () async => serverUrls == null
          ? await _userServerList(uploader)
          : _givenServers(serverUrls),
      abort: _abortFor(abortTrigger),
    );

    return _blossomImpl.listBlobs(
      pubkey: uploader,
      cursor: cursor,
      limit: limit,
      since: since,
      until: until,
      serverUrls: plan.servers,
      authorization: plan.authorization,
      abortTrigger: abortTrigger,
    );
  }

  /// Deletes the blob from every server, and says how each one answered.
  ///
  /// Servers resolve as in [uploadBlob].
  ///
  /// [auth] says which identity the deletion may be attributed to, see
  /// [AuthPolicy]. Without it the deletion authorises as the logged-in
  /// account on the servers an [AuthHandler] agrees to. A server deletes a
  /// blob for whoever uploaded it, so a throwaway key never stands in here:
  /// with no handler or no account, name the uploader with [auth].
  ///
  /// Throws [BlossomAuthUnavailableException], before anything is sent, when
  /// there is nobody to delete as, or no server may see who it is.
  Future<List<BlobDeleteResult>> deleteBlob({
    required String sha256,
    List<String>? serverUrls,
    AuthPolicy? auth,
    String? pubkeyToFetchUserServerList,
    Future<void>? abortTrigger,
  }) async {
    final hash = _hex(sha256, 'sha256');
    if (auth == null && _auth.defaultAccount() == null) {
      throw BlossomAuthUnavailableException(null, "delete");
    }
    final plan = await _auth.plan(
      auth: auth,
      authorisesByDefault: true,
      operation: "delete",
      buildEvent: (pubkey, servers) => _auth.event(
        content: "delete",
        pubkey: pubkey,
        type: "delete",
        blobSha256: hash,
        servers: servers,
      ),
      resolveServers: () => _resolveWriteServers(
        serverUrls: serverUrls,
        explicitPubkey: pubkeyToFetchUserServerList,
        listOwner: auth?.signer?.publicKey,
      ),
      abort: _abortFor(abortTrigger),
    );

    return _blossomImpl.deleteBlob(
      sha256: hash,
      authorization: plan.authorization,
      serverUrls: plan.servers,
      abortTrigger: abortTrigger,
    );
  }

  /// Downloads [url] as it is, without Blossom. Nothing checks what it
  /// serves, so the answer is not [BlobResponse.verified].
  ///
  /// With [maxBytes], it throws a [BlossomBlobTooLargeException] when [url]
  /// serves more bytes than that, or says it will.
  Future<BlobResponse> directDownload({
    required Uri url,
    int? maxBytes,
    Future<void>? abortTrigger,
  }) {
    return _blossomImpl.directDownload(
      url: url,
      maxBytes: maxBytes,
      abortTrigger: abortTrigger,
    );
  }

  /// Downloads [url] to [outputPath] as it is, without Blossom. [maxBytes]
  /// is that of [directDownload].
  Future<void> directDownloadToFile({
    required Uri url,
    required String outputPath,
    int? maxBytes,
    Future<void>? abortTrigger,
  }) {
    return _blossomImpl.directDownloadToFile(
      url: url,
      outputPath: outputPath,
      maxBytes: maxBytes,
      abortTrigger: abortTrigger,
    );
  }

  /// Asks [url] as it is whether it can be read, without Blossom and without
  /// downloading it. Throws an [HttpRequestException] when it refused.
  Future<void> directCheck({required Uri url, Future<void>? abortTrigger}) =>
      _blossomImpl.directCheck(url: url, abortTrigger: abortTrigger);

  /// Reports the blob [sha256] to [serverUrl] [BUD-09].
  ///
  /// [reportType] is a NIP-56 report type such as `malware`, [reportMsg]
  /// what the server's operator reads, and [eventId] the event the blob was
  /// seen in, when there is one.
  ///
  /// [auth] says which identity signs the report, see [AuthPolicy]. The
  /// endpoint takes a signed event as its body, so there is nothing to
  /// withhold: [AuthPolicy.never] signs with a throwaway key, which is what an
  /// anonymous report is. Without [auth] the logged-in account signs if an
  /// [AuthHandler] agrees to [serverUrl], or a throwaway key when there is no
  /// handler or no account.
  ///
  /// Throws [BlossomAuthUnavailableException] if [auth] requires an identity
  /// that cannot sign, or the [AuthHandler] keeps a named one from [serverUrl].
  /// Throws a [FormatException], before anything is signed, if [serverUrl] is
  /// not a Blossom server url, and an [HttpRequestException] if the server
  /// refused the report.
  Future<void> report({
    required String sha256,
    required String reportType,
    required String reportMsg,
    required String serverUrl,
    String? eventId,
    AuthPolicy? auth,
    Future<void>? abortTrigger,
  }) async {
    final hash = _hex(sha256, 'sha256');
    final server = BlossomServerUrl.parse(serverUrl);
    final abort = _abortFor(abortTrigger);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    final NostrSigner signer;
    switch (auth) {
      case null:
        final account = _auth.defaultAccount();
        if (account == null) {
          signer = _auth.throwawaySigner();
        } else if (await _auth.consent(server, account.publicKey)) {
          signer = account;
        } else {
          throw BlossomAuthUnavailableException(account.publicKey, "report");
        }

      case AuthPolicyNever():
        signer = _auth.throwawaySigner();

      case AuthPolicyRequire(signer: final account):
        if (!account.canSign ||
            !await _auth.consent(server, account.publicKey)) {
          throw BlossomAuthUnavailableException(account.publicKey, "report");
        }
        signer = account;

      case AuthPolicyAllow(signer: final account):
        // allow never promised a signature, so an account that cannot give one
        // reports anonymously rather than as whoever happens to be logged in
        signer =
            account.canSign && await _auth.consent(server, account.publicKey)
            ? account
            : _auth.throwawaySigner();
    }

    final Nip01Event reportEvent = Nip01Event(
      content: reportMsg,
      pubkey: signer.publicKey,
      kind: kReport,
      createdAt: now,
      tags: [
        ["x", hash, reportType.toLowerCase()],
        if (eventId != null) ["e", eventId, reportType.toLowerCase()],
        ["server", server],
      ],
    );

    final signedReport = await signer.sign(reportEvent);
    abort.throwIfAborted();

    return _blossomImpl.report(
      sha256: hash,
      reportEvent: signedReport,
      serverUrl: server,
      abortTrigger: abortTrigger,
    );
  }
}
