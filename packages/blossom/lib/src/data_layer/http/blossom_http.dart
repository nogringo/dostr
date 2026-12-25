import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../../domain_layer/entities/blossom_blob_too_large_exception.dart';
import '../../domain_layer/entities/http_request_exception.dart';
import 'body_upload.dart';

/// how much of the body of a refusal is read: it explains the refusal to a
/// person, and a server could send one without end
const _refusalBodyLimit = 64 * 1024;

/// how much of an answer that describes a blob, or what a server takes, is
/// read: a server could send one without end too
const _answerBodyLimit = 64 * 1024;

/// how much of a list of blobs is read, which a server without pages sends
/// whole
const _listBodyLimit = 16 * 1024 * 1024;

/// the most of a body handed to the connection at once, so that what went
/// out is known often enough to tell a slow connection from a dead one
const _bodyPieceSize = 16 * 1024;

/// [body] in pieces of [_bodyPieceSize] at most
Stream<List<int>> _inPieces(Stream<List<int>> body) async* {
  await for (final chunk in body) {
    if (chunk.length <= _bodyPieceSize) {
      yield chunk;
      continue;
    }
    final bytes = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
    for (var start = 0; start < bytes.length; start += _bodyPieceSize) {
      yield Uint8List.sublistView(
        bytes,
        start,
        min(start + _bodyPieceSize, bytes.length),
      );
    }
  }
}

bool _isSuccessStatus(int statusCode) => statusCode >= 200 && statusCode < 300;

HttpRequestException _failure(String method, http.Response response, Uri url) =>
    HttpRequestException(
      method: method,
      statusCode: response.statusCode,
      body: _bodyText(response),
      uri: url,
      headers: response.headers,
    );

/// [body], failing with [tooLarge] once it holds more than [maxBytes] with
/// the [before] bytes that came before it, which stops reading it
Stream<List<int>> _atMost(
  Stream<List<int>> body,
  int maxBytes,
  Object Function() tooLarge, {
  int before = 0,
}) async* {
  var received = before;
  await for (final chunk in body) {
    received += chunk.length;
    if (received > maxBytes) throw tooLarge();
    yield chunk;
  }
}

