import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:dostr_upload_queue/dostr_upload_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

import 'support/fake_blossom.dart';
import 'support/helpers.dart';

const _a = 'https://a';
const _b = 'https://b';
const _c = 'https://c';
const _abc = UrlSet.explicit([_a, _b, _c]);
const _ab = UrlSet.explicit([_a, _b]);

void main() {
  late MemoryUploadQueueStore store;
  late BlossomCache cache;
  late FakeBlossom fake;

  setUp(() async {
    store = MemoryUploadQueueStore();
    cache = await openCache();
    fake = FakeBlossom();
  });

  UploadQueue queueWith({int? mirrorMinSize = 0}) => newQueue(
    cache: cache,
    store: store,
    httpClient: fake.client,
    mirrorMinSize: mirrorMinSize,
  );

  List<String> uploadedTo() => [for (final c in fake.calls) ...c.servers];

  test('the blob goes up once, then is mirrored to the others', () async {
    fake
      ..ackAll([_a, _b, _c])
      ..mirrorAll([_b, _c]);
    final queue = queueWith();

    await queue.enqueue(sha, serverSet: _abc);
    final report = await queue.sync();

    expect(report.delivered.single.ackedServers, unorderedEquals([_a, _b, _c]));
    expect(uploadedTo(), [_a]);
    expect(
      fake.mirrors.map((m) => '${m.url}'),
      unorderedEquals(['$_b/$sha', '$_c/$sha']),
    );
    final mirror = fake.mirrors.first;
    expect(mirror.method, 'POST');
    expect(mirror.headers['content-type'], 'text/plain; charset=utf-8');
    expect(mirror.body, '$_a/$sha');
    expect(decodeAuthorization(mirror)['tags'], contains(equals(['x', sha])));

    await queue.dispose();
  });

  test('a server that answers nothing leaves its turn to the next', () async {
    final silence = Completer<void>();
    fake
      ..ackAll([_a, _b, _c])
      ..mirrorAll([_a, _c])
      ..beforeOptions = (server) =>
          server == _a ? silence.future : Future.value();
    final queue = queueWith();

    await queue.upload(sha, serverSet: _abc);
    await waitFor(queue, sha, (r) => r.ackedServers.length == 2);
    expect(uploadedTo(), [_b]);
    expect(fake.mirrors.map((m) => '${m.url}'), ['$_c/$sha']);

    silence.complete();
    await waitFor(queue, sha, (r) => r.status == QueuedUploadStatus.delivered);
    expect(uploadedTo(), [_b], reason: 'it mirrors the blob too');
    expect(fake.mirrors.last.body, '$_b/$sha');

    await queue.dispose();
  });

  test('the url the first server gives is the one mirrored from', () async {
    fake
      ..ackAll([_b])
      ..mirrorAll([_b])
      ..responders[_a] = () => http.Response(
        '{"sha256":"$sha","url":"https://cdn.a/$sha.png"}',
        201,
      );
    final queue = queueWith();

    await queue.enqueue(sha, serverSet: _ab);
    await queue.sync();

    expect(fake.mirrors.single.body, 'https://cdn.a/$sha.png');

    await queue.dispose();
  });

  test('a server without BUD-13 is asked with BUD-04, once found', () async {
    fake
      ..ackAll([_a, _b])
      ..legacyMirrorResponders[_b] = () => http.Response('{}', 201);
    final queue = queueWith();
    final other = (await cache.put(
      Uint8List.fromList([9]),
      type: 'image/png',
    )).sha256;

    await queue.enqueue(sha, serverSet: _ab);
    expect((await queue.sync()).delivered, hasLength(1));
    await queue.enqueue(other, serverSet: _ab);
    expect((await queue.sync()).delivered, hasLength(1));

    expect(uploadedTo(), [_a, _a]);
    expect(fake.mirrors.map((m) => '${m.method} ${m.url.path}'), [
      'POST /$sha',
      'PUT /mirror',
      'PUT /mirror',
    ]);
    expect(jsonDecode(fake.mirrors[1].body), {'url': '$_a/$sha'});

    await queue.dispose();
  });

  test('a server advertising no POST is asked with BUD-04 at once', () async {
    fake
      ..ackAll([_a])
      ..advertise([_b], 'OPTIONS, GET, HEAD, PUT')
      ..legacyMirrorResponders[_b] = () => http.Response('{}', 201);
    final queue = queueWith();

    await queue.enqueue(sha, serverSet: _ab);
    expect((await queue.sync()).delivered, hasLength(1));

    expect(uploadedTo(), [_a]);
    expect(fake.mirrors.map((m) => '${m.method} ${m.url.path}'), [
      'PUT /mirror',
    ]);

    await queue.dispose();
  });

  test('a server that cannot mirror gets the upload', () async {
    fake.ackAll([_a, _b]);
    final queue = queueWith();

    await queue.enqueue(sha, serverSet: _ab);
    final report = await queue.sync();

    expect(report.delivered.single.ackedServers, [_a, _b]);
    expect(uploadedTo(), [_a, _b]);
    expect(fake.mirrors, hasLength(2), reason: 'BUD-13, then BUD-04');

    await queue.dispose();
  });

  test('a mirror that fails gives way to the upload', () async {
    fake
      ..ackAll([_a, _b])
      ..mirrorResponders[_b] = () => http.Response('', 502);
    final queue = queueWith();

    await queue.enqueue(sha, serverSet: _ab);

    expect((await queue.sync()).delivered, hasLength(1));
    expect(uploadedTo(), [_a, _b]);

    await queue.dispose();
  });

  test('a mirror refused for good refuses the server', () async {
    fake
      ..ackAll([_a, _b])
      ..mirrorResponders[_b] = () =>
          http.Response('', 413, headers: {'x-reason': 'too large'});
    final queue = queueWith();

    await queue.enqueue(sha, serverSet: _ab);
    final record = (await queue.sync()).rejected.single;

    expect(record.rejectedServers, {_b: 'HTTP 413: too large'});
    expect(uploadedTo(), [_a]);

    await queue.dispose();
  });

  test('a server that holds the blob is mirrored from', () async {
    fake
      ..ackAll([_a])
      ..fail(_b)
      ..mirrorResponders[_b] = () => http.Response('', 502);
    final queue = queueWith();

    await queue.enqueue(sha, serverSet: _ab);
    await queue.sync();
    expect(uploadedTo(), [_a, _b]);

    fake.mirrorAll([_b]);
    final report = await queue.sync();

    expect(report.delivered.single.ackedServers, [_a, _b]);
    expect(uploadedTo(), [_a, _b], reason: 'nothing more goes up');
    expect(fake.mirrors.last.body, '$_a/$sha');

    await queue.dispose();
  });

  test('a first upload that fails sends the blob to the others', () async {
    fake
      ..answer(_a, 503)
      ..ackAll([_b, _c])
      ..mirrorAll([_b, _c]);
    final queue = queueWith();

    await queue.enqueue(sha, serverSet: _abc);
    final record = (await queue.sync()).failed.single;

    expect(record.ackedServers, [_b, _c]);
    expect(uploadedTo(), [_a, _b, _c]);
    expect(fake.mirrors, isEmpty);

    await queue.dispose();
  });

  test('a blob below mirrorMinSize goes up to every server', () async {
    fake
      ..ackAll([_a, _b])
      ..mirrorAll([_b]);
    final queue = queueWith(mirrorMinSize: 1024);

    await queue.enqueue(sha, serverSet: _ab);
    await queue.sync();

    expect(uploadedTo(), [_a, _b]);
    expect(fake.mirrors, isEmpty);

    await queue.dispose();
  });
}
