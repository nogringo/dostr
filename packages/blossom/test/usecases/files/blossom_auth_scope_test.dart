import 'dart:convert';

import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

final _hash = 'ab' * 32;
final _owner = 'cd' * 32;

/// who the deletions are asked as, since a deletion needs somebody
final _uploader = const Bip340SignerFactory().createWithNewKeyPair();

/// The event a request authorises itself with, which must be written as
/// base64url without padding [BUD-11].
Map<String, dynamic> _token(http.Request request) {
  final header = request.headers['authorization']!;
  expect(header, startsWith('Nostr '));
  final token = header.substring('Nostr '.length);
  expect(token, isNot(contains(RegExp('[+/=]'))));
  return jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(token))));
}

List<String> _tags(Map<String, dynamic> event, String name) => [
  for (final tag in event['tags'] as List)
    if (tag[0] == name) tag[1] as String,
];

/// Servers of which only the hosts in [having] have the blob, and which
/// answer [refusal] to a request without an authorization when it is set.
/// They list the blobs [listed] names, whatever the page they are asked for.
class _Servers {
  final Set<String> having;
  final int? refusal;
  final List<String> listed;
  final requests = <http.Request>[];

  _Servers({this.having = const {}, this.refusal, this.listed = const []});

  late final client = MockClient((request) async {
    if (request.method == 'OPTIONS') return http.Response('', 404);
    requests.add(request);
    if (refusal != null && !request.headers.containsKey('authorization')) {
      return http.Response('', refusal!);
    }
    if (!having.contains(request.url.host)) return http.Response('', 404);
    return http.Response(
      request.url.path.startsWith('/list/')
          ? jsonEncode([
              for (final hash in listed)
                {'url': 'https://${request.url.host}/$hash', 'sha256': hash},
            ])
          : '',
      200,
    );
  });

  Blossom blossom({Map<String, List<String>> lists = const {}}) => Blossom(
    httpClient: client,
    signerFactory: const Bip340SignerFactory(),
    getUserServerList: (pubkey) async => lists[pubkey],
  );

  /// the tokens sent to [host], oldest first
  List<Map<String, dynamic>> tokensTo(String host) => [
    for (final request in requests)
      if (request.url.host == host &&
          request.headers.containsKey('authorization'))
        _token(request),
  ];
}

/// Declines every signature, as a user closing the prompt of a remote signer.
class _DecliningSigner implements NostrSigner {
  var asked = 0;

  @override
  String get publicKey => _owner;

  @override
  bool get canSign => true;

