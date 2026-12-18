import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../../domain_layer/entities/blossom_blob_too_large_exception.dart';
import '../../domain_layer/entities/http_request_exception.dart';
import 'body_upload.dart';

/// how much of the body of a refusal is read: it explains the refusal to a
/// person, and a server could send one without end
const _refusalBodyLimit = 64 * 1024;

bool _isSuccessStatus(int statusCode) => statusCode >= 200 && statusCode < 300;

HttpRequestException _failure(String method, http.Response response, Uri url) =>
    HttpRequestException(
      method: method,
      statusCode: response.statusCode,
      body: _bodyText(response),
      uri: url,
      headers: response.headers,
    );

/// [body], failing with [tooLarge] once it holds more than [maxBytes], which
/// stops reading it
Stream<List<int>> _atMost(
  Stream<List<int>> body,
  int maxBytes,
  Object Function() tooLarge,
) async* {
  var received = 0;
  await for (final chunk in body) {
    received += chunk.length;
    if (received > maxBytes) throw tooLarge();
    yield chunk;
  }
}

/// a body whose bytes do not match its charset must not hide the error
String _bodyText(http.Response response) {
  try {
    return response.body;
  } on FormatException {
    return utf8.decode(response.bodyBytes, allowMalformed: true);
  }
}

class UploadProgress {
  final int sentBytes;
  final int totalBytes;
  final bool isComplete;
  final http.Response? response;

  const UploadProgress({
    required this.sentBytes,
    required this.totalBytes,
    this.isComplete = false,
    this.response,
  });

  double get progress => totalBytes > 0 ? sentBytes / totalBytes : 0;
}

/// A request whose body the client pulls itself, so the body is read only as
/// fast as the connection sends it.
class _UploadRequest extends http.BaseRequest with http.Abortable {
  final Stream<List<int>> _body;

  @override
  final Future<void>? abortTrigger;

  _UploadRequest(super.method, super.url, this._body, {this.abortTrigger});

  @override
  http.ByteStream finalize() {
    super.finalize();
    return http.ByteStream(_body);
  }
}

/// [response] with [stream] for its body
class _StreamedResponse extends http.StreamedResponse {
  _StreamedResponse(Stream<List<int>> stream, http.StreamedResponse response)
    : super(
        stream,
        response.statusCode,
        contentLength: response.contentLength,
        request: response.request,
        headers: response.headers,
        isRedirect: response.isRedirect,
        persistentConnection: response.persistentConnection,
        reasonPhrase: response.reasonPhrase,
      );
}

/// Turns a non-2xx response into an [HttpRequestException], streams uploads
/// and downloads, and aborts every request in flight on [abortPending].
///
/// Every request also ends once its `abortTrigger` completes, with a value or
/// an error.
///
/// A request that only asks, such as a `GET` or a `HEAD`, fails with a
/// [TimeoutException] when the server sent no answer within the
/// `responseTimeout`. The answer may then take as long as it needs to come
/// whole. With a `maxBytes`, a body that holds more fails with a
/// [BlossomBlobTooLargeException].
class BlossomHttp {
  final http.Client _client;
  final BodyUpload? _bodyUpload;
  final Duration? _responseTimeout;
  final Set<Completer<void>> _pending = {};

  /// [bodyUpload] sends the body of an upload in place of [_client], where
  /// that client cannot stream one. Without [responseTimeout], a server may
  /// take forever to answer.
  BlossomHttp(this._client, {BodyUpload? bodyUpload, Duration? responseTimeout})
    : _bodyUpload = bodyUpload,
      _responseTimeout = responseTimeout;

  /// aborts every request still in flight. The client stays open: the app may
  /// share it through `http.runWithClient`
  void abortPending() {
    for (final abort in _pending.toList()) {
      _abort(abort);
    }
  }

  static void _abort(Completer<void> abort) {
    if (!abort.isCompleted) abort.complete();
  }

  /// the abort of one request, which [trigger] fires too
  static Completer<void> _abortOn(Future<void>? trigger) {
    final abort = Completer<void>();
    if (trigger != null) {
      unawaited(
        trigger.then(
          (_) => _abort(abort),
          onError: (Object _) => _abort(abort),
        ),
      );
    }
    return abort;
  }

