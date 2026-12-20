import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

final _blob = Uint8List.fromList(utf8.encode('a blob for somebody'));
final _hash = sha256.convert(_blob).toString();

/// the hash of what `/media` makes of a blob
final _optimised = 'ef' * 32;

final _recipient = 'ab' * 32;
final _other = 'cd' * 32;

const _servers = ['https://a.example', 'https://b.example'];

Map<String, dynamic> _token(http.Request request) => jsonDecode(
  utf8.decode(
    base64Url.decode(
      base64Url.normalize(
        request.headers['authorization']!.substring('Nostr '.length),
      ),
    ),
  ),
);

List<String> _tags(Map<String, dynamic> event, String name) => [
  for (final tag in event['tags'] as List)
    if (tag[0] == name) tag[1] as String,
];

void main() {
  late List<http.Request> requests;
  late Blossom blossom;

  /// the token of the one [method] request to [path] on [host]
  Map<String, dynamic> tokenOf(String method, String host, String path) =>
      _token(
        requests.singleWhere(
          (request) =>
              request.method == method &&
              request.url.host == host &&
              request.url.path == path,
        ),
      );

  setUp(() {
    requests = [];
    blossom = Blossom(
      signerFactory: const Bip340SignerFactory(),
      httpClient: MockClient((request) async {
        // servers from before BUD-13
        if (request.method == 'OPTIONS') return http.Response('', 404);
        requests.add(request);
        final path = request.url.path;
        final hash = path == '/media'
            ? _optimised
            : path == '/mirror'
            ? Blossom.sha256MatchIn(jsonDecode(request.body)['url'])!.group(1)!
            : _hash;
        return http.Response(
          jsonEncode({
            'url': 'https://${request.url.host}/$hash',
            'sha256': hash,
          }),
          200,
        );
      }),
    );
  });
  tearDown(() => blossom.close());

  test('an upload names who the servers keep the blob for, and its mirrors '
      'too', () async {
    final results = await blossom
        .uploadBlob(data: _blob, serverUrls: _servers, pinFor: [_recipient])
        .done;

    expect(results.map((result) => result.success), [true, true]);
    final upload = tokenOf('PUT', 'a.example', '/upload');
    expect(_tags(upload, 't'), ['upload']);
    expect(_tags(upload, 'x'), [_hash]);
    expect(_tags(upload, 'p'), [_recipient]);
    expect(_tags(tokenOf('PUT', 'b.example', '/mirror'), 'p'), [_recipient]);
  });

  test('a pubkey is named in lowercase, once', () async {
    await blossom
        .uploadBlob(
          data: _blob,
          serverUrls: [_servers.first],
          pinFor: [_recipient.toUpperCase(), _other, _recipient],
        )
        .done;

    expect(_tags(tokenOf('PUT', 'a.example', '/upload'), 'p'), [
      _recipient,
      _other,
    ]);
  });

  test('an upload for nobody else names nobody', () async {
    await blossom.uploadBlob(data: _blob, serverUrls: [_servers.first]).done;
    await blossom
        .uploadBlob(
          data: Uint8List.fromList(_blob),
          serverUrls: [_servers.first],
          pinFor: [],
        )
        .done;

    expect(requests, hasLength(2));
    for (final request in requests) {
      expect(_tags(_token(request), 'p'), isEmpty);
    }
  });

  test('the mirrors of an optimised blob name them with its hash', () async {
    final results = await blossom
        .uploadBlob(
          data: _blob,
          serverUrls: _servers,
          serverMediaOptimisation: true,
          pinFor: [_recipient],
        )
        .done;

    expect(results.map((result) => result.success), [true, true]);
    final media = tokenOf('PUT', 'a.example', '/media');
    expect(_tags(media, 't'), ['media']);
    expect(_tags(media, 'p'), [_recipient]);
    final mirror = tokenOf('PUT', 'b.example', '/mirror');
    expect(_tags(mirror, 't'), ['upload']);
    expect(_tags(mirror, 'x'), [_optimised]);
    expect(_tags(mirror, 'p'), [_recipient]);
  });

  test('an upload from a stream names them', () async {
    await blossom
        .uploadBlobFromStream(
          openRead: () => Stream.value(_blob),
          contentLength: _blob.length,
          serverUrls: [_servers.first],
          pinFor: [_recipient],
        )
        .done;

    expect(_tags(tokenOf('PUT', 'a.example', '/upload'), 'p'), [_recipient]);
  });

  test('an upload check names them', () async {
    await blossom.checkUpload(
      sha256: _hash,
      contentLength: _blob.length,
      serverUrls: [_servers.first],
      pinFor: [_recipient],
    );

    expect(_tags(tokenOf('HEAD', 'a.example', '/upload'), 'p'), [_recipient]);
  });

  test('a mirror names them', () async {
    await blossom.mirrorToServers(
      blossomUrl: Uri.parse('https://c.example/$_hash'),
      targetServerUrls: [_servers.first],
      pinFor: [_recipient],
    );

    expect(_tags(tokenOf('PUT', 'a.example', '/mirror'), 'p'), [_recipient]);
  });

  test('Files hands them down', () async {
    await Files(blossom)
        .upload(
          file: BlossomFile(data: _blob, mimeType: 'text/plain'),
          serverUrls: [_servers.first],
          pinFor: [_recipient],
        )
        .done;

    expect(_tags(tokenOf('PUT', 'a.example', '/upload'), 'p'), [_recipient]);
  });

  test('what is not a pubkey fails before anything is sent', () async {
    await expectLater(
      blossom
          .uploadBlob(data: _blob, serverUrls: _servers, pinFor: ['somebody'])
          .done,
      throwsFormatException,
    );
    await expectLater(
      blossom.checkUpload(
        sha256: _hash,
        contentLength: _blob.length,
        serverUrls: _servers,
        pinFor: ['somebody'],
      ),
      throwsFormatException,
    );
    await expectLater(
      blossom.mirrorToServers(
        blossomUrl: Uri.parse('https://c.example/$_hash'),
        targetServerUrls: _servers,
        pinFor: ['somebody'],
      ),
      throwsFormatException,
    );

    expect(requests, isEmpty);
  });
}
