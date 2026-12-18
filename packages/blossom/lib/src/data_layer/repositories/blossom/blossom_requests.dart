import 'dart:convert';

import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:http/http.dart' as http;

import '../../../domain_layer/entities/blossom_authorization.dart';
import '../../../domain_layer/entities/blossom_payment.dart';
import '../../../domain_layer/entities/http_request_exception.dart';
import '../../../domain_layer/entities/operation_abort.dart';
import '../../http/blossom_http.dart';

const _isWeb = bool.fromEnvironment('dart.library.js_interop');

/// how long what a server said it supports is believed
const _featuresLifetime = Duration(hours: 1);

/// base64url without padding [BUD-11]
String _authHeader(Nip01Event event) =>
    'Nostr ${base64Url.encode(utf8.encode(event.toJsonString())).replaceAll('=', '')}';

/// the HTTP methods a comma separated [header] lists, in uppercase
Set<String> _methods(String? header) => {
  for (final method in (header ?? '').split(','))
    if (method.trim().isNotEmpty) method.trim().toUpperCase(),
};

/// Whether a server refused the request's authorization, or the lack of one.
/// BUD-11 says 401 and some servers say 403. Whether a replay could change
/// anything is for [BlossomAuthorization.onRefusal] to say.
/// Whether a refusal says the server is busy or broken for now, rather than
/// what it supports.
bool _mayPass(HttpRequestException refusal) =>
    refusal.statusCode == 429 ||
    (refusal.statusCode >= 500 && refusal.statusCode != 501);

bool _isAuthRefusal(Object error) =>
    error is HttpRequestException &&
    (error.statusCode == 401 || error.statusCode == 403);

/// What to send [serverUrl] before it refuses: the upfront event, or the one
/// an earlier refusal from that same server already signed.
Nip01Event? _initial(BlossomAuthorization authorization, String serverUrl) =>
    authorization.upfront ?? authorization.resolvedFor(serverUrl);

Uri serverEndpoint(BlossomServerUrl serverUrl, String path) =>
    Uri.parse('$serverUrl/$path');

/// `/<sha256>` on [serverUrl], the hash in lowercase as the paths want it
Uri blobEndpoint(BlossomServerUrl serverUrl, String sha256) =>
    serverEndpoint(serverUrl, sha256.toLowerCase());

/// what `HEAD /upload` is told of the blob an upload would send [BUD-06]
Map<String, String> uploadCheckHeaders({
  required String sha256,
  required int contentLength,
  String? contentType,
}) => {
  'X-SHA-256': sha256.toLowerCase(),
  'X-Content-Length': '$contentLength',
  'X-Content-Type': ?contentType,
};

/// the status a server answered [error] with, null when no answer came back
int? statusCodeOf(Object error) =>
    error is HttpRequestException ? error.statusCode : null;

/// the human readable explanation a server may give with an error [BUD-01]
String? reasonOf(Object error) =>
    error is HttpRequestException ? error.headers['x-reason'] : null;

/// What one request to one server proves itself with: its authorization, and
/// the proof of a payment once the server asked for one.
class BlossomCredentials {
  final BlossomAuthorization _authorization;
  final BlossomServerUrl _serverUrl;

  /// null when a refusal for want of payment is final
  final BlossomPaymentHandler? _paymentHandler;

  Nip01Event? _authEvent;
  BlossomPayment? _payment;
  bool _authorizedAgain = false;

  BlossomCredentials(this._authorization, this._serverUrl, this._paymentHandler)
    : _authEvent = _initial(_authorization, _serverUrl);

  Map<String, String> get headers => {
    if (_authEvent case final event?) 'Authorization': _authHeader(event),
    if (_payment case final payment?) payment.header: payment.proof,
  };

