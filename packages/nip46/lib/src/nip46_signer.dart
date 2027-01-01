import 'dart:async';
import 'dart:convert';

import 'package:dostr_core/dostr_core.dart';
import 'package:rxdart/rxdart.dart';

import 'bounded_lru_set.dart';
import 'bunker_connect_cancelled_exception.dart';
import 'bunker_connection.dart';
import 'bunker_request.dart';
import 'nip46_message.dart';

class _RemoteRequest {
  final completer = Completer<String>();

  /// null for a request the user does not approve, such as a ping
  PendingSignerRequest? pending;

  bool sent = false;

  _RemoteRequest(this.pending);
}

/// The REQ the bunker answers on.
class _Subscription {
  final RelayReq req;

  /// whether a relay serves [req], once one does or none will
  final Future<bool> served;

  _Subscription(this.req) : served = isServed(req);
}

class Nip46Signer with ConcurrencyLimiterMixin implements NostrSigner {
  BunkerConnection _connection;
  final RelayReqs _relayReqs;
  final RelayPublishes _relayPublishes;
  final NostrSigner _localSigner;

  /// Gets the url of an auth challenge, where the user approves a request,
  /// and only an https one for a request this signer waits for. The request
  /// has it as its [PendingSignerRequest.authUrl] in [pendingRequests], unless
  /// it is one the user does not wait on there, such as a ping.
  void Function(String url)? authCallback;

  /// When set, [sign] checks the signature of every event the remote signer
  /// signs, and fails on an invalid one.
  final EventVerifier? verifier;

  /// null once every relay dropped it, until the next request
  _Subscription? _subscription;
  bool _closed = false;

  // every relay of the bunker delivers each response
  final BoundedLruSet<String> _seenResponseIds = BoundedLruSet(maxSize: 1000);

  final _requests = <String, _RemoteRequest>{};
  final _pendingRequestsController =
      BehaviorSubject<List<PendingSignerRequest>>.seeded([]);

  late final String _publicKey;

  @override
  final int maxConcurrentRequests;

  /// Default bunker concurrency. NIP-46 round-trips through a relay, so the
  /// limit guards against flooding it with thousands of pending events.
  /// Lower this if you hit relay rate limits.
  static const int defaultMaxConcurrentRequests = 100;

  /// How long [connect] waited for the user's pubkey by default up to 0.2.0.
  @Deprecated('connect has no time limit by default')
  static const Duration defaultConnectTimeout = Duration(minutes: 10);

  /// A signer for the user [publicKey] of the bunker behind [connection], such
  /// as an account restored from storage. [connect] asks the bunker for it.
  Nip46Signer({
    required BunkerConnection connection,
    required String publicKey,
    required RelayReqs relayReqs,
    required RelayPublishes relayPublishes,
    void Function(String url)? authCallback,
    EventVerifier? verifier,
    required LocalSignerFactory signerFactory,
    int maxConcurrentRequests = defaultMaxConcurrentRequests,
  }) : this._(
         connection: connection,
         publicKey: publicKey,
         relayReqs: relayReqs,
         relayPublishes: relayPublishes,
         authCallback: authCallback,
         verifier: verifier,
         signerFactory: signerFactory,
         maxConcurrentRequests: maxConcurrentRequests,
       );

  Nip46Signer._({
    required BunkerConnection connection,
    required String? publicKey,
    required RelayReqs relayReqs,
    required RelayPublishes relayPublishes,
    required this.authCallback,
    required this.verifier,
    required LocalSignerFactory signerFactory,
    required this.maxConcurrentRequests,
  }) : _connection = connection,
       _relayReqs = relayReqs,
       _relayPublishes = relayPublishes,
       _localSigner = signerFactory.create(connection.privateKey),
       assert(maxConcurrentRequests > 0, 'maxConcurrentRequests must be > 0') {
    if (publicKey != null) _publicKey = publicKey;
    _listen();
  }

  /// Asks the bunker behind [connection] for the user's pubkey, and completes
  /// with a signer for it.
  ///
  /// The bunker may ask the user to approve that first, so this waits until
  /// [cancel] completes, or [timeout] passes if there is one.
  ///
  /// Throws a [SignerRequestRejectedException] when the bunker refuses, a
  /// [SignerRequestFailedException] when no valid pubkey came, and a
  /// [BunkerConnectCancelledException] once [cancel] completes.
  static Future<Nip46Signer> connect({
    required BunkerConnection connection,
    required RelayReqs relayReqs,
    required RelayPublishes relayPublishes,
    void Function(String url)? authCallback,
    EventVerifier? verifier,
    required LocalSignerFactory signerFactory,
    int maxConcurrentRequests = defaultMaxConcurrentRequests,
    Duration? timeout,
    Future<void>? cancel,
  }) async {
    final signer = Nip46Signer._(
      connection: connection,
      publicKey: null,
      relayReqs: relayReqs,
      relayPublishes: relayPublishes,
      authCallback: authCallback,
      verifier: verifier,
      signerFactory: signerFactory,
      maxConcurrentRequests: maxConcurrentRequests,
    );
    try {
      signer._publicKey = await signer._fetchPublicKey(timeout, cancel);
      return signer;
    } catch (_) {
      await signer.dispose();
      rethrow;
    }
  }

