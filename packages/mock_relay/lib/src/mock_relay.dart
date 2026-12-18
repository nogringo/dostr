import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_core/dostr_core.dart';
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

  /// false stores every EVENT without sending its OK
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

  /// called with every socket as it opens, before the AUTH challenge
  void Function(MockRelayClient client)? onConnect;

  /// called with every message first, true skips what the relay does with it
  bool Function(MockRelayClient client, List<dynamic> message)? onMessage;

  /// called with every EVENT the relay accepts
  void Function(Nip01Event event)? onEvent;

  final List<void Function(Nip01Event event)> _eventListeners = [];

  /// stored events, without the ephemeral ones and the replaced or deleted ones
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

  /// every message of [type] the relay received, on any socket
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

  /// distinct REQ ids each open socket sent, refused ones included
  int get totalRequestedSubscriptionCount => openClients.fold(
    0,
    (count, client) => count + client.requestedIds.length,
  );

  /// open sockets authenticated as [pubkey]
  int connectionsAuthenticatedAs(String pubkey) =>
      openClients.where((client) => client.authenticatedAs == pubkey).length;

  /// open sockets that sent a REQ for [subscriptionId]
  int connectionsThatRequested(String subscriptionId) => openClients
      .where((client) => client.requestedIds.contains(subscriptionId))
      .length;

  /// live subscriptions of the open sockets authenticated as [pubkey]
  Set<String> subscriptionsAuthenticatedAs(String pubkey) => {
    for (final client in openClients)
      if (client.authenticatedAs == pubkey) ...client.subscriptions.keys,
  };

  /// REQ ids sent on open sockets not authenticated as [pubkey], served or not
  Set<String> subscriptionsRequestedOutside(String pubkey) => {
    for (final client in openClients)
      if (client.authenticatedAs != pubkey) ...client.requestedIds,
  };

  /// ids of the EVENTs sent on sockets authenticated as [pubkey], open or not.
  /// A bound socket sends before its AUTH is accepted, so it still counts.
  Set<String> eventsAuthenticatedAs(String pubkey) =>
      _sentOn(clients.where((c) => c.authenticatedAs == pubkey), 'EVENT');

  Set<String> eventsNotAuthenticatedAs(String pubkey) =>
      _sentOn(clients.where((c) => c.authenticatedAs != pubkey), 'EVENT');

  /// subscription ids of the NEG-OPENs sent on sockets authenticated as
  /// [pubkey], open or not, like [eventsAuthenticatedAs]
  Set<String> negOpensAuthenticatedAs(String pubkey) =>
      _sentOn(clients.where((c) => c.authenticatedAs == pubkey), 'NEG-OPEN');

  Set<String> negOpensNotAuthenticatedAs(String pubkey) =>
      _sentOn(clients.where((c) => c.authenticatedAs != pubkey), 'NEG-OPEN');

  Set<String> _sentOn(Iterable<MockRelayClient> sockets, String type) => {
    for (final client in sockets)
      for (final message in client.receivedOfType(type))
        type == 'EVENT' ? message[1]['id'] as String : message[1] as String,
  };

  /// stored events that match [filter], without its limit
  List<Nip01Event> matchingEvents(Filter filter) =>
      events.where(filter.matches).toList();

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
    _server = await _bind();
    _server!.listen(_onHttpRequest);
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

  static int _reservePort() {
    while (true) {
      final port = 20000 + _random.nextInt(40000);
      if (_reservedPorts.add(port)) return port;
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

  /// Stores [event] by the NIP-01 and NIP-09 rules, and sends it to every
  /// matching subscription unless a newer version of it is already stored.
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

  /// false when [event] loses to a stored version of it
  bool _store(Nip01Event event) {
    if (EventKindClassification.isEphemeralKind(event.kind)) return true;
    if (event.kind == 5) _delete(event);
    if (EventKindClassification.isReplaceableKind(event.kind)) {
      final current = events
          .where((stored) => _sameAddress(stored, event))
          .firstOrNull;
      if (current != null) {
        if (!_replaces(event, current)) return false;
        events.remove(current);
      }
    }
    events.add(event);
    return true;
  }

  /// NIP-09, and NIP-59 for gift wraps: their recipient deletes them
  void _delete(Nip01Event deletion) {
    final ids = deletion.getTags('e').toSet();
    events.removeWhere(
      (event) =>
          ids.contains(event.id) &&
          (event.pubkey == deletion.pubkey ||
              (event.kind == 1059 &&
                  event.getFirstTag('p') == deletion.pubkey)),
    );
  }

  static bool _sameAddress(Nip01Event a, Nip01Event b) =>
      a.pubkey == b.pubkey &&
      a.kind == b.kind &&
      (!EventKindClassification.isAddressableKind(a.kind) ||
          (a.dTag ?? '') == (b.dTag ?? ''));

  /// NIP-01: the newer wins, the lower id on a tie
  static bool _replaces(Nip01Event incoming, Nip01Event current) {
    if (incoming.createdAt != current.createdAt) {
      return incoming.createdAt > current.createdAt;
    }
    return incoming.id.compareTo(current.id) < 0;
  }

  Future<void> _onHttpRequest(HttpRequest request) async {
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
    if (delay != null) await Future.delayed(delay);
    final socket = await WebSocketTransformer.upgrade(request);
    final client = MockRelayClient._(socket, 'challenge-${clients.length}');
    clients.add(client);
    socket.listen(
      (data) => _onData(client, data),
      onDone: () => client.closed = true,
      onError: (_) => client.closed = true,
    );
    onConnect?.call(client);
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
    final max = maxMessageLength;
    if (max != null && utf8.encode(data as String).length > max) {
      oversizedMessages++;
      await client.close(WebSocketStatus.messageTooBig, 'message too big');
      return;
    }
    final Object? message;
    try {
      message = jsonDecode(data as String);
    } on FormatException {
      return;
    }
    if (message is List && message.isNotEmpty) _onMessage(client, message);
  }

  void _onMessage(MockRelayClient client, List<dynamic> message) {
    client.received.add(message);
    if (onMessage?.call(client, message) ?? false) return;
    switch (message[0]) {
      case 'EVENT':
        _onEvent(client, Nip01Event.fromJson(message[1]));
      case 'REQ':
        _onReq(client, message[1] as String, [
          for (final filter in message.skip(2))
            if (filter is Map<String, dynamic>) Filter.fromJson(filter),
        ]);
      case 'CLOSE':
        client.subscriptions.remove(message[1]);
      case 'AUTH':
        _onAuth(client, Nip01Event.fromJson(message[1]));
      case 'NEG-OPEN':
        _onNegOpen(
          client,
          message[1] as String,
          Filter.fromJson(message[2] as Map),
          message[3] as String,
        );
      case 'NEG-MSG':
        _onNegMsg(client, message[1] as String, message[2] as String);
      case 'NEG-CLOSE':
        client.negotiations.remove(message[1]);
    }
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
    if (events.any((stored) => stored.id == event.id)) {
      client.send(['OK', event.id, true, 'duplicate: already have this event']);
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
                event.getFirstTag('relay') == url
            ? null
            : 'invalid: bad AUTH');
    if (invalid == null) {
      client.authenticatedAs = event.pubkey;
      acceptedAuths++;
    }
    client.send(['OK', event.id, invalid == null, invalid ?? '']);
  }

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

  /// A response that is only the version byte means the relay has nothing
  /// left to say: it is not sent, and the client ends the session.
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
      if (response.length <= 1) return;
      negentropyAnswers++;
      client.send(['NEG-MSG', id, NegentropyEncoder.bytesToHex(response)]);
    } catch (e) {
      client.send(['NEG-ERR', id, '$e']);
    }
  }

  List<Nip01Event> _matching(List<Filter> filters) {
    final found = <String, Nip01Event>{};
    for (final filter in filters) {
      var matching = matchingEvents(filter)
        ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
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

  /// ids of every REQ this socket sent, refused ones included
  Set<String> get requestedIds => {
    for (final message in receivedOfType('REQ')) message[1] as String,
  };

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