  /// What the server answers [request] with, once its status and headers
  /// came. With [timed], it fails with a [TimeoutException] when they did not
  /// come within the response timeout, and [abort] ends the request.
  Future<http.StreamedResponse> _answer(
    http.BaseRequest request,
    Completer<void> abort, {
    required bool timed,
  }) async {
    final timeout = _responseTimeout;
    if (!timed || timeout == null) return _client.send(request);

    var timedOut = false;
    final timer = Timer(timeout, () {
      if (abort.isCompleted) return;
      timedOut = true;
      abort.complete();
    });
    try {
      // some clients ignore the abortTrigger, and the timeout holds with them
      return await Future.any([
        _client.send(request),
        abort.future.then(
          (_) => throw http.RequestAbortedException(request.url),
        ),
      ]);
    } on http.RequestAbortedException {
      if (timedOut) {
        throw TimeoutException('${request.method} ${request.url}', timeout);
      }
      rethrow;
    } finally {
      timer.cancel();
    }
  }

  /// The refusal [response] is, with no more than [_refusalBodyLimit] of its
  /// body.
  Future<HttpRequestException> _refusal(
    String method,
    Uri url,
    http.StreamedResponse response,
  ) async {
    final body = BytesBuilder(copy: false);
    await for (final chunk in response.stream) {
      final room = _refusalBodyLimit - body.length;
      body.add(chunk.length > room ? chunk.sublist(0, room) : chunk);
      if (body.length >= _refusalBodyLimit) break;
    }
    return _failure(
      method,
      http.Response.bytes(
        body.takeBytes(),
        response.statusCode,
        headers: response.headers,
        request: response.request,
      ),
      url,
    );
  }

  /// [response] with a body that takes [maxBytes] at most: it fails with a
  /// [BlossomBlobTooLargeException] at once when the server says it holds
  /// more, or once it does. [abort] then ends the request.
  http.StreamedResponse _capped(
    http.StreamedResponse response,
    int maxBytes,
    Uri url,
    Completer<void> abort,
  ) {
    BlossomBlobTooLargeException tooLarge([int? contentLength]) {
      _abort(abort);
      return BlossomBlobTooLargeException(
        url: url,
        maxBytes: maxBytes,
        contentLength: contentLength,
      );
    }

    final contentLength = response.contentLength;
    if (contentLength != null && contentLength > maxBytes) {
      throw tooLarge(contentLength);
    }
    return _StreamedResponse(
      _atMost(response.stream, maxBytes, tooLarge),
      response,
    );
  }

  Future<http.Response> _send(
    String method,
    Uri url, {
    Map<String, String> headers = const {},
    String? body,
    bool timed = true,
    int? maxBytes,
    Future<void>? abortTrigger,
  }) async {
    final abort = _abortOn(abortTrigger);
    final request = http.AbortableRequest(
      method,
      url,
      abortTrigger: abort.future,
    )..headers.addAll(headers);
    if (body != null) request.body = body;

    _pending.add(abort);
    try {
      final response = await _answer(request, abort, timed: timed);
      if (!_isSuccessStatus(response.statusCode)) {
        throw await _refusal(method, url, response);
      }
      return await http.Response.fromStream(
        maxBytes == null ? response : _capped(response, maxBytes, url, abort),
      );
    } finally {
      _pending.remove(abort);
    }
  }

  /// [timed] is false for a request the server works on before it answers,
  /// such as a mirror, which fetches the blob first.
  Future<http.Response> put({
    required Uri url,
    required String body,
    Map<String, String> headers = const {},
    bool timed = true,
    Future<void>? abortTrigger,
  }) => _send(
    'PUT',
    url,
    headers: headers,
    body: body,
    timed: timed,
    abortTrigger: abortTrigger,
  );

  /// [timed] is that of [put].
  Future<http.Response> post({
    required Uri url,
    required String body,
    Map<String, String> headers = const {},
    bool timed = true,
    Future<void>? abortTrigger,
  }) => _send(
    'POST',
    url,
    headers: headers,
    body: body,
    timed: timed,
    abortTrigger: abortTrigger,
  );

  Future<http.Response> head({
    required Uri url,
    Map<String, String> headers = const {},
    Future<void>? abortTrigger,
  }) => _send('HEAD', url, headers: headers, abortTrigger: abortTrigger);