  /// The bunker and its relays. [switchRelays] may replace it, so store it
  /// again after.
  BunkerConnection get connection => _connection;

  Future<String> _fetchPublicKey(
    Duration? timeout,
    Future<void>? cancel,
  ) async {
    final request = BunkerRequest(method: 'get_public_key');
    cancel
        ?.whenComplete(
          () => _fail(request.id, const BunkerConnectCancelledException()),
        )
        .ignore();
    final pubkey = await (timeout == null
        ? _send(request)
        : _sendWithin(request, timeout));
    if (!isHexPubkey(pubkey)) {
      throw SignerRequestFailedException(
        'The bunker sent an invalid pubkey',
        requestId: request.id,
        cause: pubkey,
      );
    }
    return pubkey;
  }

  void _listen() {
    // a switchRelays answered just before dispose must not reopen it
    if (_closed) return;
    final filter = Filter(
      authors: [_connection.remotePubkey],
      kinds: [BunkerRequest.kKind],
      pTags: [_localSigner.publicKey],
    );
    final req = _relayReqs.req(
      relays: {
        for (final relay in _connection.relays) relay: [filter],
      },
      closeOnEose: false,
    );
    _subscription = _Subscription(req);

    req.events
        .map((received) => received.event)
        .where((event) => _seenResponseIds.add(event.id))
        .listen(_onEvent, onDone: () => _lost(req));
  }

  /// Every relay dropped [req], so no answer can come to what was sent on it.
  /// The next request subscribes again.
  void _lost(RelayReq req) {
    if (_closed || !identical(req, _subscription?.req)) return;
    _subscription = null;
    for (final MapEntry(key: id, value: request)
        in _requests.entries.toList()) {
      if (!request.sent) continue;
      _fail(
        id,
        SignerRequestFailedException(
          'Every relay dropped the subscription before the bunker answered',
          requestId: id,
          cause: req.outcomes,
        ),
      );
    }
  }

  /// The REQ the bunker answers on, once a relay serves it, or null when none
  /// does.
  Future<RelayReq?> _servedSubscription() async {
    if (_subscription == null) _listen();
    final subscription = _subscription;
    if (subscription == null || !await subscription.served) return null;
    return subscription.req;
  }

  Future<void> _onEvent(Nip01Event event) async {
    final message = await readMessage(_localSigner, event);
    if (message == null) return;

    final id = message['id'];
    if (id is! String) return;

    final error = message['error'];
    if (message['result'] == 'auth_url') {
      final url = httpsAuthUrl(error);
      final entry = _requests[id];
      if (url == null || entry == null) return;
      final pending = entry.pending;
      if (pending != null) {
        entry.pending = pending.withAuthUrl(url);
        _notifyPendingRequestsChange();
      }
      authCallback?.call(url);
      return;
    }

    final entry = _requests.remove(id);
    if (entry == null) return;
    if (entry.pending != null) _notifyPendingRequestsChange();

    if (error != null) {
      entry.completer.completeError(
        SignerRequestRejectedException(
          requestId: id,
          originalMessage: '$error',
        ),
      );
    } else {
      final result = message['result'];
      entry.completer.complete(result is String ? result : jsonEncode(result));
    }
  }

  void _notifyPendingRequestsChange() {
    if (_pendingRequestsController.isClosed) return;
    _pendingRequestsController.add(pendingRequests);
  }

