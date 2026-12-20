import 'dart:convert';

import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:dostr_signer/dostr_signer.dart';

import '../../entities/authorization_expiration.dart';
import '../../entities/blossom_authorization.dart';
import '../../entities/operation_abort.dart';
import 'blossom_exceptions.dart';

/// kind of the authorization events [BUD-11]
const blossomAuthorizationKind = 24242;

/// [event] with up to two spaces after its content, so that the JSON of the
/// signed event is a multiple of 3 bytes: base64url without padding [BUD-11]
/// then writes it as the padded base64 servers older than BUD-11 ask for.
Nip01Event _alignedForBase64(Nip01Event event) {
  // a signature is 128 hex characters whatever it says
  final signed = event.copyWith(sig: '0' * 128).toJsonString();
  final missing = (3 - utf8.encode(signed).length % 3) % 3;
  return missing == 0
      ? event
      : event.copyWith(content: event.content + ' ' * missing);
}

/// Builds the kind 24242 event an operation authorises itself with as
/// [pubkey], on [servers] alone.
typedef BlossomAuthEventBuilder =
    Nip01Event Function(String pubkey, List<BlossomServerUrl> servers);

/// Authorises [buildEvent] on [servers] as the identity of a plan.
typedef BlossomAuthorize =
    Future<BlossomAuthorization> Function(
      BlossomAuthEventBuilder buildEvent,
      List<BlossomServerUrl> servers,
    );

/// [servers] less those an [AuthHandler] keeps an upfront authorization from
typedef _ServerFilter =
    Future<List<BlossomServerUrl>> Function(List<BlossomServerUrl> servers);

/// A signature the plans that come next use again until it expires, one
/// signature being shared by those that ask for it at once.
class _KeptSignature {
  Nip01Event? _latest;
  Future<Nip01Event>? _pending;

  bool get isStale {
    final latest = _latest;
    return _pending == null && (latest == null || authorizationExpired(latest));
  }

  /// A signature that failed is forgotten, a declined one too: whoever waited
  /// on it fails with it, and the next plan asks again.
  Future<Nip01Event> get(BlossomAuthorizationSigner sign) {
    final pending = _pending;
    if (pending != null) return pending;
    final latest = _latest;
    if (latest != null && !authorizationExpired(latest)) {
      return Future.value(latest);
    }
    return _pending = sign()
        .then((event) => _latest = event)
        .whenComplete(() => _pending = null);
  }
}

/// What one blossom operation does about its authorization, and the servers
/// it may talk to.
class BlossomAuthPlan {
  /// what [servers] are sent, scoped to them
  final BlossomAuthorization authorization;

  /// the resolved servers, less those an [AuthHandler] kept an upfront
  /// authorization from
  final List<BlossomServerUrl> servers;

  /// the servers to try once none of [servers] served the operation, resolved
  /// only then and filtered the same way, null when there are none
  final Future<List<BlossomServerUrl>> Function()? nextServers;

  /// the event [authorization] carries
  final BlossomAuthEventBuilder buildEvent;

  /// the same identity authorising another event, or other servers, without
  /// asking the [AuthHandler] again
  final BlossomAuthorize authorize;

  const BlossomAuthPlan(
    this.authorization,
    this.servers,
    this.buildEvent,
    this.authorize, {
    this.nextServers,
  });
}

/// Decides who an operation authorises itself as, on which servers, and
/// signs for it.
class BlossomAuthPlanner {
  final AuthAccounts? _accounts;
  final LocalSignerFactory? _signerFactory;
  final AuthHandler? _authHandler;
  final Duration _authExpiration;

  /// by operation, pubkey and domains, see [plan]
  final Map<String, _KeptSignature> _keptSignatures = {};

  /// [accounts] gives the logged-in account, [signerFactory] makes the
  /// throwaway keys, [authHandler] says which servers may see an account,
  /// and a signed event stays valid for [authExpiration].
  BlossomAuthPlanner({
    required AuthAccounts? accounts,
    required LocalSignerFactory? signerFactory,
    required AuthHandler? authHandler,
    required Duration authExpiration,
  }) : _accounts = accounts,
       _signerFactory = signerFactory,
       _authHandler = authHandler,
       _authExpiration = authExpiration;

  /// The kind 24242 event an operation authorises itself with. Built when it
  /// is needed rather than when the call is made, so an event signed after a
  /// refusal is not already ageing.
  ///
  /// It names the domain of each of [servers] in a `server` tag, so one that
  /// receives it cannot use it on a server the operation never meant
  /// [BUD-11]. Its [content] may end with one or two spaces more, so that a
  /// server older than BUD-11 reads the header too.
  ///
  /// It names each of [pinFor] in a `p` tag, the pubkeys a server keeps the
  /// blob of a write for [BUD Blob pinning].
  Nip01Event event({
    required String content,
    required String pubkey,
    required String type,
    required List<BlossomServerUrl> servers,
    String? blobSha256,
    List<String> pinFor = const [],
  }) {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final domains = {for (final server in servers) Uri.parse(server).host};

    return _alignedForBase64(
      Nip01Event(
        content: content,
        pubkey: pubkey,
        kind: blossomAuthorizationKind,
        createdAt: now,
        tags: [
          ["t", type],
          if (blobSha256 != null) ["x", blobSha256],
          for (final pinner in pinFor) ["p", pinner],
          ["expiration", "${now + _authExpiration.inSeconds}"],
          for (final domain in domains) ["server", domain],
        ],
      ),
    );
  }