  Future<http.Response> options({
    required Uri url,
    Future<void>? abortTrigger,
  }) => _send('OPTIONS', url, abortTrigger: abortTrigger);

  Future<http.Response> get({
    required Uri url,
    Map<String, String> headers = const {},
    int? maxBytes,
    Future<void>? abortTrigger,
  }) => _send(
    'GET',
    url,
    headers: headers,
    maxBytes: maxBytes,
    abortTrigger: abortTrigger,
  );

  Future<http.Response> delete({
    required Uri url,
    Map<String, String> headers = const {},
    Future<void>? abortTrigger,
  }) => _send('DELETE', url, headers: headers, abortTrigger: abortTrigger);

  /// Uploads [body] without loading it into memory: the body is read as the
  /// connection sends it, or handed to the browser chunk by chunk. The upload
  /// starts on listen, and cancelling the subscription aborts it. The last
  /// [UploadProgress] carries the response. Nothing times it: the answer
  /// comes once the body went out, however long that takes.
  Stream<UploadProgress> putStream({
    required Uri url,
    required Stream<List<int>> body,
    required int contentLength,
    Map<String, String> headers = const {},
    Future<void>? abortTrigger,
  }) {
    final abort = _abortOn(abortTrigger);
    late final StreamController<UploadProgress> progress;

    Future<void> upload() async {
      var sentBytes = 0;
      void sent(int bytes) {
        sentBytes = bytes;
        // a client may still pull the body after an early response
        if (progress.isClosed) return;
        progress.add(
          UploadProgress(sentBytes: bytes, totalBytes: contentLength),
        );
      }

      progress.add(UploadProgress(sentBytes: 0, totalBytes: contentLength));
      _pending.add(abort);
      try {
        final bodyUpload = _bodyUpload;
        final http.Response response;
        if (bodyUpload != null) {
          response = await bodyUpload(
            url: url,
            body: body,
            headers: headers,
            abort: abort.future,
            onSent: sent,
          );
        } else {
          final request =
              _UploadRequest(
                  'PUT',
                  url,
                  body.map((chunk) {
                    sent(sentBytes + chunk.length);
                    return chunk;
                  }),
                  abortTrigger: abort.future,
                )
                ..headers.addAll(headers)
                ..contentLength = contentLength;
          response = await http.Response.fromStream(
            await _client.send(request),
          );
        }
        if (!_isSuccessStatus(response.statusCode)) {
          throw _failure('PUT', response, url);
        }
        progress.add(
          UploadProgress(
            sentBytes: sentBytes,
            totalBytes: contentLength,
            isComplete: true,
            response: response,
          ),
        );
      } catch (error, stackTrace) {
        // stops a body still going out, without waiting for the listener
        _abort(abort);
        progress.addError(error, stackTrace);
      } finally {
        _pending.remove(abort);
        unawaited(progress.close());
      }
    }

    progress = StreamController(
      onListen: upload,
      onCancel: () => _abort(abort),
    );
    return progress.stream;
  }

  /// Downloads [url] without loading it into memory. The future completes with
  /// the status and headers, and the response's `stream` reads the body at the
  /// pace the listener reads it. Cancelling its subscription aborts the
  /// download.
  Future<http.StreamedResponse> getStream({
    required Uri url,
    Map<String, String> headers = const {},
    int? maxBytes,
    Future<void>? abortTrigger,
  }) async {
    final abort = _abortOn(abortTrigger);
    final request = http.AbortableRequest(
      'GET',
      url,
      abortTrigger: abort.future,
    )..headers.addAll(headers);

    _pending.add(abort);
    final http.StreamedResponse response;
    try {
      final answer = await _answer(request, abort, timed: true);
      if (!_isSuccessStatus(answer.statusCode)) {
        throw await _refusal('GET', url, answer);
      }
      response = maxBytes == null
          ? answer
          : _capped(answer, maxBytes, url, abort);
    } catch (_) {
      _pending.remove(abort);
      rethrow;
    }

    late final StreamController<List<int>> body;
    body = StreamController(
      onListen: () async {
        await body.addStream(response.stream);
        _pending.remove(abort);
        unawaited(body.close());
      },
      onCancel: () => _abort(abort),
    );
    return _StreamedResponse(body.stream, response);
  }
}