  /// Sends [request] to the bunker, and completes with its result. A request
  /// with a [pending] description waits in [pendingRequests] meanwhile.
  Future<String> _send(BunkerRequest request, {PendingSignerRequest? pending}) {
    if (_closed) {
      return Future.error(
        SignerRequestFailedException(
          'The signer is disposed',
          requestId: request.id,
        ),
      );
    }
    final entry = _RemoteRequest(pending);
    _requests[request.id] = entry;
    if (pending != null) _notifyPendingRequestsChange();

    runThrottled(() async {
      final subscription = await _servedSubscription();
      if (subscription == null) {
        throw SignerRequestFailedException(
          'No relay took the subscription for the answer',
          requestId: request.id,
        );
      }
      final signedEvent = await signedRequestEvent(
        _localSigner,
        request,
        remotePubkey: _connection.remotePubkey,
      );
      // cancelled or disposed meanwhile: don't broadcast what nobody waits for
      if (!_requests.containsKey(request.id)) return;
      // dropped by every relay, or replaced by switchRelays, meanwhile
      if (!identical(subscription, _subscription?.req)) {
        throw SignerRequestFailedException(
          'The subscription for the answer ended before the request went out',
          requestId: request.id,
        );
      }
      entry.sent = true;
      // not awaiting the broadcast: the slowest relay's OK would delay a
      // response already received through a faster one
      _relayPublishes
          .publish(signedEvent, relays: _connection.relays)
          .done
          .then((outcomes) {
            if (!noRelayTook(outcomes)) return;
            _fail(
              request.id,
              SignerRequestFailedException(
                'No relay took the request',
                requestId: request.id,
                cause: outcomes,
              ),
            );
          });

      // holds the slot until the bunker answers
      await entry.completer.future;
    }).catchError(
      (Object error, StackTrace stackTrace) =>
          _fail(request.id, error, stackTrace),
    );

    return entry.completer.future;
  }

  /// [_send] for a request no [PendingSignerRequest] describes, which fails
  /// and frees its slot once [timeout] passes.
  Future<String> _sendWithin(BunkerRequest request, Duration timeout) {
    final timer = Timer(
      timeout,
      () => _fail(
        request.id,
        SignerRequestFailedException(
          'The bunker did not answer within $timeout',
          requestId: request.id,
        ),
      ),
    );
    return _send(request).whenComplete(timer.cancel);
  }

  /// Fails [requestId] with [error], unless it already completed.
  void _fail(String requestId, Object error, [StackTrace? stackTrace]) {
    final entry = _requests.remove(requestId);
    if (entry == null) return;
    if (entry.pending != null) _notifyPendingRequestsChange();
    entry.completer.completeError(error, stackTrace);
  }

  @override
  bool get canSign {
    return true;
  }

  @override
  Future<String> decryptNip04({
    required String ciphertext,
    required String senderPubkey,
  }) {
    final request = BunkerRequest(
      method: 'nip04_decrypt',
      params: [senderPubkey, ciphertext],
    );
    return _send(
      request,
      pending: PendingDecryptRequest.nip04(
        id: request.id,
        createdAt: DateTime.now(),
        signerPubkey: _publicKey,
        ciphertext: ciphertext,
        senderPubkey: senderPubkey,
      ),
    );
  }

  @override
  Future<String> decryptNip44({
    required String ciphertext,
    required String senderPubkey,
  }) {
    final request = BunkerRequest(
      method: 'nip44_decrypt',
      params: [senderPubkey, ciphertext],
    );
    return _send(
      request,
      pending: PendingDecryptRequest.nip44(
        id: request.id,
        createdAt: DateTime.now(),
        signerPubkey: _publicKey,
        ciphertext: ciphertext,
        senderPubkey: senderPubkey,
      ),
    );
  }

  @override
  Future<String> encryptNip04({
    required String plaintext,
    required String recipientPubkey,
  }) {
    final request = BunkerRequest(
      method: 'nip04_encrypt',
      params: [recipientPubkey, plaintext],
    );
    return _send(
      request,
      pending: PendingEncryptRequest.nip04(
        id: request.id,
        createdAt: DateTime.now(),
        signerPubkey: _publicKey,
        plaintext: plaintext,
        recipientPubkey: recipientPubkey,
      ),
    );
  }

  @override
  Future<String> encryptNip44({
    required String plaintext,
    required String recipientPubkey,
  }) {
    final request = BunkerRequest(
      method: 'nip44_encrypt',
      params: [recipientPubkey, plaintext],
    );
    return _send(
      request,
      pending: PendingEncryptRequest.nip44(
        id: request.id,
        createdAt: DateTime.now(),
        signerPubkey: _publicKey,
        plaintext: plaintext,
        recipientPubkey: recipientPubkey,
      ),
    );
  }

  @override
  String get publicKey => _publicKey;

