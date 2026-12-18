import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:http/http.dart' as http;

import '../../../data_layer/io/file_io_platform.dart';
import '../../../data_layer/repositories/blossom/http_blossom_repository.dart';
import '../../entities/blob_upload_progress.dart';
import '../../entities/blossom_authorization.dart';
import '../../entities/blossom_blobs.dart';
import '../../entities/blossom_hash_mismatch_exception.dart';
import '../../entities/blossom_payment.dart';
import '../../entities/blossom_request_exception.dart';
import '../../entities/blossom_strategies.dart';
import '../../entities/file_hash_progress.dart';
import '../../entities/operation_abort.dart';
import '../../repositories/blossom_repository.dart';
import 'blossom_exceptions.dart';

/// The servers in [pubkey]'s Blossom server list (kind 10063, BUD-03), or
/// null when they have none.
typedef BlossomServerListResolver =
    Future<List<String>?> Function(String pubkey);

/// Builds the kind 24242 event an operation authorises itself with as
/// [pubkey], on [servers] alone.
typedef _AuthEventBuilder =
    Nip01Event Function(String pubkey, List<BlossomServerUrl> servers);

/// Authorises [buildEvent] on [servers] as the identity of a plan.
typedef _Authorize =
    Future<BlossomAuthorization> Function(
      _AuthEventBuilder buildEvent,
      List<BlossomServerUrl> servers,
    );

/// [servers] less those an [AuthHandler] keeps an upfront authorization from
typedef _ServerFilter =
    Future<List<BlossomServerUrl>> Function(List<BlossomServerUrl> servers);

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

/// What one blossom operation does about its authorization, and the servers
/// it may talk to.
class _BlossomAuthPlan {
  /// what [servers] are sent, scoped to them
  final BlossomAuthorization authorization;

  /// the resolved servers, less those an [AuthHandler] kept an upfront
  /// authorization from
  final List<BlossomServerUrl> servers;

  /// the servers to try once none of [servers] served the operation, resolved
  /// only then and filtered the same way, null when there are none
  final Future<List<BlossomServerUrl>> Function()? nextServers;

  /// the event [authorization] carries
  final _AuthEventBuilder buildEvent;

  /// the same identity authorising another event, or other servers, without
  /// asking the [AuthHandler] again
  final _Authorize authorize;

  const _BlossomAuthPlan(
    this.authorization,
    this.servers,
    this.buildEvent,
    this.authorize, {
    this.nextServers,
  });
}

/// Every Blossom operation, on the servers the caller names or on a user's
/// server list (kind 10063). `Files` wraps it in a simpler API that takes
/// urls.
///
/// Every operation takes an `abortTrigger`. Once it completes, with a value
/// or an error, that operation ends with a `RequestAbortedException` (from
/// `package:http`) as [abortPending] would end it, and the others go on.
class Blossom {
  /// kind of the authorization events [BUD-11]
  static const kBlossomAuthorization = 24242;

  /// kind of the reports [NIP-56]
  static const int kReport = 1984;

  /// kind of a user's server list [BUD-03]
  static const kBlossomUserServerList = 10063;

  /// Matches the sha256 in a blob url, which may end with a file extension
  /// [BUD-01], a query or a fragment
  static final sha256Regex = RegExp(r'/([a-fA-F0-9]{64})(?=[./?#]|$)');

  /// how long a signed kind 24242 event stays valid, unless the constructor
  /// says otherwise
  static const defaultAuthExpiration = Duration(minutes: 5);

  final BlossomServerListResolver? _getUserServerList;
  final BlossomRepository _blossomImpl;
  final AuthAccounts? _accounts;
  final LocalSignerFactory? _signerFactory;
  final AuthHandler? _authHandler;
  final Duration _authExpiration;

  /// the client this instance made, which [close] closes
  final http.Client? _ownedClient;

