import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// A Blossom server on the VM for browser_upload_test.dart, which answers a
/// page of another origin as BUD-01 asks. It sends its url, then what each
/// upload it took looked like.
///
/// In the `stalled` [mode] it never reads the body of an upload, and in the
/// `full` one it refuses every upload with a 413.
Future<void> hybridMain(dynamic channel, Object? mode) async {
  final blobs = <String, Uint8List>{};
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final url = 'http://127.0.0.1:${server.port}';

  server.listen((request) async {
    final path = request.uri.path;
    final response = request.response;
    response.headers
      ..set('access-control-allow-origin', '*')
      ..set('access-control-expose-headers', 'Allow, X-Reason');

    switch (request.method) {
      case 'OPTIONS':
        final methods = path == '/upload'
            ? 'PUT, OPTIONS'
            : 'GET, HEAD, OPTIONS';
        response
          ..statusCode = HttpStatus.noContent
          ..headers.set('allow', methods)
          ..headers.set('access-control-allow-methods', methods)
          ..headers.set('access-control-allow-headers', 'Authorization, *');
      case 'PUT' when path == '/upload' && mode == 'stalled':
        return;
      case 'PUT' when path == '/upload' && mode == 'full':
        await request.drain<void>();
        response
          ..statusCode = HttpStatus.requestEntityTooLarge
          ..headers.set('x-reason', 'The server is full');
      case 'PUT' when path == '/upload':
        final body = BytesBuilder(copy: false);
        await request.forEach(body.add);
        final blob = body.takeBytes();
        final hash = sha256.convert(blob).toString();
        blobs[hash] = blob;
        channel.sink.add({
          'size': blob.length,
          'sha256': hash,
          'contentType': request.headers.value('content-type'),
          'named': request.headers.value('x-sha-256'),
        });
        response
          ..headers.contentType = ContentType.json
          ..write('{"url":"$url/$hash","sha256":"$hash"}');
      case 'GET' when blobs.containsKey(path.substring(1)):
        response.add(blobs[path.substring(1)]!);
      default:
        response.statusCode = HttpStatus.notFound;
    }
    await response.close();
  });

  channel.sink.add(url);
}