/// [body], failing with [stalled] once nothing of it came for [timeout] while
/// it was being read, which stops reading it. A listener that pauses is not
/// waited on.
Stream<List<int>> _keptComing(
  Stream<List<int>> body,
  Duration timeout,
  Object Function() stalled,
) {
  late final StreamController<List<int>> read;
  late final StreamSubscription<List<int>> reading;
  Timer? silence;
  var gaveUp = false;

  void wait() {
    silence?.cancel();
    silence = Timer(timeout, () {
      gaveUp = true;
      read.addError(stalled());
      unawaited(reading.cancel());
      unawaited(read.close());
    });
  }

  read = StreamController(
    onListen: () {
      reading = body.listen(
        (chunk) {
          wait();
          read.add(chunk);
        },
        onError: read.addError,
        onDone: () {
          silence?.cancel();
          unawaited(read.close());
        },
      );
      wait();
    },
    onPause: () {
      silence?.cancel();
      reading.pause();
    },
    onResume: () {
      reading.resume();
      wait();
    },
    onCancel: () {
      silence?.cancel();
      // a body that stalled may never say it was cancelled either
      return gaveUp ? null : reading.cancel();
    },
  );
  return read.stream;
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
/// `responseTimeout`. An answer may then take as long as it needs to come
/// whole, but fails the same once nothing of it came for that long. With a
/// `maxBytes`, a body that holds more fails with a
/// [BlossomBlobTooLargeException], and an answer that is not a blob never
/// holds more than [_answerBodyLimit].
///
/// An upload fails with a [TimeoutException] too once nothing of its body
/// went out for the `responseTimeout`, see [putStream].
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

  /// [response] with a body that fails with a [TimeoutException] once the
  /// server sent nothing of it for the response timeout. [abort] then ends
  /// the request.
  http.StreamedResponse _alive(
    http.StreamedResponse response,
    String method,
    Uri url,
    Completer<void> abort,
  ) {
    final timeout = _responseTimeout;
    if (timeout == null) return response;
    return _StreamedResponse(
      _keptComing(response.stream, timeout, () {
        _abort(abort);
        return TimeoutException('$method $url stopped answering', timeout);
      }),
      response,
    );
  }

  /// The refusal [response] is, with no more than [_refusalBodyLimit] of its
  /// body.
  Future<HttpRequestException> _refusal(
    String method,
    Uri url,
    http.StreamedResponse response,
  ) async {
    final body = BytesBuilder(copy: false);
    try {
      await for (final chunk in response.stream) {
        final room = _refusalBodyLimit - body.length;
        body.add(chunk.length > room ? chunk.sublist(0, room) : chunk);
        if (body.length >= _refusalBodyLimit) break;
      }
    } on TimeoutException {
      // the status says what was refused, whatever became of the body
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

  /// [response] with a body that takes [maxBytes] at most: it fails at once
  /// when the server says it holds more, or once it does, with a
  /// [BlossomBlobTooLargeException] when the body is a [blob] and with a
  /// [http.ClientException] otherwise. [abort] then ends the request. The
  /// [before] bytes that came before the body count too.
  http.StreamedResponse _capped(
    http.StreamedResponse response,
    int maxBytes,
    Uri url,
    Completer<void> abort, {
    bool blob = true,
    int before = 0,
  }) {
    Object tooLarge([int? contentLength]) {
      _abort(abort);
      return blob
          ? BlossomBlobTooLargeException(
              url: url,
              maxBytes: maxBytes,
              contentLength: contentLength,
            )
          : http.ClientException(
              'The answer holds more than $maxBytes bytes',
              url,
            );
    }

    final contentLength = response.contentLength;
    if (contentLength != null && before + contentLength > maxBytes) {
      throw tooLarge(before + contentLength);
    }
    return _StreamedResponse(
      _atMost(response.stream, maxBytes, tooLarge, before: before),
      response,
    );
  }

  Future<http.Response> _send(
    String method,
    Uri url, {
    Map<String, String> headers = const {},
    String? body,
    bool timed = true,
    bool blob = false,
    int? maxBytes,
    Future<void>? abortTrigger,
  }) async {
    final limit = blob ? maxBytes : maxBytes ?? _answerBodyLimit;
    final abort = _abortOn(abortTrigger);
    final request = http.AbortableRequest(
      method,
      url,
      abortTrigger: abort.future,
    )..headers.addAll(headers);
    if (body != null) request.body = body;

    _pending.add(abort);
    try {
      final response = _alive(
        await _answer(request, abort, timed: timed),
        method,
        url,
        abort,
      );
      if (!_isSuccessStatus(response.statusCode)) {
        throw await _refusal(method, url, response);
      }
      return await http.Response.fromStream(
        limit == null
            ? response
            : _capped(response, limit, url, abort, blob: blob),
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

  /// Gets a blob, or whatever [url] serves, of [maxBytes] at most.
  Future<http.Response> get({
    required Uri url,
    Map<String, String> headers = const {},
    int? maxBytes,
    Future<void>? abortTrigger,
  }) => _send(
    'GET',
    url,
    headers: headers,
    blob: true,
    maxBytes: maxBytes,
    abortTrigger: abortTrigger,
  );

  /// Gets a list of blobs, of which [_listBodyLimit] is read at most.
  Future<http.Response> getList({
    required Uri url,
    Map<String, String> headers = const {},
    Future<void>? abortTrigger,
  }) => _send(
    'GET',
    url,
    headers: headers,
    maxBytes: _listBodyLimit,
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
  /// [UploadProgress] carries the response.
  ///
  /// It fails with a [TimeoutException] once nothing of the body went out
  /// for the response timeout, the wait for the connection included: the
  /// server is not taking it. Nothing times the wait for the answer once the
  /// body went out, however long that takes.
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
      final bodyUpload = _bodyUpload;
      final timeout = _responseTimeout;
      final stalled = Completer<http.Response>();
      stalled.future.ignore();
      Timer? silence;
      var sentBytes = 0;
      var bodyLeft = true;

      /// waits for more of the body to go out, while some of it is left
      void wait() {
        silence?.cancel();
        if (timeout == null || !bodyLeft) return;
        silence = Timer(timeout, () {
          _abort(abort);
          if (stalled.isCompleted) return;
          stalled.completeError(
            TimeoutException('PUT $url stopped taking the blob', timeout),
          );
        });
      }

      void sent(int bytes) {
        final more = bytes != sentBytes;
        sentBytes = bytes;
        if (bytes >= contentLength) bodyLeft = false;
        wait();
        // a client may still pull the body after an early response
        if (!more || progress.isClosed) return;
        progress.add(
          UploadProgress(sentBytes: bytes, totalBytes: contentLength),
        );
      }

      Stream<List<int>> goingOut() async* {
        await for (final piece in _inPieces(body)) {
          sent(sentBytes + piece.length);
          yield piece;
        }
        bodyLeft = false;
        silence?.cancel();
      }

      Future<http.Response> answer() async {
        if (bodyUpload != null) {
          final response = await bodyUpload(
            url: url,
            body: body,
            headers: headers,
            abort: abort.future,
            onSent: sent,
            maxAnswerBytes: _answerBodyLimit,
          );
          if (!_isSuccessStatus(response.statusCode)) {
            throw _failure('PUT', response, url);
          }
          return response;
        }
        final request =
            _UploadRequest('PUT', url, goingOut(), abortTrigger: abort.future)
              ..headers.addAll(headers)
              ..contentLength = contentLength;
        final answer = _alive(await _client.send(request), 'PUT', url, abort);
        if (!_isSuccessStatus(answer.statusCode)) {
          throw await _refusal('PUT', url, answer);
        }
        return http.Response.fromStream(
          _capped(answer, _answerBodyLimit, url, abort, blob: false),
        );
      }

      progress.add(UploadProgress(sentBytes: 0, totalBytes: contentLength));
      _pending.add(abort);
      try {
        // a body upload says when the body starts going out, a client is
        // timed from the connection on
        if (bodyUpload == null) wait();
        // some clients ignore the abortTrigger, and the timeout holds with
        // them
        final response = await Future.any([answer(), stalled.future]);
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
        bodyLeft = false;
        silence?.cancel();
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
  ///
  /// It asks for what comes after the first [from] bytes, which a server that
  /// does so answers with 206. Any other 2xx answer is the whole body.
  Future<http.StreamedResponse> getStream({
    required Uri url,
    Map<String, String> headers = const {},
    int from = 0,
    int? maxBytes,
    Future<void>? abortTrigger,
  }) async {
    final abort = _abortOn(abortTrigger);
    final request = http.AbortableRequest(
      'GET',
      url,
      abortTrigger: abort.future,
    )..headers.addAll(headers);
    if (from > 0) {
      request.headers['Range'] = 'bytes=$from-';
      // the range of a compressed body would count compressed bytes
      request.headers['Accept-Encoding'] = 'identity';
    }

    _pending.add(abort);
    final http.StreamedResponse response;
    try {
      final answer = _alive(
        await _answer(request, abort, timed: true),
        'GET',
        url,
        abort,
      );
      if (!_isSuccessStatus(answer.statusCode)) {
        throw await _refusal('GET', url, answer);
      }
      response = maxBytes == null
          ? answer
          : _capped(
              answer,
              maxBytes,
              url,
              abort,
              before: answer.statusCode == 206 ? from : 0,
            );
    } catch (_) {
      _pending.remove(abort);
      rethrow;
    }

    // one that is never listened to is done with once it is aborted
    unawaited(abort.future.whenComplete(() => _pending.remove(abort)));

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