  /// The logged-in account when an [AuthHandler] may agree to revealing it.
  /// Without one, an operation that names nobody reveals nobody.
  NostrSigner? defaultAccount() {
    final account = _accounts?.getLoggedAccount();
    return _authHandler != null && account != null && account.canSign
        ? account
        : null;
  }

  /// Whether [serverUrl] may see [pubkey]. A failing [AuthHandler] says no.
  Future<bool> consent(String serverUrl, String pubkey) async {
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
  /// [defaultAccount], or a throwaway key when there is none, and any other
  /// stays anonymous. [buildEvent] makes the kind 24242 event, because only the
  /// operation knows its `t` and `x` tags.
  ///
  /// [resolveNextServers] gives the servers to try once none of
  /// [resolveServers] served the operation. It is read then, or right away
  /// when the [AuthHandler] keeps every first server from the identity.
  ///
  /// With [keepsSignature], what [buildEvent] makes depends on nothing but
  /// who signs it and on which servers, so its signature is kept: until it
  /// expires, the plans of the same [operation] as the same pubkey on the
  /// same servers send it again rather than sign another.
  ///
  /// Throws [BlossomAuthUnavailableException], before anything is sent, when
  /// [auth] requires an identity that cannot sign or that no server may see.
  Future<BlossomAuthPlan> plan({
    required AuthPolicy? auth,
    required bool authorisesByDefault,
    required String operation,
    required BlossomAuthEventBuilder buildEvent,
    required Future<List<BlossomServerUrl>> Function() resolveServers,
    required OperationAbort abort,
    Future<List<BlossomServerUrl>> Function()? resolveNextServers,
    bool keepsSignature = false,
  }) async {
    Future<Nip01Event> signAs(
      NostrSigner account,
      BlossomAuthEventBuilder build,
      List<BlossomServerUrl> scope,
    ) {
      Future<Nip01Event> sign() =>
          account.sign(build(account.publicKey, scope));
      if (!keepsSignature) return sign();

      final domains = {for (final server in scope) Uri.parse(server).host};
      final key = [operation, account.publicKey, ...domains.toList()..sort()];
      _keptSignatures.removeWhere((_, signature) => signature.isStale);
      return _keptSignatures
          .putIfAbsent(key.join(' '), _KeptSignature.new)
          .get(sign);
    }

    final fallback = authorisesByDefault ? defaultAccount() : null;
    final throwaway = auth == null && authorisesByDefault && fallback == null;
    final policy =
        auth ??
        (authorisesByDefault
            ? AuthPolicy.require(fallback ?? throwawaySigner())
            : const AuthPolicy.never());

    var resolveNext = resolveNextServers;
    _ServerFilter admit = (servers) async => servers;
    final List<BlossomServerUrl> servers;
    final BlossomAuthorize authorize;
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
        authorize = (build, scope) async => BlossomAuthorization.upfront(
          await signAs(account, build, scope),
          renew: () => signAs(account, build, scope),
        );

      case AuthPolicyAllow(signer: final account):
        servers = await resolveServers();
        // declining to sign is a decision about the operation, so the servers
        // tried next do not prompt again
        SignerRequestCancelledException? declined;
        Future<Nip01Event> sign(
          BlossomAuthEventBuilder build,
          List<BlossomServerUrl> scope,
        ) async {
          if (declined case final cancelled?) throw cancelled;
          try {
            return await signAs(account, build, scope);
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
                    : (serverUrl) => consent(serverUrl, account.publicKey),
              )
            : const BlossomAuthorization.none();
    }
    final authorization = await authorize(buildEvent, servers);
    abort.throwIfAborted();
    final next = resolveNext;
    return BlossomAuthPlan(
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
      servers.map((serverUrl) => consent(serverUrl, pubkey)),
    );
    return [
      for (var i = 0; i < servers.length; i++)
        if (answers[i]) servers[i],
    ];
  }

  /// A fresh key, for something that has to be signed but names nobody.
  NostrSigner throwawaySigner() {
    final factory = _signerFactory;
    if (factory == null) {
      throw StateError(
        'Blossom signs with a throwaway key here, and has no signerFactory '
        'to make one: give it one, or name the identity with auth',
      );
    }
    return factory.createWithNewKeyPair();
  }
}
