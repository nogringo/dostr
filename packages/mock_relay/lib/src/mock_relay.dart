import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_event_store/rules.dart';
import 'package:dostr_nip77/dostr_nip77.dart'
    show NegentropyEncoder, NegentropyItem, prepareNegentropyItems;

/// A NIP-01, NIP-42 and NIP-77 relay on a local port. It checks the id and
/// the signature of what a client sends, not of the events a test gives it.
class MockRelay {
  MockRelay({
    this.name,
    int? port,
    this.requireAuthForRequests = false,
    this.requireAuthForEvents = false,
    this.requireAuthForNegentropy = false,
    this.challengeOnConnect,
    this.answerRequests = true,
    this.answerEvents = true,
    this.answerAuth = true,
    this.rejectEventsWith,
    this.closeRequestsWith,
    this.refuseNegentropyWithClosed = false,
    this.maxSubscriptions,
    this.maxMessageLength,
    this.silenceNegentropyAfter,
    this.verifySignature = _hasBip340Signature,
  }) : _port = port;

  static final Random _random = Random.secure();
  static final Set<int> _reservedPorts = {};

  /// shows in [toString], to tell relays apart in failure messages
  final String? name;

  /// REQs on a connection that did not authenticate get a CLOSED auth-required
  bool requireAuthForRequests;

  /// EVENTs on a connection that did not authenticate get an OK auth-required
  bool requireAuthForEvents;

  /// NEG-OPENs on a connection that did not authenticate are refused
  bool requireAuthForNegentropy;

  /// Sends the AUTH challenge as soon as a socket opens. Null does when one of
  /// the requireAuth flags is set, and false sends it with each auth-required
  /// refusal instead.
  bool? challengeOnConnect;

  /// false leaves every REQ unanswered: no stored event and no EOSE
  bool answerRequests;

  /// false stores every EVENT without sending its OK, and leaves one it
  /// already has without its OK too
  bool answerEvents;

  /// false leaves every AUTH without its OK
  bool answerAuth;

  /// refuses EVENTs with this message
  String? rejectEventsWith;

  /// answers every REQ with a CLOSED carrying this message
  String? closeRequestsWith;

  /// refuses a NEG-OPEN with a CLOSED instead of a NEG-ERR. NIP-77 only names
  /// NEG-ERR, but relays that gate it behind NIP-42 often refuse it like a REQ.
  bool refuseNegentropyWithClosed;

  /// refuses a REQ past this many open on one socket, like strfry: with a
  /// NOTICE that names no subscription. [relayInfo] publishes it
  int? maxSubscriptions;

  /// closes the socket with a 1009 on a message longer than this many UTF-8
  /// bytes, without reading it. [relayInfo] publishes it
  int? maxMessageLength;

  /// how many NEG-MSGs are answered before the relay goes quiet, the way a
  /// relay that stalls in the middle of a reconciliation does. Null answers all
  int? silenceNegentropyAfter;

  /// REQs refused for [maxSubscriptions]
  int refusedRequests = 0;

  /// messages refused for [maxMessageLength]
  int oversizedMessages = 0;

  /// AUTHs the relay accepted, on any socket, open or not
  int acceptedAuths = 0;

  /// NEG-MSGs the relay sent back, across every session
  int negentropyAnswers = 0;

  /// Whether the sig of an EVENT or an AUTH a client sent is its author's,
  /// BIP-340 by default. An event whose id is not the hash of its payload is
  /// refused before this is asked.
  bool Function(Nip01Event event) verifySignature;

  /// called with every message first, true skips what the relay does with it,
  /// the NOTICE that answers one it cannot read included
  bool Function(MockRelayClient client, List<dynamic> message)? onMessage;

  /// called with every EVENT the relay accepts
  void Function(Nip01Event event)? onEvent;

  final List<void Function(Nip01Event event)> _eventListeners = [];

  /// stored events, without the ephemeral ones and the replaced or deleted
  /// ones. One that expired is not served, and goes when the next EVENT comes.
  final List<Nip01Event> events = [];

  /// every socket that ever connected, open or not
  final List<MockRelayClient> clients = [];

  int? _port;
  HttpServer? _server;
  Duration? _delayResponse;
  Duration? _delayConnection;