  /// Whether the request [error] refused may be sent again, with another
  /// authorization or with a payment. Each is tried once.
  ///
  /// [paying] names the request a payment is for when it is not the one
  /// refused: a `HEAD` says what the request that follows costs [BUD-07].
  Future<bool> renewAfter(
    Object error, {
    ({String method, Uri url})? paying,
  }) async {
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
        method: paying?.method ?? error.method,
        url: paying?.url ?? error.uri,
        cashu: cashu,
        lightning: lightning,
        reason: error.headers['x-reason'],
      ),
    );
    return _payment != null;
  }
}

/// What every request to one server goes through: the credentials it is sent
/// again with once the server asked for them, and what the server said it
/// supports.
class BlossomRequests {
  final BlossomHttp _http;
  final BlossomPaymentHandler? _paymentHandler;

  /// the methods each server said it supports on an endpoint, and when
  final Map<(BlossomServerUrl, String), ({DateTime asked, Set<String> methods})>
  _supported = {};

  /// [paymentHandler] pays a server that answers 402 [BUD-07]. Without one,
  /// such a server refused the request.
  BlossomRequests(this._http, this._paymentHandler);

  /// [pays] is false for a request that only asks, such as a HEAD: a 402
  /// there says the request that follows wants paying [BUD-07].
  BlossomCredentials credentials(
    BlossomAuthorization authorization,
    BlossomServerUrl serverUrl, {
    bool pays = true,
  }) => BlossomCredentials(
    authorization,
    serverUrl,
    pays ? _paymentHandler : null,
  );

  /// Sends, and sends again when the server refused the request and the
  /// authorization has another event to offer, or the payment handler paid.
  Future<T> withRetries<T>(
    BlossomAuthorization authorization,
    BlossomServerUrl serverUrl,
    OperationAbort abort,
    Future<T> Function(Map<String, String> credentials) send, {
    bool pays = true,
  }) async {
    abort.throwIfAborted();
    final sent = credentials(authorization, serverUrl, pays: pays);
    while (true) {
      try {
        return await send(sent.headers);
      } catch (e) {
        if (!await sent.renewAfter(e)) rethrow;
        abort.throwIfAborted();
      }
    }
  }

  /// The HTTP methods [serverUrl] says it supports on `/<sha256>` [BUD-01],
  /// none when it does not answer the question, as a server older than
  /// BUD-13 does not.
  Future<Set<String>> blobMethodsOf(
    BlossomServerUrl serverUrl,
    String sha256,
    OperationAbort abort,
  ) =>
      _methodsOf(serverUrl, '<sha256>', blobEndpoint(serverUrl, sha256), abort);

  /// The HTTP methods [serverUrl] says it supports on `/[endpoint]`, such as
  /// `upload` [BUD-01], none when it does not answer the question.
  Future<Set<String>> endpointMethodsOf(
    BlossomServerUrl serverUrl,
    String endpoint,
    OperationAbort abort,
  ) => _methodsOf(
    serverUrl,
    endpoint,
    serverEndpoint(serverUrl, endpoint),
    abort,
  );

  /// What [serverUrl] answers `OPTIONS [url]` with, believed for
  /// [_featuresLifetime] under [endpoint], the name every url of that
  /// endpoint shares. A server that gave no answer, or one that says it is
  /// busy or broken (429, 5xx but 501), is asked again the next time.
  Future<Set<String>> _methodsOf(
    BlossomServerUrl serverUrl,
    String endpoint,
    Uri url,
    OperationAbort abort,
  ) async {
    final known = _supported[(serverUrl, endpoint)];
    if (known != null &&
        DateTime.now().difference(known.asked) < _featuresLifetime) {
      return known.methods;
    }

    abort.throwIfAborted();
    Set<String> methods;
    try {
      final response = await _http.options(
        url: url,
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
    } on HttpRequestException catch (refusal) {
      if (_mayPass(refusal)) return const {};
      methods = const {};
    } catch (_) {
      // no answer says nothing about the server, so it is asked again
      return const {};
    }
    _supported[(serverUrl, endpoint)] = (
      asked: DateTime.now(),
      methods: methods,
    );
    return methods;
  }
}