  @override
  Future<Nip01Event> sign(Nip01Event event) async {
    asked++;
    throw SignerRequestCancelledException('request-$asked');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('an authorization is written as base64url without padding', () async {
    final servers = _Servers(having: {'a.example'});
    final blossom = servers.blossom();

    // standard base64 would show a +, a / or a = in some of these
    for (var i = 0; i < 20; i++) {
      await blossom.deleteBlob(
        sha256: _hash,
        serverUrls: ['https://a.example'],
        auth: AuthPolicy.require(_uploader),
      );
    }

    expect(servers.tokensTo('a.example'), hasLength(20));
  });

  test('an authorization reads the same as the padded base64 of the servers '
      'older than BUD-11', () async {
    // each letter more in the domain is a byte more in the event
    const hosts = ['a.example', 'ab.example', 'abc.example'];
    final servers = _Servers(having: hosts.toSet());
    final blossom = servers.blossom();
    final spaces = <int>{};

    for (final host in hosts) {
      await blossom.deleteBlob(
        sha256: _hash,
        serverUrls: ['https://$host'],
        auth: AuthPolicy.require(_uploader),
      );

      final header = servers.requests.last.headers['authorization']!;
      final token = header.substring('Nostr '.length);
      expect(token, matches(RegExp(r'^[A-Za-z0-9]+$')));
      expect(
        token.length % 4,
        0,
        reason: 'a padding would have nothing to add',
      );

      final event = Nip01Event.fromJson(
        jsonDecode(utf8.decode(base64.decode(token))),
      );
      expect(await Bip340EventVerifier().verify(event), isTrue);
      expect(event.content.trimRight(), 'delete');
      spaces.add(event.content.length - 'delete'.length);
    }

    expect(spaces, {0, 1, 2}, reason: 'every length was tried');
  });

  test(
    'an authorization names the servers of its operation, by domain',
    () async {
      final servers = _Servers(having: {'a.example', 'b.example'});

      await servers.blossom().deleteBlob(
        sha256: _hash,
        serverUrls: ['https://A.example/', 'http://b.example:8080/blossom'],
        auth: AuthPolicy.require(_uploader),
      );

      final toA = servers.tokensTo('a.example').single;
      final toB = servers.tokensTo('b.example').single;
      expect(toA['id'], toB['id'], reason: 'one signature for the operation');
      expect(_tags(toA, 'server'), ['a.example', 'b.example']);
    },
  );

  test('a listing, which names no blob, names its servers too', () async {
    final servers = _Servers(having: {'a.example'});

    await servers.blossom().listBlobs(
      pubkey: _owner,
      serverUrls: ['https://a.example'],
    );

    expect(_tags(servers.tokensTo('a.example').single, 'server'), [
      'a.example',
    ]);
  });

  test(
    'a read that moves on to a server list signs for those servers',
    () async {
      final servers = _Servers(having: {'b.example'});
      final signer = const Bip340SignerFactory().createWithNewKeyPair();

      await servers
          .blossom(
            lists: {
              _owner: ['https://b.example', 'https://c.example'],
            },
          )
          .checkBlob(
            sha256: _hash,
            serverUrls: ['https://a.example'],
            pubkeyToFetchUserServerList: _owner,
            auth: AuthPolicy.require(signer),
          );

      final first = servers.tokensTo('a.example').single;
      final next = servers.tokensTo('b.example').single;
      expect(_tags(first, 'server'), ['a.example']);
      expect(_tags(next, 'server'), ['b.example', 'c.example']);
      expect(_tags(next, 'x'), [_hash]);
    },
  );

  test('a signature declined under allow() is not asked for again by the '
      'servers tried next', () async {
    final servers = _Servers(refusal: 401);
    final signer = _DecliningSigner();

    await expectLater(
      servers
          .blossom(
            lists: {
              _owner: ['https://b.example'],
            },
          )
          .checkBlob(
            sha256: _hash,
            serverUrls: ['https://a.example'],
            pubkeyToFetchUserServerList: _owner,
            auth: AuthPolicy.allow(signer),
          ),
      throwsA(
        isA<BlossomRequestException>().having((e) => e.errors.keys, 'servers', [
          'https://a.example',
          'https://b.example',
        ]),
      ),
    );

    expect(signer.asked, 1);
  });

  test('a hash in uppercase is sent in lowercase', () async {
    final servers = _Servers(having: {'a.example'});

    await servers.blossom().deleteBlob(
      sha256: _hash.toUpperCase(),
      serverUrls: ['https://a.example'],
      auth: AuthPolicy.require(_uploader),
    );

    expect(servers.requests.single.url.path, '/$_hash');
    expect(_tags(servers.tokensTo('a.example').single, 'x'), [_hash]);
  });

  test('a listing asks for a page with a cursor and a limit', () async {
    final servers = _Servers(having: {'a.example'});

    await servers.blossom().listBlobs(
      pubkey: _owner,
      serverUrls: ['https://a.example'],
      cursor: _hash.toUpperCase(),
      limit: 50,
    );

    expect(servers.requests.single.url.path, '/list/$_owner');
    expect(servers.requests.single.url.queryParameters, {
      'cursor': _hash,
      'limit': '50',
    });
  });

  test('the pages of a server that knows nothing of pages come to an end, '
      'each blob once', () async {
    final hashes = [for (var i = 1; i <= 5; i++) '$i' * 64];
    final servers = _Servers(having: {'a.example'}, listed: hashes);
    final blossom = servers.blossom();

    final pages = <List<String>>[];
    var page = await blossom.listBlobs(
      pubkey: _owner,
      serverUrls: ['https://a.example'],
      limit: 2,
    );
    while (page.blobs.isNotEmpty) {
      pages.add([for (final blob in page.blobs) blob.sha256]);
      page = await blossom.listBlobs(
        pubkey: _owner,
        serverUrls: [page.serverUrl],
        limit: 2,
        cursor: page.nextCursor,
      );
    }

    expect(pages, [
      hashes.sublist(0, 2),
      hashes.sublist(2, 4),
      hashes.sublist(4),
    ]);
  });
}