  /// Known before [start], so a client can be pointed at a relay that is not
  /// up yet. It stays the same across restarts: [start] throws a
  /// [SocketException] when the port is taken.
  RelayUrl get url =>
      RelayUrl.parse('ws://127.0.0.1:${_port ??= _reservePort()}');

  Iterable<MockRelayClient> get openClients => clients.where((c) => !c.closed);

  /// the NIP-11 document served to a GET that accepts `application/nostr+json`
  Map<String, dynamic> get relayInfo {
    final limitation = {
      'max_subscriptions': ?maxSubscriptions,
      'max_message_length': ?maxMessageLength,
    };
    return {'name': ?name, if (limitation.isNotEmpty) 'limitation': limitation};
  }

  /// every message of [type] the relay could read, on any socket
  List<List<dynamic>> received(String type) => [
    for (final client in clients) ...client.receivedOfType(type),
  ];

  /// every EVENT the relay received, refused ones included
  List<Nip01Event> get receivedEvents => [
    for (final message in received('EVENT')) Nip01Event.fromJson(message[1]),
  ];

  /// subscription ids of every NEG-OPEN the relay received, refused ones
  /// included
  List<String> get receivedNegOpens => [
    for (final message in received('NEG-OPEN')) message[1] as String,
  ];

  int get activeSubscriptionCount => openClients.fold(
    0,
    (count, client) => count + client.subscriptions.length,
  );

  /// open sockets authenticated as [pubkey]
  int connectionsAuthenticatedAs(String pubkey) =>
      openClients.where((client) => client.authenticatedAs == pubkey).length;

  /// subscription ids of the NEG-OPENs sent on sockets authenticated as
  /// [pubkey], open or not. A bound socket sends before its AUTH is accepted,
  /// so it still counts.
  Set<String> negOpensAuthenticatedAs(String pubkey) =>
      _negOpensOn(clients.where((c) => c.authenticatedAs == pubkey));

  Set<String> negOpensNotAuthenticatedAs(String pubkey) =>
      _negOpensOn(clients.where((c) => c.authenticatedAs != pubkey));

  Set<String> _negOpensOn(Iterable<MockRelayClient> sockets) => {
    for (final client in sockets)
      for (final message in client.receivedOfType('NEG-OPEN'))
        message[1] as String,
  };

  /// stored events that match [filter] and did not expire, without its limit
  List<Nip01Event> matchingEvents(Filter filter) {
    final now = _now();
    return events
        .where((event) => filter.matches(event) && !isExpired(event, now))
        .toList();
  }

  /// Stores [events] and listens. [delayResponse] holds every message the
  /// relay receives and [delayConnection] every handshake, until the next
  /// start.
  Future<void> start({
    Iterable<Nip01Event> events = const [],
    Duration? delayResponse,
    Duration? delayConnection,
  }) async {
    events.forEach(_store);
    _delayResponse = delayResponse;
    _delayConnection = delayConnection;
    final server = _server = await _bind();
    server.listen((request) => _onHttpRequest(server, request));
  }

