import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:dostr_blossom/src/data_layer/io/file_io_platform.dart';
import 'package:dostr_blossom/src/data_layer/repositories/blossom/http_blossom_repository.dart';
import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

final _blob = utf8.encode('a blob whose download was cut somewhere');
final _hash = sha256.convert(_blob).toString();
const _kept = 10;

const _a = 'https://a.example';
const _b = 'https://b.example';
const _c = 'https://c.example';

final _getEvent = Nip01Event(
  pubkey: 'a' * 64,
  kind: Blossom.kBlossomAuthorization,
  tags: [
    ['t', 'get'],
  ],
  content: 'get',
);

typedef _Answer = http.StreamedResponse Function(http.BaseRequest request);

/// [bytes] in chunks of 4, and then the end of the connection when [cut]
Stream<List<int>> _send(List<int> bytes, {bool cut = false}) async* {
  for (var i = 0; i < bytes.length; i += 4) {
    yield bytes.sublist(i, i + 4 < bytes.length ? i + 4 : bytes.length);
  }
  if (cut) throw http.ClientException('Connection closed');
}

int _fromOf(http.BaseRequest request) {
  final range = request.headers['Range'];
  if (range == null) return 0;
  return int.parse(RegExp(r'^bytes=(\d+)-$').firstMatch(range)![1]!);
}

http.StreamedResponse _whole(http.BaseRequest _) => http.StreamedResponse(
  _send(_blob),
  200,
  contentLength: _blob.length,
  headers: {'content-type': 'text/plain'},
);

/// Takes ranges, and sends no more than [until] of the blob before it is cut.
_Answer _ranges({int? until, String? Function(int from)? contentRange}) =>
    (request) {
      final from = _fromOf(request);
      final range = contentRange == null
          ? 'bytes $from-${_blob.length - 1}/${_blob.length}'
          : contentRange(from);
      return http.StreamedResponse(
        _send(_blob.sublist(from, until), cut: until != null),
        from == 0 ? 200 : 206,
        contentLength: _blob.length - from,
        headers: {'content-type': 'text/plain', 'content-range': ?range},
      );
    };

final _forgedBlob = List.filled(20, 0);

/// Sends other bytes than the blob, whatever part of it is asked for.
_Answer _forged({bool cut = false}) =>
    (_) => http.StreamedResponse(_send(_forgedBlob, cut: cut), 200);

http.StreamedResponse _refuse(int status) =>
    http.StreamedResponse(const Stream.empty(), status);

class _Servers {
  final Map<String, _Answer> answers;

  /// `<host> <Range header>` of each request, in order
  final requests = <String>[];

  _Servers(this.answers);

  late final client = MockClient.streaming((request, _) async {
    final host = request.url.host;
    requests.add('$host ${request.headers['Range']}');
    return answers[host]!(request);
  });

  late final blossom = Blossom(httpClient: client);
}

Stream<List<int>> _start() => _send(_blob.sublist(0, _kept));

Future<List<int>> _read(BlobStream blob) =>
    blob.data.expand((chunk) => chunk).toList();

Future<List<int>> _getBlob(Blossom blossom, List<String> serverUrls) async {
  final blob = await blossom.getBlob(sha256: _hash, serverUrls: serverUrls);
  return blob.data;
}

/// Reads the file it saved, once it checked that nothing else is left.
Future<List<int>> _downloadBlobToFile(
  Blossom blossom,
  List<String> serverUrls,
) async {
  final directory = await Directory.systemTemp.createTemp('blossom_resume');
  final file = File('${directory.path}/blob');
  try {
    await blossom.downloadBlobToFile(
      sha256: _hash,
      outputPath: file.path,
      serverUrls: serverUrls,
    );
    expect(directory.listSync(), hasLength(1));
    return await file.readAsBytes();
  } catch (_) {
    expect(directory.listSync(), isEmpty);
    rethrow;
  } finally {
    await directory.delete(recursive: true);
  }
}

final _isMismatch = throwsA(isA<BlossomHashMismatchException>());