  /// [accounts] gives the logged-in account, [signerFactory] makes the
  /// throwaway keys, and [getUserServerList] reads a user's kind 10063 list.
  /// A read needs none of them: without [accounts] nobody is logged in, and
  /// without [getUserServerList] nobody has a list. An operation that signs
  /// with a throwaway key throws a [StateError] without [signerFactory].
  ///
  /// It talks to the servers over HTTP with [httpClient], or with a client of
  /// its own that [close] closes. [paymentHandler] pays a server that asks
  /// for it [BUD-07]: without one, such a server refused the request.
  /// [blossomRepository] replaces that HTTP layer, and can be given with
  /// neither.
  ///
  /// [authExpiration] is how long a signed kind 24242 event stays valid. An
  /// operation that outlives it signs a new one when a server refuses the
  /// expired one.
  factory Blossom({
    AuthAccounts? accounts,
    LocalSignerFactory? signerFactory,
    BlossomServerListResolver? getUserServerList,
    AuthHandler? authHandler,
    http.Client? httpClient,
    BlossomPaymentHandler? paymentHandler,
    BlossomRepository? blossomRepository,
    Duration authExpiration = defaultAuthExpiration,
  }) {
    if (blossomRepository != null &&
        (httpClient != null || paymentHandler != null)) {
      throw ArgumentError(
        'Blossom takes a blossomRepository, or an httpClient and a '
        'paymentHandler, not both',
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
       _signerFactory = signerFactory,
       _getUserServerList = getUserServerList,
       _authHandler = authHandler,
       _blossomImpl = blossomRepository,
       _ownedClient = ownedClient,
       _authExpiration = authExpiration;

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

  /// The kind 24242 event an operation authorises itself with. Built when it
  /// is needed rather than when the call is made, so an event signed after a
  /// refusal is not already ageing.
  ///
  /// It names the domain of each of [servers] in a `server` tag, so one that
  /// receives it cannot use it on a server the operation never meant
  /// [BUD-11].
  Nip01Event _blossomAuthEvent({
    required String content,
    required String pubkey,
    required String type,
    required List<BlossomServerUrl> servers,
    String? blobSha256,
  }) {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final domains = {for (final server in servers) Uri.parse(server).host};

    return Nip01Event(
      content: content,
      pubkey: pubkey,
      kind: kBlossomAuthorization,
      createdAt: now,
      tags: [
        ["t", type],
        if (blobSha256 != null) ["x", blobSha256],
        ["expiration", "${now + _authExpiration.inSeconds}"],
        for (final domain in domains) ["server", domain],
      ],
    );
  }

  /// The logged-in account when an [AuthHandler] may agree to revealing it.
  /// Without one, an operation that names nobody reveals nobody.
  NostrSigner? _defaultAccount() {
    final account = _accounts?.getLoggedAccount();
    return _authHandler != null && account != null && account.canSign
        ? account
        : null;
  }

  /// Whether [serverUrl] may see [pubkey]. A failing [AuthHandler] says no.
  Future<bool> _consent(String serverUrl, String pubkey) async {
    final handler = _authHandler;
    if (handler == null) return true;
    try {
      return await handler(serverUrl, pubkey);
    } catch (_) {
      return false;
    }
  }

  /// Turns the caller's intent into what the repository does about the
  /// `Authorization` header, and into the servers it may send it to.
  ///
  /// Without [auth], an operation that [authorisesByDefault] requires
  /// [_defaultAccount], or a throwaway key when there is none, and any other
  /// stays anonymous. [buildEvent] makes the kind 24242 event, because only the
  /// operation knows its `t` and `x` tags.
  ///
  /// [resolveNextServers] gives the servers to try once none of
  /// [resolveServers] served the operation. It is read then, or right away
  /// when the [AuthHandler] keeps every first server from the identity.
  ///
  /// Throws [BlossomAuthUnavailableException], before anything is sent, when
  /// [auth] requires an identity that cannot sign or that no server may see.
  Future<_BlossomAuthPlan> _planAuth({
    required AuthPolicy? auth,
    required bool authorisesByDefault,
    required String operation,
    required _AuthEventBuilder buildEvent,
    required Future<List<BlossomServerUrl>> Function() resolveServers,
    required OperationAbort abort,
    Future<List<BlossomServerUrl>> Function()? resolveNextServers,
  }) async {
    final fallback = authorisesByDefault ? _defaultAccount() : null;
    final throwaway = auth == null && authorisesByDefault && fallback == null;
    final policy =
        auth ??
        (authorisesByDefault
            ? AuthPolicy.require(fallback ?? _throwawaySigner())
            : const AuthPolicy.never());

    var resolveNext = resolveNextServers;
    _ServerFilter admit = (servers) async => servers;
    final List<BlossomServerUrl> servers;
    final _Authorize authorize;
    switch (policy) {
      case AuthPolicyNever():
        servers = await resolveServers();
        authorize = (_, _) async => const BlossomAuthorization.none();

      case AuthPolicyRequire(signer: final account):
        if (!account.canSign) {
          throw BlossomAuthUnavailableException(account.publicKey, operation);
        }
        if (!throwaway) {
          admit = (servers) => _serversAllowing(servers, account.publicKey);
        }
        var admitted = await admit(await resolveServers());
        final next = resolveNext;
        if (admitted.isEmpty && next != null) {
          admitted = await admit(await next());
          resolveNext = null;
        }
        if (admitted.isEmpty) {
          throw BlossomAuthUnavailableException(account.publicKey, operation);
        }
        servers = admitted;
        Future<Nip01Event> sign(
          _AuthEventBuilder build,
          List<BlossomServerUrl> scope,
        ) => account.sign(build(account.publicKey, scope));
        authorize = (build, scope) async => BlossomAuthorization.upfront(
          await sign(build, scope),
          renew: () => sign(build, scope),
        );

      case AuthPolicyAllow(signer: final account):
        servers = await resolveServers();
        // declining to sign is a decision about the operation, so the servers
        // tried next do not prompt again
        SignerRequestCancelledException? declined;
        Future<Nip01Event> sign(
          _AuthEventBuilder build,
          List<BlossomServerUrl> scope,
        ) async {
          if (declined case final cancelled?) throw cancelled;
          try {
            return await account.sign(build(account.publicKey, scope));
          } on SignerRequestCancelledException catch (cancelled) {
            declined = cancelled;
            rethrow;
          }
        }
        // allow never promised a signature, so an account that cannot give one
        // behaves as never() rather than failing the operation
        authorize = (build, scope) async => account.canSign
            ? BlossomAuthorization.onRefusal(
                () => sign(build, scope),
                consent: _authHandler == null
                    ? null
                    : (serverUrl) => _consent(serverUrl, account.publicKey),
              )
            : const BlossomAuthorization.none();
    }
    final authorization = await authorize(buildEvent, servers);
    abort.throwIfAborted();
    final next = resolveNext;
    return _BlossomAuthPlan(
      authorization,
      servers,
      buildEvent,
      authorize,
      nextServers: next == null ? null : () async => admit(await next()),
    );
  }

  Future<List<BlossomServerUrl>> _serversAllowing(
    List<BlossomServerUrl> servers,
    String pubkey,
  ) async {
    if (_authHandler == null) return servers;
    final answers = await Future.wait(
      servers.map((serverUrl) => _consent(serverUrl, pubkey)),
    );
    return [
      for (var i = 0; i < servers.length; i++)
        if (answers[i]) servers[i],
    ];
  }

  /// The four read operations authorise the same way: a `get` event naming the
  /// blob, and anonymous unless the caller asked otherwise.
  ///
  /// They start with [serverUrls], else with [pubkeyToFetchUserServerList]'s
  /// list. Given both, that list is read only once none of [serverUrls] served
  /// the blob, or right away when [serverUrls] names no server. Unlike a
  /// write, a read is about somebody else's blob as often as not, so it never
  /// guesses whose list to read.
  Future<_BlossomAuthPlan> _readAuthPlan({
    required AuthPolicy? auth,
    required String sha256,
    required List<String>? serverUrls,
    required String? pubkeyToFetchUserServerList,
    required OperationAbort abort,
  }) {
    final owner = pubkeyToFetchUserServerList;
    final tried = <BlossomServerUrl>{};
    var listRead = false;
    return _planAuth(
      auth: auth,
      authorisesByDefault: false,
      operation: "get",
      buildEvent: (pubkey, servers) => _blossomAuthEvent(
        content: "get",
        pubkey: pubkey,
        type: "get",
        blobSha256: sha256,
        servers: servers,
      ),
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
    _BlossomAuthPlan plan,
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

  /// An event authorising a [type] write of the blob [sha256], such as an
  /// `upload` or a `media` one
  _AuthEventBuilder _writeEvent(String type, String sha256) =>
      (pubkey, servers) => _blossomAuthEvent(
        content: type,
        pubkey: pubkey,
        type: type,
        blobSha256: sha256,
        servers: servers,
      );

  /// Uploads, and the checks before them, authorise the same way: an `upload`
  /// event naming the blob, or a `media` one for [BUD-05].
  Future<_BlossomAuthPlan> _uploadAuthPlan({
    required AuthPolicy? auth,
    required String sha256,
    required bool media,
    required List<String>? serverUrls,
    required String? pubkeyToFetchUserServerList,
    required OperationAbort abort,
  }) {
    final authType = media ? "media" : "upload";
    return _planAuth(
      auth: auth,
      authorisesByDefault: true,
      operation: authType,
      buildEvent: _writeEvent(authType, sha256),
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
    _BlossomAuthPlan plan, {
    required bool media,
  }) => media
      ? (sha256) => plan.authorize(_writeEvent("upload", sha256), plan.servers)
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

  /// A fresh key, for something that has to be signed but names nobody.
  NostrSigner _throwawaySigner() {
    final factory = _signerFactory;
    if (factory == null) {
      throw StateError(
        'Blossom signs with a throwaway key here, and has no signerFactory '
        'to make one: give it one, or name the identity with auth',
      );
    }
    return factory.createWithNewKeyPair();
  }

  /// Asks each server whether it would accept this upload, before any byte of
  /// the blob is sent [BUD-06]. Servers and authorization resolve as in
  /// [uploadBlob], so the answer is about the identity the upload will use.
  ///
  /// Only a hint: BUD-06 is optional, so a server without it answers something
  /// like 404, and an accepted check does not promise the upload. A server
  /// that wants the upload paid answers 402 [BUD-07].
  Future<List<BlobUploadCheck>> checkUpload({
    required String sha256,
    required int contentLength,
    String? contentType,
    List<String>? serverUrls,
    bool serverMediaOptimisation = false,
    AuthPolicy? auth,
    String? pubkeyToFetchUserServerList,
    Future<void>? abortTrigger,
  }) async {
    final hash = sha256.toLowerCase();
    final plan = await _uploadAuthPlan(
      auth: auth,
      sha256: hash,
      media: serverMediaOptimisation,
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

  /// Uploads [data] with [strategy], and says how each server answered.
  ///
  /// Without [serverUrls], it goes to the server list (kind 10063) of
  /// [pubkeyToFetchUserServerList], else of the identity [auth] names, else
  /// of the logged-in account. Throws a [BlossomNoServerListException] when
  /// there is no server to send it to.
  ///
  /// A server that takes `PUT /<sha256>` is sent the blob there [BUD-13], and
  /// any other on `PUT /upload` [BUD-02]. With [serverMediaOptimisation] the
  /// server optimises the media [BUD-05], and answers with another blob,
  /// whose hash is not that of [data].
  ///
  /// With [UploadStrategy.mirrorAfterSuccess], a server that could not
  /// mirror the blob is sent it instead, unless it refused who asks or the
  /// blob itself. After a [serverMediaOptimisation] upload there is nothing
  /// to send: the optimised blob is the server's.
  ///
  /// A server succeeded only when it answered with the blob it holds, which
  /// must be [data] unless [serverMediaOptimisation] made another. Check
  /// [BlobUploadResult.success]: this never throws for a server that failed,
  /// not even when they all did.
  ///
  /// [precomputedSha256] is the hex sha256 of [data], which is then not
  /// hashed here. A server refuses an upload whose hash is wrong.
  ///
  /// [auth] says which identity the upload may be attributed to, see
  /// [AuthPolicy]. Without it the upload authorises as the logged-in account
  /// on the servers an [AuthHandler] agrees to, or as a throwaway key when
  /// there is no handler or no account. A blob uploaded as a throwaway key
  /// belongs to nobody: a server that deletes a blob for its uploader alone
  /// will not delete that one, so name the account to keep that right.
  ///
  /// Throws [BlossomAuthUnavailableException], before anything is sent, if
  /// [auth] requires an identity that cannot sign or no server may see.
  Future<List<BlobUploadResult>> uploadBlob({
    required Uint8List data,
    List<String>? serverUrls,
    String? contentType,
    UploadStrategy strategy = UploadStrategy.mirrorAfterSuccess,
    bool serverMediaOptimisation = false,
    AuthPolicy? auth,
    String? pubkeyToFetchUserServerList,
    String? precomputedSha256,
    Future<void>? abortTrigger,
  }) async {
    final abort = _abortFor(abortTrigger);
    final hash =
        precomputedSha256?.toLowerCase() ??
        await _blossomImpl.computeHash(data);
    abort.throwIfAborted();

    final plan = await _uploadAuthPlan(
      auth: auth,
      sha256: hash,
      media: serverMediaOptimisation,
      serverUrls: serverUrls,
      pubkeyToFetchUserServerList: pubkeyToFetchUserServerList,
      abort: abort,
    );

    final stream = _blossomImpl.uploadBlob(
      sha256: hash,
      dataStreamFactory: () => Stream.value(data),
      contentLength: data.length,
      serverUrls: plan.servers,
      authorization: plan.authorization,
      contentType: contentType,
      strategy: strategy,
      serverMediaOptimisation: serverMediaOptimisation,
      mirrorAuthorization: _mirrorAuthorization(
        plan,
        media: serverMediaOptimisation,
      ),
      abortTrigger: abortTrigger,
    );

    final done = await stream.last;

    return done.completedUploads;
  }

  /// Uploads the file at [filePath], read in chunks so a large file is never
  /// held whole in memory, and reports the progress.
  ///
  /// Native platforms only (Windows, macOS, Linux, Android, iOS): a browser
  /// has no file paths, so there the stream fails with an [UnsupportedError].
  /// Upload the file the app picked with [uploadBlobFromStream] instead.
  ///
  /// [precomputedSha256] is the hex sha256 of the file, which skips the
  /// [UploadPhase.hashing] phase. The other parameters are those of
  /// [uploadBlob].
  Stream<BlobUploadProgress> uploadBlobFromFile({
    required String filePath,
    List<String>? serverUrls,
    String? contentType,
    UploadStrategy strategy = UploadStrategy.mirrorAfterSuccess,
    bool serverMediaOptimisation = false,
    AuthPolicy? auth,
    String? pubkeyToFetchUserServerList,
    String? precomputedSha256,
    Future<void>? abortTrigger,
  }) => _uploadWithProgress(
    hash: () => _blossomImpl.computeFileHash(filePath),
    upload: (plan, hash) => _blossomImpl.uploadBlobFromFile(
      sha256: hash,
      filePath: filePath,
      serverUrls: plan.servers,
      authorization: plan.authorization,
      contentType: contentType,
      strategy: strategy,
      serverMediaOptimisation: serverMediaOptimisation,
      mirrorAuthorization: _mirrorAuthorization(
        plan,
        media: serverMediaOptimisation,
      ),
      abortTrigger: abortTrigger,
    ),
    serverUrls: serverUrls,
    strategy: strategy,
    serverMediaOptimisation: serverMediaOptimisation,
    auth: auth,
    pubkeyToFetchUserServerList: pubkeyToFetchUserServerList,
    precomputedSha256: precomputedSha256,
    abortTrigger: abortTrigger,
  );

  /// Uploads the [contentLength] bytes [openRead] reads, without holding them
  /// in memory, on every platform. It takes what a file picker gives, such as
  /// `PlatformFile.readAsByteStream` of `file_picker` or `XFile.openRead`.
  ///
  /// [openRead] must read the same bytes from the start on every call: it is
  /// called once to hash them, unless [precomputedSha256] is given, then once
  /// per server, and once more each time a server asks the upload to
  /// authorise or to pay for itself. Hashing fails with an [ArgumentError]
  /// when it reads another length than [contentLength].
  ///
  /// The other parameters and the progress are those of
  /// [uploadBlobFromFile].
  Stream<BlobUploadProgress> uploadBlobFromStream({
    required Stream<List<int>> Function() openRead,
    required int contentLength,
    List<String>? serverUrls,
    String? contentType,
    UploadStrategy strategy = UploadStrategy.mirrorAfterSuccess,
    bool serverMediaOptimisation = false,
    AuthPolicy? auth,
    String? pubkeyToFetchUserServerList,
    String? precomputedSha256,
    Future<void>? abortTrigger,
  }) => _uploadWithProgress(
    hash: () => _hashOf(openRead(), contentLength),
    upload: (plan, hash) => _blossomImpl.uploadBlob(
      sha256: hash,
      dataStreamFactory: openRead,
      contentLength: contentLength,
      serverUrls: plan.servers,
      authorization: plan.authorization,
      contentType: contentType,
      strategy: strategy,
      serverMediaOptimisation: serverMediaOptimisation,
      mirrorAuthorization: _mirrorAuthorization(
        plan,
        media: serverMediaOptimisation,
      ),
      abortTrigger: abortTrigger,
    ),
    serverUrls: serverUrls,
    strategy: strategy,
    serverMediaOptimisation: serverMediaOptimisation,
    auth: auth,
    pubkeyToFetchUserServerList: pubkeyToFetchUserServerList,
    precomputedSha256: precomputedSha256,
    abortTrigger: abortTrigger,
  );

  /// Hashes with [hash] unless [precomputedSha256] is given, then runs
  /// [upload] on the servers and authorization the hash resolves, the hashing
  /// taking the first share of the progress.
  Stream<BlobUploadProgress> _uploadWithProgress({
    required Stream<FileHashProgress> Function() hash,
    required Stream<BlobUploadProgress> Function(
      _BlossomAuthPlan plan,
      String sha256,
    )
    upload,
    required List<String>? serverUrls,
    required UploadStrategy strategy,
    required bool serverMediaOptimisation,
    required AuthPolicy? auth,
    required String? pubkeyToFetchUserServerList,
    required String? precomputedSha256,
    required Future<void>? abortTrigger,
  }) async* {
    final abort = _abortFor(abortTrigger);
    String? blobHash = precomputedSha256?.toLowerCase();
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
      serverUrls: serverUrls,
      pubkeyToFetchUserServerList: pubkeyToFetchUserServerList,
      abort: abort,
    );

    final uploading = upload(plan, blobHash);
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
  /// Throws a [FormatException] if [blossomUrl] names no sha256, and a
  /// [BlossomNoServerListException] if [targetServerUrls] names no server
  /// [BlossomServerUrl.tryParse] accepts.
  Future<List<BlobUploadResult>> mirrorToServers({
    required Uri blossomUrl,
    required List<String> targetServerUrls,
    AuthPolicy? auth,
    Future<void>? abortTrigger,
  }) async {
    final sha256Match = sha256Regex.firstMatch(blossomUrl.toString());
    if (sha256Match == null) {
      throw FormatException('No sha256 in the blob url', blossomUrl.toString());
    }

    final hash = sha256Match.group(1)!.toLowerCase();

    final plan = await _planAuth(
      auth: auth,
      authorisesByDefault: true,
      operation: "upload",
      buildEvent: _writeEvent("upload", hash),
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
  /// hash to [sha256] fails with a [BlossomHashMismatchException].
  ///
  /// [serverUrls] are tried first. [pubkeyToFetchUserServerList]'s server
  /// list (kind 10063) is read when [serverUrls] names no server, or once none
  /// of them served the blob. Throws [BlossomNoServerListException] when there
  /// is no server to try.
  ///
  /// [auth] says which identity the download may be attributed to, see
  /// [AuthPolicy]. Without it the download stays anonymous.
  Future<BlobResponse> getBlob({
    required String sha256,
    AuthPolicy? auth,
    List<String>? serverUrls,
    String? pubkeyToFetchUserServerList,
    Future<void>? abortTrigger,
  }) async {
    final hash = sha256.toLowerCase();
    final abort = _abortFor(abortTrigger);
    final plan = await _readAuthPlan(
      auth: auth,
      sha256: hash,
      serverUrls: serverUrls,
      pubkeyToFetchUserServerList: pubkeyToFetchUserServerList,
      abort: abort,
    );

    return _read(
      plan,
      abort,
      (authorization, servers) => _blossomImpl.getBlob(
        sha256: hash,
        authorization: authorization,
        serverUrls: servers,
        abortTrigger: abortTrigger,
      ),
    );
  }

  /// Downloads the blob to [outputPath] without holding it in memory. In a
  /// browser it opens the download dialog, [outputPath] naming the file.
  ///
  /// Servers resolve as in [getBlob], and a server that fails midway, or
  /// whose bytes do not hash to [sha256], is moved on from as there: nothing
  /// is saved before the bytes proved to be the blob.
  ///
  /// [auth] says which identity the download may be attributed to, see
  /// [AuthPolicy]. Without it the download stays anonymous.
  Future<void> downloadBlobToFile({
    required String sha256,
    required String outputPath,
    AuthPolicy? auth,
    List<String>? serverUrls,
    String? pubkeyToFetchUserServerList,
    Future<void>? abortTrigger,
  }) async {
    final hash = sha256.toLowerCase();
    final abort = _abortFor(abortTrigger);
    final plan = await _readAuthPlan(
      auth: auth,
      sha256: hash,
      serverUrls: serverUrls,
      pubkeyToFetchUserServerList: pubkeyToFetchUserServerList,
      abort: abort,
    );

    return _read(
      plan,
      abort,
      (authorization, servers) => _blossomImpl.downloadBlobToFile(
        sha256: hash,
        outputPath: outputPath,
        authorization: authorization,
        serverUrls: servers,
        abortTrigger: abortTrigger,
      ),
    );
  }

  /// The url of the blob on the first server that has it, such as
  /// `https://cdn.example.com/<sha256>`, without downloading it, or a
  /// [BlossomRequestException] when none has it. A video player that takes a
  /// url can be given it.
  ///
  /// Servers resolve as in [getBlob].
  ///
  /// [auth] says which identity the check may be attributed to, see
  /// [AuthPolicy]. Without it the check stays anonymous.
  Future<String> checkBlob({
    required String sha256,
    AuthPolicy? auth,
    List<String>? serverUrls,
    String? pubkeyToFetchUserServerList,
    Future<void>? abortTrigger,
  }) async {
    final hash = sha256.toLowerCase();
    final abort = _abortFor(abortTrigger);
    final plan = await _readAuthPlan(
      auth: auth,
      sha256: hash,
      serverUrls: serverUrls,
      pubkeyToFetchUserServerList: pubkeyToFetchUserServerList,
      abort: abort,
    );

    return _read(
      plan,
      abort,
      (authorization, servers) => _blossomImpl.checkBlob(
        sha256: hash,
        authorization: authorization,
        serverUrls: servers,
        abortTrigger: abortTrigger,
      ),
    );
  }

  /// Streams the blob in chunks of [chunkSize] bytes, which helps with large
  /// files such as videos.
  ///
  /// Servers resolve as in [getBlob]. The stream ends with a
  /// [BlossomHashMismatchException] when the bytes do not hash to [sha256]:
  /// by then they were handed over, so no other server is tried. Read with
  /// [getBlob] or [downloadBlobToFile] for bytes that are checked first.
  ///
  /// [auth] says which identity the download may be attributed to, see
  /// [AuthPolicy]. Without it the download stays anonymous.
  Future<Stream<BlobResponse>> getBlobStream({
    required String sha256,
    AuthPolicy? auth,
    List<String>? serverUrls,
    String? pubkeyToFetchUserServerList,
    int chunkSize = 1024 * 1024,
    Future<void>? abortTrigger,
  }) async {
    final hash = sha256.toLowerCase();
    final abort = _abortFor(abortTrigger);
    final plan = await _readAuthPlan(
      auth: auth,
      sha256: hash,
      serverUrls: serverUrls,
      pubkeyToFetchUserServerList: pubkeyToFetchUserServerList,
      abort: abort,
    );

    return _read(
      plan,
      abort,
      (authorization, servers) => _blossomImpl.getBlobStream(
        sha256: hash,
        authorization: authorization,
        serverUrls: servers,
        chunkSize: chunkSize,
        abortTrigger: abortTrigger,
      ),
    );
  }

  /// Lists the blobs [pubkey] uploaded, as the first server that answers
  /// knows them [BUD-12]. The endpoint is optional and unrecommended, so many
  /// servers do not have it.
  ///
  /// A page holds at most [limit] blobs, the latest upload first. For the
  /// next page, give the sha256 of the last blob of this one as [cursor], and
  /// the server that answered as [serverUrls], since another one would not
  /// know that blob. [since] and [until] narrow the upload dates, where the
  /// server supports them.
  ///
  /// Without [serverUrls], it asks the servers of [pubkey]'s list (kind
  /// 10063), and throws a [BlossomNoServerListException] when there is none.
  ///
  /// [auth] says which identity the listing may be attributed to, see
  /// [AuthPolicy]. Without it the listing authorises as the logged-in account
  /// on the servers an [AuthHandler] agrees to, since a server rarely lists a
  /// pubkey's blobs to a stranger, or as a throwaway key when there is no
  /// handler or no account.
  Future<List<BlobDescriptor>> listBlobs({
    required String pubkey,
    List<String>? serverUrls,
    AuthPolicy? auth,
    String? cursor,
    int? limit,
    DateTime? since,
    DateTime? until,
    Future<void>? abortTrigger,
  }) async {
    final plan = await _planAuth(
      auth: auth,
      authorisesByDefault: true,
      operation: "list",
      buildEvent: (owner, servers) => _blossomAuthEvent(
        content: "List Blobs",
        pubkey: owner,
        type: "list",
        servers: servers,
      ),
      resolveServers: () async => serverUrls == null
          ? await _userServerList(pubkey)
          : _givenServers(serverUrls),
      abort: _abortFor(abortTrigger),
    );

    return _blossomImpl.listBlobs(
      pubkey: pubkey,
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
  /// account on the servers an [AuthHandler] agrees to, or as a throwaway key
  /// when there is no handler or no account. A server deletes a blob for
  /// whoever uploaded it, so one that checks refuses a throwaway key: name
  /// the uploader with [auth].
  Future<List<BlobDeleteResult>> deleteBlob({
    required String sha256,
    List<String>? serverUrls,
    AuthPolicy? auth,
    String? pubkeyToFetchUserServerList,
    Future<void>? abortTrigger,
  }) async {
    final hash = sha256.toLowerCase();
    final plan = await _planAuth(
      auth: auth,
      authorisesByDefault: true,
      operation: "delete",
      buildEvent: (pubkey, servers) => _blossomAuthEvent(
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

  /// Downloads [url] as it is, without Blossom.
  Future<BlobResponse> directDownload({
    required Uri url,
    Future<void>? abortTrigger,
  }) {
    return _blossomImpl.directDownload(url: url, abortTrigger: abortTrigger);
  }

  /// Downloads [url] to [outputPath] as it is, without Blossom.
  Future<void> directDownloadToFile({
    required Uri url,
    required String outputPath,
    Future<void>? abortTrigger,
  }) {
    return _blossomImpl.directDownloadToFile(
      url: url,
      outputPath: outputPath,
      abortTrigger: abortTrigger,
    );
  }

  /// Reports the blob [sha256] to [serverUrl], and returns the HTTP status it
  /// answered with [BUD-09].
  ///
  /// [eventId] is the event the blob was seen in, [reportType] a NIP-56
  /// report type such as `malware`, and [reportMsg] what the server's
  /// operator reads.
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
  /// not a Blossom server url.
  Future<int> report({
    required String sha256,
    required String eventId,
    required String reportType,
    required String reportMsg,
    required String serverUrl,
    AuthPolicy? auth,
    Future<void>? abortTrigger,
  }) async {
    final hash = sha256.toLowerCase();
    final server = BlossomServerUrl.parse(serverUrl);
    final abort = _abortFor(abortTrigger);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    final NostrSigner signer;
    switch (auth) {
      case null:
        final account = _defaultAccount();
        if (account == null) {
          signer = _throwawaySigner();
        } else if (await _consent(server, account.publicKey)) {
          signer = account;
        } else {
          throw BlossomAuthUnavailableException(account.publicKey, "report");
        }

      case AuthPolicyNever():
        signer = _throwawaySigner();

      case AuthPolicyRequire(signer: final account):
        if (!account.canSign || !await _consent(server, account.publicKey)) {
          throw BlossomAuthUnavailableException(account.publicKey, "report");
        }
        signer = account;

      case AuthPolicyAllow(signer: final account):
        // allow never promised a signature, so an account that cannot give one
        // reports anonymously rather than as whoever happens to be logged in
        signer = account.canSign && await _consent(server, account.publicKey)
            ? account
            : _throwawaySigner();
    }

    final Nip01Event reportEvent = Nip01Event(
      content: reportMsg,
      pubkey: signer.publicKey,
      kind: kReport,
      createdAt: now,
      tags: [
        ["x", hash, reportType.toLowerCase()],
        ["e", eventId, reportType.toLowerCase()],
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
