import 'package:http/http.dart' as http;

/// how much of the body [HttpRequestException.toString] shows
const _bodyPreviewLength = 200;

/// Exception thrown when an HTTP request completes with a non-2xx status code.
/// It is a [http.ClientException], like the failure of a request that got no
/// response.
class HttpRequestException extends http.ClientException {
  final String method;
  final int statusCode;
  final String body;

  /// response headers, names in lowercase
  final Map<String, String> headers;

  HttpRequestException({
    required this.method,
    required this.statusCode,
    required this.body,
    required Uri uri,
    this.headers = const {},
  }) : super('$method $uri returned $statusCode', uri);

  @override
  Uri get uri => super.uri!;

  @override
  String toString() {
    final preview = body.length > _bodyPreviewLength
        ? '${body.substring(0, _bodyPreviewLength)}...'
        : body;
    return 'HttpRequestException: $message'
        '${preview.isEmpty ? '' : ': $preview'}';
  }
}