void main() {
  group('resumeFrom', () {
    test('asks for what comes after the bytes it reads', () async {
      final servers = _Servers({'a.example': _ranges()});

      final blob = await servers.blossom.getBlobStream(
        sha256: _hash,
        serverUrls: [_a],
        resumeFrom: _start,
      );

      expect(blob.contentLength, _blob.length);
      expect(blob.mimeType, 'text/plain');
      expect(await _read(blob), _blob.sublist(_kept));
      expect(servers.requests, ['a.example bytes=$_kept-']);
    });

    test('drops the start of a blob that comes whole', () async {
      final servers = _Servers({'a.example': _whole});

      final blob = await servers.blossom.getBlobStream(
        sha256: _hash,
        serverUrls: [_a],
        resumeFrom: _start,
      );

      expect(blob.contentLength, _blob.length);
      expect(await _read(blob), _blob.sublist(_kept));
      expect(servers.requests, ['a.example bytes=$_kept-']);
    });

    test('without bytes asks for the blob as without it', () async {
      final servers = _Servers({'a.example': _ranges()});

      final blob = await servers.blossom.getBlobStream(
        sha256: _hash,
        serverUrls: [_a],
        resumeFrom: () => const Stream.empty(),
      );

      expect(await _read(blob), _blob);
      expect(servers.requests, ['a.example null']);
    });

    test('gives nothing more of a blob it reads whole', () async {
      final servers = _Servers({
        'a.example': (request) =>
            _fromOf(request) > 0 ? _refuse(416) : _whole(request),
      });

      final blob = await servers.blossom.getBlobStream(
        sha256: _hash,
        serverUrls: [_a],
        resumeFrom: () => Stream.value(_blob),
      );

      expect(await _read(blob), isEmpty);
    });

    for (final (what, contentRange) in [
      ('starts elsewhere', 'bytes 0-${_blob.length - 1}/${_blob.length}'),
      ('ends early', 'bytes $_kept-${_blob.length - 5}/${_blob.length}'),
      ('is in another unit', 'items $_kept-20/21'),
    ]) {
      test('asks for the whole blob when the part $what', () async {
        final servers = _Servers({
          'a.example': _ranges(
            contentRange: (from) => from == 0 ? null : contentRange,
          ),
        });

        final blob = await servers.blossom.getBlobStream(
          sha256: _hash,
          serverUrls: [_a],
          resumeFrom: _start,
        );

        expect(await _read(blob), _blob.sublist(_kept));
        expect(servers.requests, ['a.example bytes=$_kept-', 'a.example null']);
      });
    }

    for (final (what, contentRange) in [
      ('does not say where it starts', null),
      ('does not say the size of the blob', 'bytes $_kept-38/*'),
    ]) {
      test('takes a part that $what', () async {
        final servers = _Servers({
          'a.example': _ranges(contentRange: (_) => contentRange),
        });

        final blob = await servers.blossom.getBlobStream(
          sha256: _hash,
          serverUrls: [_a],
          resumeFrom: _start,
        );

        expect(await _read(blob), _blob.sublist(_kept));
        expect(servers.requests, hasLength(1));
      });
    }

    test('asks for the whole blob after a 416', () async {
      final servers = _Servers({
        'a.example': (request) =>
            _fromOf(request) > 0 ? _refuse(416) : _whole(request),
      });

      final blob = await servers.blossom.getBlobStream(
        sha256: _hash,
        serverUrls: [_a],
        resumeFrom: _start,
      );

      expect(await _read(blob), _blob.sublist(_kept));
      expect(servers.requests, ['a.example bytes=$_kept-', 'a.example null']);
    });

    test('asks the next server for the same part', () async {
      final servers = _Servers({
        'a.example': (_) => _refuse(404),
        'b.example': _ranges(),
      });

      final blob = await servers.blossom.getBlobStream(
        sha256: _hash,
        serverUrls: [_a, _b],
        resumeFrom: _start,
      );

      expect(await _read(blob), _blob.sublist(_kept));
      expect(servers.requests, [
        'a.example bytes=$_kept-',
        'b.example bytes=$_kept-',
      ]);
    });

    test('asks for the same part once the server wants an '
        'authorization', () async {
      final servers = _Servers({
        'a.example': (request) => request.headers['Authorization'] == null
            ? _refuse(401)
            : _ranges()(request),
      });

      final blob =
          await HttpBlossomRepository(
            client: servers.client,
            fileIO: createFileIO(),
          ).getBlobStream(
            sha256: _hash,
            serverUrls: [BlossomServerUrl.parse(_a)],
            authorization: BlossomAuthorization.onRefusal(
              () async => _getEvent,
            ),
            resumeFrom: _start,
          );

      expect(await _read(blob), _blob.sublist(_kept));
      expect(servers.requests, [
        'a.example bytes=$_kept-',
        'a.example bytes=$_kept-',
      ]);
    });

    test('is read again for the server list that follows', () async {
      final servers = _Servers({
        'a.example': (_) => _refuse(404),
        'b.example': _ranges(),
      });
      final blossom = Blossom(
        httpClient: servers.client,
        getUserServerList: (_) async => [_b],
      );

      final blob = await blossom.getBlobStream(
        sha256: _hash,
        serverUrls: [_a],
        pubkeyToFetchUserServerList: 'a' * 64,
        resumeFrom: _start,
      );

      expect(await _read(blob), _blob.sublist(_kept));
    });

    test('that reads other bytes ends with a mismatch', () async {
      final servers = _Servers({'a.example': _ranges(), 'b.example': _whole});

      final blob = await servers.blossom.getBlobStream(
        sha256: _hash,
        serverUrls: [_a, _b],
        resumeFrom: () => Stream.value(List.filled(_kept, 0)),
      );

      await expectLater(_read(blob), _isMismatch);
      expect(servers.requests, hasLength(1));
    });

    test('that fails asks no server', () async {
      final servers = _Servers({'a.example': _ranges()});

      await expectLater(
        servers.blossom.getBlobStream(
          sha256: _hash,
          serverUrls: [_a],
          resumeFrom: () => Stream.error(const FileSystemException('gone')),
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(servers.requests, isEmpty);
    });

    test('counts in maxBytes', () async {
      Future<BlobStream> read(_Answer answer, int maxBytes) =>
          _Servers({'a.example': answer}).blossom.getBlobStream(
            sha256: _hash,
            serverUrls: [_a],
            resumeFrom: _start,
            maxBytes: maxBytes,
          );

      for (final answer in [_ranges(), _whole]) {
        expect(
          await _read(await read(answer, _blob.length)),
          _blob.sublist(_kept),
        );
        await expectLater(
          read(answer, _blob.length - 1),
          throwsA(
            isA<BlossomRequestException>().having(
              (e) => e.errors.values.single,
              'error',
              isA<BlossomBlobTooLargeException>()
                  .having((e) => e.maxBytes, 'maxBytes', _blob.length - 1)
                  .having((e) => e.contentLength, 'size', _blob.length),
            ),
          ),
        );
      }

      final silent = await read(
        (request) =>
            http.StreamedResponse(_send(_blob.sublist(_fromOf(request))), 206),
        _blob.length - 1,
      );
      await expectLater(
        _read(silent),
        throwsA(isA<BlossomBlobTooLargeException>()),
      );
    });
  });

  group('a stream whose server is cut', () {
    test('goes on from there with the next server', () async {
      final servers = _Servers({
        'a.example': _ranges(until: 20),
        'b.example': _ranges(),
      });

      final blob = await servers.blossom.getBlobStream(
        sha256: _hash,
        serverUrls: [_a, _b],
        resumeFrom: _start,
      );

      expect(await _read(blob), _blob.sublist(_kept));
      expect(servers.requests, [
        'a.example bytes=$_kept-',
        'b.example bytes=20-',
      ]);
    });

    test('goes on with a server that sends the blob whole', () async {
      final servers = _Servers({
        'a.example': _ranges(until: 21),
        'b.example': _whole,
      });

      final blob = await servers.blossom.getBlobStream(
        sha256: _hash,
        serverUrls: [_a, _b],
      );

      expect(await _read(blob), _blob);
      expect(servers.requests, ['a.example null', 'b.example bytes=21-']);
    });

    test('ends with the error of the cut when no other goes on', () async {
      final servers = _Servers({
        'a.example': _ranges(until: 20),
        'b.example': (_) => _refuse(404),
      });

      final blob = await servers.blossom.getBlobStream(
        sha256: _hash,
        serverUrls: [_a, _b],
      );

      final received = <int>[];
      await expectLater(
        blob.data.forEach(received.addAll),
        throwsA(
          isA<http.ClientException>().having(
            (e) => e.message,
            'message',
            'Connection closed',
          ),
        ),
      );
      expect(received, _blob.sublist(0, 20));
      expect(servers.requests, ['a.example null', 'b.example bytes=20-']);
    });

    test('ends with a mismatch when the start was not the blob', () async {
      final servers = _Servers({
        'a.example': (_) =>
            http.StreamedResponse(_send(List.filled(20, 0), cut: true), 200),
        'b.example': _ranges(),
      });

      final blob = await servers.blossom.getBlobStream(
        sha256: _hash,
        serverUrls: [_a, _b],
      );

      await expectLater(_read(blob), _isMismatch);
    });

    test('is aborted while it waits on the next server', () async {
      final asked = Completer<void>();
      Future<void>? aborted;
      final trigger = Completer<void>();
      final blossom = Blossom(
        httpClient: MockClient.streaming((request, _) async {
          if (request.url.host == 'a.example') {
            return _ranges(until: 20)(request);
          }
          aborted = (request as http.Abortable).abortTrigger;
          asked.complete();
          await aborted;
          throw http.RequestAbortedException(request.url);
        }),
      );

      final blob = await blossom.getBlobStream(
        sha256: _hash,
        serverUrls: [_a, _b],
        abortTrigger: trigger.future,
      );
      final read = expectLater(
        _read(blob),
        throwsA(isA<http.RequestAbortedException>()),
      );
      await asked.future;
      trigger.complete();

      await read;
    });

    test('lets go of the next server once cancelled', () async {
      final asked = Completer<void>();
      late Future<void> aborted;
      final blossom = Blossom(
        httpClient: MockClient.streaming((request, _) async {
          if (request.url.host == 'a.example') {
            return _ranges(until: 20)(request);
          }
          aborted = (request as http.Abortable).abortTrigger!;
          asked.complete();
          return Completer<http.StreamedResponse>().future;
        }),
      );

      final blob = await blossom.getBlobStream(
        sha256: _hash,
        serverUrls: [_a, _b],
      );
      final reading = blob.data.listen(null);
      await asked.future;
      await reading.cancel();

      await aborted.timeout(const Duration(seconds: 1));
    });
  });

  for (final (what, read) in [
    ('getBlob', _getBlob),
    ('downloadBlobToFile', _downloadBlobToFile),
  ]) {
    group('$what whose server is cut', () {
      test('goes on from there with the next server', () async {
        final servers = _Servers({
          'a.example': _ranges(until: 12),
          'b.example': _ranges(until: 24),
          'c.example': _ranges(),
        });

        expect(await read(servers.blossom, [_a, _b, _c]), _blob);
        expect(servers.requests, [
          'a.example null',
          'b.example bytes=12-',
          'c.example bytes=24-',
        ]);
      });

      test('goes on with a server that sends the blob whole', () async {
        final servers = _Servers({
          'a.example': _ranges(until: 21),
          'b.example': _whole,
        });

        expect(await read(servers.blossom, [_a, _b]), _blob);
        expect(servers.requests, ['a.example null', 'b.example bytes=21-']);
      });

      test('starts over with the server that ends other bytes than the '
          'blob', () async {
        final servers = _Servers({
          'a.example': _forged(cut: true),
          'b.example': _ranges(),
        });

        expect(await read(servers.blossom, [_a, _b]), _blob);
        expect(servers.requests, [
          'a.example null',
          'b.example bytes=20-',
          'b.example null',
        ]);
      });

      test('starts over with the servers left when that one is cut '
          'too', () async {
        var asked = 0;
        final servers = _Servers({
          'a.example': _forged(cut: true),
          'b.example': (request) =>
              _ranges(until: ++asked == 1 ? null : 12)(request),
          'c.example': _ranges(),
        });

        expect(await read(servers.blossom, [_a, _b, _c]), _blob);
        expect(servers.requests, [
          'a.example null',
          'b.example bytes=20-',
          'b.example null',
          'c.example bytes=12-',
        ]);
      });

      test('says why each server failed', () async {
        final servers = _Servers({
          'a.example': _forged(cut: true),
          'b.example': _forged(),
          'c.example': (_) => _refuse(404),
        });

        await expectLater(
          read(servers.blossom, [_a, _b, _c]),
          throwsA(
            isA<BlossomRequestException>()
                .having((e) => e.errors.values, 'errors', [
                  isA<http.ClientException>(),
                  isA<BlossomHashMismatchException>().having(
                    (e) => e.actual,
                    'the hash of what that server alone sent',
                    sha256.convert(_forgedBlob).toString(),
                  ),
                  isA<HttpRequestException>(),
                ]),
          ),
        );
        expect(servers.requests, [
          'a.example null',
          'b.example bytes=20-',
          'b.example null',
          'c.example null',
        ]);
      });

      test('ends once aborted while it waits on the next server', () async {
        final asked = Completer<void>();
        final blossom = Blossom(
          httpClient: MockClient.streaming((request, _) async {
            if (request.url.host == 'a.example') {
              return _ranges(until: 20)(request);
            }
            asked.complete();
            await (request as http.Abortable).abortTrigger;
            throw http.RequestAbortedException(request.url);
          }),
        );

        final aborted = expectLater(
          read(blossom, [_a, _b, _c]),
          throwsA(isA<http.RequestAbortedException>()),
        );
        await asked.future;
        blossom.abortPending();

        await aborted;
      });
    });
  }

  test('a file goes on after a connection that was lost', () async {
    final blob = Uint8List.fromList(
      List.generate(300 * 1024, (i) => i * 31 % 251),
    );
    final hash = sha256.convert(blob).toString();
    final ranges = <String?>[];
    final encodings = <String?>[];

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final range = request.headers.value('range');
      ranges.add(range);
      encodings.add(request.headers.value('accept-encoding'));
      final response = request.response;
      if (range == null) {
        response.contentLength = blob.length;
        final socket = await response.detachSocket();
        socket.add(blob.sublist(0, 100 * 1024));
        await socket.flush();
        socket.destroy();
        return;
      }
      final from = int.parse(range.substring(6, range.length - 1));
      response
        ..statusCode = HttpStatus.partialContent
        ..contentLength = blob.length - from
        ..headers.set(
          'content-range',
          'bytes $from-${blob.length - 1}/${blob.length}',
        )
        ..add(blob.sublist(from));
      await response.close();
    });

    final directory = await Directory.systemTemp.createTemp('blossom_resume');
    addTearDown(() => directory.delete(recursive: true));
    final partial = File('${directory.path}/$hash.part');
    final blossom = Blossom();
    addTearDown(blossom.close);

    Future<void> download() async {
      final blob = await blossom.getBlobStream(
        sha256: hash,
        serverUrls: ['http://127.0.0.1:${server.port}'],
        resumeFrom: await partial.exists() ? partial.openRead : null,
      );
      await blob.data.cast<List<int>>().pipe(
        partial.openWrite(mode: FileMode.append),
      );
    }

    await expectLater(download(), throwsA(isA<http.ClientException>()));
    final kept = await partial.length();
    expect(kept, greaterThan(0));
    await download();

    expect(await partial.readAsBytes(), blob);
    expect(ranges, [null, 'bytes=$kept-']);
    expect(encodings, ['gzip', 'identity']);
  });
}