  // no other port when this one is taken: a client may already hold [url]
  Future<HttpServer> _bind() async {
    final server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      _port ?? 0,
    );
    _port = server.port;
    return server;
  }

  // below the ports an OS gives on its own, from 32768 on Linux, so a relay
  // started on port 0 never holds one
  static int _reservePort() {
    while (true) {
      final port = 20000 + _random.nextInt(12768);
      if (_reservedPorts.add(port) && !_isListenedOn(port)) return port;
    }
  }

  /// by another test isolate or another process, which [_reservedPorts]
  /// does not know of
  static bool _isListenedOn(int port) {
    try {
      RawSynchronousSocket.connectSync(
        InternetAddress.loopbackIPv4,
        port,
      ).closeSync();
      return true;
    } on SocketException {
      return false;
    }
  }

  Future<void> stop() async {
    // stops accepting first: a client reconnecting on its own between the two
    // would survive the stop
    await _server?.close(force: true);
    _server = null;
    await dropConnections();
  }

  /// Closes every open socket and keeps accepting new ones.
  Future<void> dropConnections() async {
    await Future.wait([for (final client in openClients) client.close()]);
  }

  /// Calls [listener] with every EVENT the relay accepts, whatever [onEvent]
  /// is set to.
  void addEventListener(void Function(Nip01Event event) listener) =>
      _eventListeners.add(listener);

  void sendToAll(List<dynamic> message) {
    for (final client in openClients) {
      client.send(message);
    }
  }

  /// Stores [event] by the NIP-01, NIP-09 and NIP-40 rules, and sends it to
  /// every matching subscription unless it is already stored, it expired, a
  /// newer version of it is stored or a stored kind 5 deletes it.
  void publish(Nip01Event event) {
    if (!_store(event)) return;
    for (final client in openClients) {
      for (final subscription in client.subscriptions.entries) {
        if (subscription.value.any((filter) => filter.matches(event))) {
          client.send(['EVENT', subscription.key, event.toJson()]);
        }
      }
    }
  }

  /// false when [event] is already stored, expired, or loses to a stored
  /// version of it or to a deletion
  bool _store(Nip01Event event) {
    if (_outdated(event) != null || _isStored(event)) return false;
    if (EventKindClassification.isEphemeralKind(event.kind)) return true;
    events.remove(_versionOf(event));
    events.add(event);
    events.removeWhere((stored) => _deletes(event, stored));
    return true;
  }

  /// why [event] loses to the clock or to what is stored, null when it does
  /// not. NIP-40: a stored event that expired no longer counts, so it goes.
  String? _outdated(Nip01Event event) {
    final now = _now();
    if (isExpired(event, now)) return 'invalid: event expired';
    if (EventKindClassification.isEphemeralKind(event.kind)) return null;
    events.removeWhere((stored) => isExpired(stored, now));
    if (events.any((stored) => _deletes(stored, event))) {
      return 'deleted: user requested deletion';
    }
    final current = _versionOf(event);
    return current == null || current.id == event.id || replaces(event, current)
        ? null
        : 'replaced: have newer event';
  }

  bool _isStored(Nip01Event event) =>
      events.any((stored) => stored.id == event.id);

  static int _now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  /// the stored version of the address of [event], if it has one
  Nip01Event? _versionOf(Nip01Event event) {
    final address = addressOf(event);
    if (address == null) return null;
    return events.where((stored) => addressOf(stored) == address).firstOrNull;
  }

  /// NIP-09, and NIP-59 for gift wraps: their recipient deletes them. An `a`
  /// tag deletes the versions up to the created_at of [deletion].
  static bool _deletes(Nip01Event deletion, Nip01Event target) =>
      deletion.kind == 5 &&
      ((deletion.getTags('e').contains(target.id) &&
              canDelete(deletion, target)) ||
          (target.createdAt <= deletion.createdAt &&
              deletedAddresses(deletion).contains(addressOf(target))));

  Future<void> _onHttpRequest(HttpServer server, HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      final accept = request.headers[HttpHeaders.acceptHeader] ?? const [];
      if (accept.any((value) => value.contains('application/nostr+json'))) {
        request.response
          ..headers.contentType = ContentType('application', 'nostr+json')
          ..write(jsonEncode(relayInfo));
      } else {
        request.response.statusCode = HttpStatus.badRequest;
      }
      await request.response.close();
      return;
    }
    final delay = _delayConnection;
    if (delay != null) {
      await Future.delayed(delay);
      // stopped meanwhile: the connection went with the server
      if (!identical(_server, server)) return;
    }
    final socket = await WebSocketTransformer.upgrade(request);
    final client = MockRelayClient._(socket, 'challenge-${clients.length}');
    clients.add(client);
    socket.listen(
      (data) => _onData(client, data),
      onDone: () => client.closed = true,
      onError: (_) => client.closed = true,
    );
    if (_challengesOnConnect) client.send(['AUTH', client.challenge]);
  }

  bool get _challengesOnConnect =>
      challengeOnConnect ??
      (requireAuthForRequests ||
          requireAuthForEvents ||
          requireAuthForNegentropy);

  Future<void> _onData(MockRelayClient client, dynamic data) async {
    final delay = _delayResponse;
    if (delay != null) await Future.delayed(delay);
    if (data is! String) return _refuse(client, 'binary frame');
    final max = maxMessageLength;
    if (max != null && utf8.encode(data).length > max) {
      oversizedMessages++;
      await client.close(WebSocketStatus.messageTooBig, 'message too big');
      return;
    }
    final Object? message;
    try {
      message = jsonDecode(data);
    } on FormatException {
      return _refuse(client, data);
    }
    if (message is! List || message.isEmpty) return _refuse(client, data);
    _onMessage(client, message);
  }

  void _refuse(MockRelayClient client, String message) =>
      client.send(['NOTICE', 'ERROR: bad msg: $message']);

  void _onMessage(MockRelayClient client, List<dynamic> message) {
    final handle = _handler(client, message);
    if (handle != null) client.received.add(message);
    if (onMessage?.call(client, message) ?? false) return;
    if (handle == null) return _refuse(client, jsonEncode(message));
    handle();
  }

  /// what the relay does with [message], null when it cannot read it
  void Function()? _handler(MockRelayClient client, List<dynamic> message) {
    switch (message) {
      case ['EVENT', final json, ...]:
        final event = Nip01Event.tryFromJson(json);
        if (event != null) return () => _onEvent(client, event);
      case ['REQ', final String id, ...final rest]:
        final filters = rest.map(Filter.tryFromJson).nonNulls.toList();
        if (filters.isNotEmpty && filters.length == rest.length) {
          return () => _onReq(client, id, filters);
        }
      case ['CLOSE', final String id, ...]:
        return () => client.subscriptions.remove(id);
      case ['AUTH', final json, ...]:
        final event = Nip01Event.tryFromJson(json);
        if (event != null) return () => _onAuth(client, event);
      case ['NEG-OPEN', final String id, final json, final String payload, ...]:
        final filter = Filter.tryFromJson(json);
        if (filter != null) {
          return () => _onNegOpen(client, id, filter, payload);
        }
      case ['NEG-MSG', final String id, final String payload, ...]:
        return () => _onNegMsg(client, id, payload);
      case ['NEG-CLOSE', final String id, ...]:
        return () => client.negotiations.remove(id);
    }
    return null;
  }

  void _challengeWithRefusal(MockRelayClient client) {
    if (!_challengesOnConnect) client.send(['AUTH', client.challenge]);
  }

  static bool _hasBip340Signature(Nip01Event event) {
    final sig = event.sig;
    return sig != null &&
        Bip340.verify(
          message: event.id,
          signature: sig,
          publicKey: event.pubkey,
        );
  }

  /// why the relay refuses [event] whatever its settings, null when it is
  /// the event its author signed
  String? _invalid(Nip01Event event) {
    if (!event.hasValidId) return 'invalid: bad event id';
    if (!verifySignature(event)) return 'invalid: bad signature';
    return null;
  }

  void _onEvent(MockRelayClient client, Nip01Event event) {
    final invalid = _invalid(event);
    if (invalid != null) {
      client.send(['OK', event.id, false, invalid]);
      return;
    }
    if (requireAuthForEvents && client.authenticatedAs == null) {
      _challengeWithRefusal(client);
      client.send(['OK', event.id, false, 'auth-required: authenticate first']);
      return;
    }
    final reason = rejectEventsWith;
    if (reason != null) {
      client.send(['OK', event.id, false, reason]);
      return;
    }
    final outdated = _outdated(event);
    if (outdated != null) {
      client.send(['OK', event.id, false, outdated]);
      return;
    }
    if (_isStored(event)) {
      if (answerEvents) {
        client.send([
          'OK',
          event.id,
          true,
          'duplicate: already have this event',
        ]);
      }
      return;
    }
    if (answerEvents) client.send(['OK', event.id, true, '']);
    publish(event);
    onEvent?.call(event);
    for (final listener in _eventListeners) {
      listener(event);
    }
  }

  void _onReq(MockRelayClient client, String id, List<Filter> filters) {
    final closeReason = closeRequestsWith;
    if (closeReason != null) {
      client.send(['CLOSED', id, closeReason]);
      return;
    }
    if (requireAuthForRequests && client.authenticatedAs == null) {
      _challengeWithRefusal(client);
      client.send(['CLOSED', id, 'auth-required: authenticate first']);
      return;
    }
    final max = maxSubscriptions;
    if (max != null &&
        !client.subscriptions.containsKey(id) &&
        client.subscriptions.length >= max) {
      refusedRequests++;
      client.send(['NOTICE', 'ERROR: too many concurrent REQs']);
      return;
    }
    client.subscriptions[id] = filters;
    if (client.subscriptions.length > client.mostSubscriptions) {
      client.mostSubscriptions = client.subscriptions.length;
    }
    if (!answerRequests) return;
    for (final event in _matching(filters)) {
      client.send(['EVENT', id, event.toJson()]);
    }
    client.send(['EOSE', id]);
  }

  void _onAuth(MockRelayClient client, Nip01Event event) {
    if (!answerAuth) return;
    final invalid =
        _invalid(event) ??
        (event.kind == 22242 &&
                event.getFirstTag('challenge') == client.challenge &&
                event.getFirstTag('relay') == url &&
                _isRecent(event)
            ? null
            : 'invalid: bad AUTH');
    if (invalid == null) {
      client.authenticatedAs = event.pubkey;
      acceptedAuths++;
    }
    client.send(['OK', event.id, invalid == null, invalid ?? '']);
  }

  /// NIP-42: within about ten minutes of now
  static bool _isRecent(Nip01Event event) =>
      (_now() - event.createdAt).abs() <= 600;

  void _onNegOpen(
    MockRelayClient client,
    String id,
    Filter filter,
    String payload,
  ) {
    if (requireAuthForNegentropy && client.authenticatedAs == null) {
      _challengeWithRefusal(client);
      const reason = 'auth-required: authenticate first';
      client.send(
        refuseNegentropyWithClosed
            ? ['CLOSED', id, reason]
            : ['NEG-ERR', id, reason],
      );
      return;
    }
    final items = client.negotiations[id] = prepareNegentropyItems([
      for (final event in matchingEvents(filter))
        NegentropyItem.fromHex(timestamp: event.createdAt, idHex: event.id),
    ]);
    _answerNegentropy(client, id, payload, items);
  }

  void _onNegMsg(MockRelayClient client, String id, String payload) {
    final items = client.negotiations[id];
    if (items == null) {
      client.send(['NEG-ERR', id, 'closed: no negotiation is open under it']);
      return;
    }
    _answerNegentropy(client, id, payload, items);
  }

  /// A response that is only the version byte is sent too: it is what tells
  /// the client that every range it sent matches.
  void _answerNegentropy(
    MockRelayClient client,
    String id,
    String payload,
    List<NegentropyItem> items,
  ) {
    final limit = silenceNegentropyAfter;
    if (limit != null && negentropyAnswers >= limit) return;
    try {
      final response = NegentropyEncoder.respond(
        NegentropyEncoder.hexToBytes(payload),
        items,
      );
      negentropyAnswers++;
      client.send(['NEG-MSG', id, NegentropyEncoder.bytesToHex(response)]);
    } catch (e) {
      client.send(['NEG-ERR', id, '$e']);
    }
  }

  List<Nip01Event> _matching(List<Filter> filters) {
    final found = <String, Nip01Event>{};
    for (final filter in filters) {
      var matching = matchingEvents(filter)..sort(newestFirst);
      final limit = filter.limit;
      if (limit != null) matching = matching.take(limit).toList();
      for (final event in matching) {
        found[event.id] = event;
      }
    }
    return found.values.toList();
  }

  @override
  String toString() => 'MockRelay(${name ?? url})';
}

/// One socket a client opened on a [MockRelay].
class MockRelayClient {
  MockRelayClient._(this._socket, this.challenge);

  final WebSocket _socket;
  final String challenge;

  /// pubkey of the AUTH the relay accepted on this socket
  String? authenticatedAs;

  bool closed = false;

  /// live subscriptions, by subscription id
  final Map<String, List<Filter>> subscriptions = {};

  /// the most [subscriptions] this socket ever held at once
  int mostSubscriptions = 0;

  /// what each open NIP-77 negotiation reconciles against, by subscription
  /// id: the stored events its filter matched when it opened
  final Map<String, List<NegentropyItem>> negotiations = {};

  final List<List<dynamic>> received = [];

  List<List<dynamic>> receivedOfType(String type) =>
      received.where((message) => message[0] == type).toList();

  void send(List<dynamic> message) {
    if (closed) return;
    try {
      _socket.add(jsonEncode(message));
    } on StateError {
      // a handler can still run after the socket closed under it
    }
  }

  Future<void> close([int? code, String? reason]) async {
    closed = true;
    await _socket.close(code, reason);
  }
}
