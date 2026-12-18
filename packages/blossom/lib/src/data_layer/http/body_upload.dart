import 'package:http/http.dart' as http;

/// Sends the body of an upload in place of the `http.Client`, and tells
/// [onSent] how many of its bytes went out so far. Ends with a
/// `RequestAbortedException` once [abort] completes.
typedef BodyUpload =
    Future<http.Response> Function({
      required Uri url,
      required Stream<List<int>> body,
      required Map<String, String> headers,
      required Future<void> abort,
      required void Function(int sentBytes) onSent,
    });