  @override
  Future<Nip01Event> sign(Nip01Event event) async {
    if (event.pubkey != _publicKey) {
      throw ArgumentError.value(
        event.pubkey,
        'event.pubkey',
        'is not the pubkey of the signer, $_publicKey',
      );
    }

    final eventMap = {
      "kind": event.kind,
      "content": event.content,
      "tags": event.tags,
      "created_at": event.createdAt,
    };
    final request = BunkerRequest(
      method: 'sign_event',
      params: [jsonEncode(eventMap)],
    );

    final signedEventJson = await _send(
      request,
      pending: PendingSignRequest(
        id: request.id,
        createdAt: DateTime.now(),
        signerPubkey: _publicKey,
        event: event,
      ),
    );

    final signedEvent = _tryParseEvent(signedEventJson);
    if (signedEvent == null ||
        signedEvent.sig == null ||
        !signedEvent.hasValidId) {
      throw SignerRequestFailedException(
        'The bunker returned an invalid event',
        requestId: request.id,
        cause: signedEventJson,
      );
    }
    if (signedEvent.pubkey != _publicKey) {
      throw SignerRequestFailedException(
        'The bunker signed as ${signedEvent.pubkey} instead of $_publicKey',
        requestId: request.id,
      );
    }
    final verifier = this.verifier;
    if (verifier != null && !await verifier.verify(signedEvent)) {
      throw SignerRequestFailedException(
        'The bunker returned an invalid signature',
        requestId: request.id,
      );
    }
    return signedEvent;
  }

  static Nip01Event? _tryParseEvent(String json) {
    try {
      return Nip01Event.tryFromJson(jsonDecode(json));
    } on FormatException {
      return null;
    }
  }

  /// The relay urls of a switch_relays [answer], none for null, or null when
  /// it is neither a JSON list nor null.
  static List<RelayUrl>? _tryParseRelays(String answer) {
    try {
      return switch (jsonDecode(answer)) {
        null => const [],
        List relays =>
          relays.whereType<String>().map(RelayUrl.tryParse).nonNulls.toList(),
        _ => null,
      };
    } on FormatException {
      return null;
    }
  }

  /// Throws a [SignerRequestFailedException] when the bunker does not answer
  /// within [timeout].
  Future<String> ping({Duration timeout = const Duration(seconds: 10)}) =>
      _sendWithin(BunkerRequest(method: 'ping'), timeout);

  /// Returns the relays the remote signer moved to, or null if it keeps the
  /// current ones.
  ///
  /// Throws a [SignerRequestFailedException] when the remote signer does not
  /// answer within [timeout], or answers neither a list nor null.
  Future<List<RelayUrl>?> switchRelays({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final request = BunkerRequest(method: 'switch_relays');
    final response = await _sendWithin(request, timeout);

    final relays = _tryParseRelays(response);
    if (relays == null) {
      throw SignerRequestFailedException(
        'The bunker answered switch_relays with neither a list nor null',
        requestId: request.id,
        cause: response,
      );
    }
    if (relays.isEmpty) return null;

    final previousSubscription = _subscription;
    _connection = BunkerConnection(
      privateKey: _connection.privateKey,
      remotePubkey: _connection.remotePubkey,
      relays: relays,
    );
    _listen();
    await previousSubscription?.req.close();

    return relays;
  }

  Future<bool>? _logout;

  /// Ends the session on the bunker, then disposes this signer.
  ///
  /// Returns whether the bunker acknowledged within [timeout]. A [dispose]
  /// meanwhile waits for it, so the bunker still gets it. Delete the stored
  /// [connection] either way: NIP-46 makes `logout` a courtesy, and the
  /// bunker may still accept requests from its private key.
  Future<bool> logout({Duration timeout = const Duration(seconds: 10)}) =>
      _logout ??= _sendLogout(timeout);

  Future<bool> _sendLogout(Duration timeout) async {
    try {
      final result = await _sendWithin(
        BunkerRequest(method: 'logout'),
        timeout,
      );
      return result == 'ack';
    } on SignerRequestException {
      return false;
    } finally {
      await _close();
    }
  }

  @override
  Stream<List<PendingSignerRequest>> get pendingRequestsStream =>
      _pendingRequestsController.stream;

  @override
  List<PendingSignerRequest> get pendingRequests => [
    for (final request in _requests.values) ?request.pending,
  ];

  @override
  bool cancelRequest(String requestId) {
    if (_requests[requestId]?.pending == null) return false;

    _fail(requestId, SignerRequestCancelledException(requestId));
    return true;
  }

  @override
  Future<void> dispose() async {
    await _logout?.catchError((_) => false);
    await _close();
  }

  Future<void> _close() async {
    _closed = true;
    // the subscription closes, so no answer can come for them anymore
    for (final requestId in _requests.keys.toList()) {
      _fail(
        requestId,
        SignerRequestFailedException(
          'The signer was disposed before the bunker answered',
          requestId: requestId,
        ),
      );
    }
    cancelAllQueued();
    await _subscription?.req.close();
    await _pendingRequestsController.close();
  }
}
