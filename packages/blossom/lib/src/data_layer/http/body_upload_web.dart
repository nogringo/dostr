import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:web/web.dart';

import 'body_upload.dart';

/// The browser's `http.Client` reads a whole body into memory before it sends
/// anything, and cannot say how much of it went out.
BodyUpload? createBodyUpload() => _upload;

/// headers a page may not set, which the browser writes itself
const _forbiddenHeaders = {'content-length'};

Uint8List _bytes(List<int> chunk) =>
    chunk is Uint8List ? chunk : Uint8List.fromList(chunk);

/// Hands each chunk of [body] to the browser as it is read, which keeps the
/// blob out of the Dart heap and lets the browser spill it to disk.
Future<Blob> _blobOf(Stream<List<int>> body, Future<void> abort, Uri url) {
  final parts = <Blob>[];
  final blob = Completer<Blob>();
  late final StreamSubscription<List<int>> reading;
  reading = body.listen(
    (chunk) => parts.add(Blob([_bytes(chunk).toJS].toJS)),
    onError: (Object error, StackTrace stackTrace) {
      if (!blob.isCompleted) blob.completeError(error, stackTrace);
    },
    onDone: () {
      if (!blob.isCompleted) blob.complete(Blob(parts.toJS));
    },
    cancelOnError: true,
  );
  unawaited(
    abort.then((_) {
      if (blob.isCompleted) return;
      unawaited(reading.cancel());
      blob.completeError(http.RequestAbortedException(url));
    }),
  );
  return blob.future;
}

Map<String, String> _headersOf(XMLHttpRequest request) {
  final headers = <String, String>{};
  for (final line in request.getAllResponseHeaders().split('\r\n')) {
    final colon = line.indexOf(':');
    if (colon <= 0) continue;
    final name = line.substring(0, colon).trim().toLowerCase();
    final value = line.substring(colon + 1).trim();
    headers.update(name, (known) => '$known, $value', ifAbsent: () => value);
  }
  return headers;
}

/// Sends [body] with an `XMLHttpRequest`, the one browser API that reports
/// the progress of an upload everywhere.
Future<http.Response> _upload({
  required Uri url,
  required Stream<List<int>> body,
  required Map<String, String> headers,
  required Future<void> abort,
  required void Function(int sentBytes) onSent,
  required int maxAnswerBytes,
}) async {
  final blob = await _blobOf(body, abort, url);

  final response = Completer<http.Response>();
  void fail(Object error) {
    if (!response.isCompleted) response.completeError(error);
  }

  final request = XMLHttpRequest()
    ..open('PUT', url.toString())
    ..responseType = 'arraybuffer';
  headers.forEach((name, value) {
    if (!_forbiddenHeaders.contains(name.toLowerCase())) {
      request.setRequestHeader(name, value);
    }
  });
  request.upload.onprogress = ((ProgressEvent event) {
    onSent(event.loaded);
  }).toJS;
  // a last progress short of the whole would leave the answer timed
  request.upload.onload = ((Event _) {
    onSent(blob.size);
  }).toJS;
  // an answer of more than [maxAnswerBytes] is not kept: a refusal says
  // enough with its status and its headers, and anything else failed
  void tooLong() {
    if (response.isCompleted) return;
    final status = request.status;
    if (status >= 200 && status < 300) {
      fail(
        http.ClientException(
          'The answer holds more than $maxAnswerBytes bytes',
          url,
        ),
      );
    } else {
      response.complete(
        http.Response.bytes(
          Uint8List(0),
          status,
          headers: _headersOf(request),
          reasonPhrase: request.statusText,
        ),
      );
    }
  }

  request.onprogress = ((ProgressEvent event) {
    if (event.loaded <= maxAnswerBytes) return;
    tooLong();
    request.abort();
  }).toJS;
  request.onload = ((Event _) {
    if (response.isCompleted) return;
    final answer = (request.response as JSArrayBuffer?)?.toDart.asUint8List();
    if (answer != null && answer.length > maxAnswerBytes) return tooLong();
    response.complete(
      http.Response.bytes(
        answer ?? Uint8List(0),
        request.status,
        headers: _headersOf(request),
        reasonPhrase: request.statusText,
      ),
    );
  }).toJS;
  request.onerror = ((Event _) {
    fail(http.ClientException('The upload got no answer', url));
  }).toJS;
  request.onabort = ((Event _) {
    fail(http.RequestAbortedException(url));
  }).toJS;
  unawaited(abort.then((_) => request.abort()));

  onSent(0);
  request.send(blob);
  return response.future;
}
