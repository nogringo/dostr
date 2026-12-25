@TestOn('browser')
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

final _blob = Uint8List.fromList(List.generate(200 * 1024, (i) => i % 251));
final _hash = sha256.convert(_blob).toString();
const _kept = 70 * 1024;

Stream<List<int>> _start() => Stream.value(_blob.sublist(0, _kept));

Future<List<int>> _read(BlobStream blob) =>
    blob.data.expand((chunk) => chunk).toList();

void main() {
  test('a download goes on from the bytes that were kept', () async {
    final events = StreamIterator(spawnHybridUri('browser_server.dart').stream);
    await events.moveNext();
    final url = events.current as String;
    final blossom = Blossom();
    addTearDown(blossom.close);
    await blossom
        .uploadBlob(
          data: _blob,
          serverUrls: [url],
          auth: const AuthPolicy.never(),
        )
        .done;
    await events.moveNext();

    final blob = await blossom.getBlobStream(
      sha256: _hash,
      serverUrls: [url],
      resumeFrom: _start,
    );

    expect(blob.contentLength, _blob.length);
    expect(await _read(blob), _blob.sublist(_kept));
    await events.moveNext();
    expect(events.current, 'bytes=$_kept-');
  });

  test('a browser that refuses to send the Range asks for the whole '
      'blob', () async {
    final ranges = <String?>[];
    final blossom = Blossom(
      httpClient: MockClient.streaming((request, _) async {
        final range = request.headers['Range'];
        ranges.add(range);
        if (range != null) {
          throw http.ClientException('Failed to fetch', request.url);
        }
        return http.StreamedResponse(Stream.value(_blob), 200);
      }),
    );

    final blob = await blossom.getBlobStream(
      sha256: _hash,
      serverUrls: ['https://a.example'],
      resumeFrom: _start,
    );

    expect(await _read(blob), _blob.sublist(_kept));
    expect(ranges, ['bytes=$_kept-', null]);
  });
}
