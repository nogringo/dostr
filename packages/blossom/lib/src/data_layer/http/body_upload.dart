import 'package:http/http.dart' as http;

/// Sends the body of an upload in place of the `http.Client`, and tells
/// [onSent] how many of its bytes went out so far: 0 once it starts sending
/// them, and all of them once they went out. Ends with a
/// `RequestAbortedException` once [abort] completes.
///
/// It reads [maxAnswerBytes] of the answer at most: a refusal that holds
/// more comes without its body, and any other answer fails with a
/// `ClientException`.
typedef BodyUpload =
    Future<http.Response> Function({
      required Uri url,
      required Stream<List<int>> body,
      required Map<String, String> headers,
      required Future<void> abort,
      required void Function(int sentBytes) onSent,
      required int maxAnswerBytes,
    });
