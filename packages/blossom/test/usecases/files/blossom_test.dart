import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:dostr_accounts/dostr_accounts.dart';
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:dostr_blossom/src/data_layer/io/file_io_platform.dart';
import 'package:dostr_blossom/src/data_layer/repositories/blossom/http_blossom_repository.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

import '../../mocks/blossom_for_accounts.dart';
import '../../mocks/mock_blossom_server.dart';

const int primaryServerPort = 30000;
const int secondaryServerPort = 30001;
const int statusServerPort = 30002;

void main() {
  late MockBlossomServer server;
  late MockBlossomServer server2;
  late Blossom client;
  late NostrSigner loggedAccount;

  setUp(() async {
    server = MockBlossomServer(port: primaryServerPort);
    server2 = MockBlossomServer(port: secondaryServerPort);
    await server.start();
    await server2.start();

    KeyPair key1 = Bip340.generateKeyPair();

    final accounts = Accounts(const Bip340SignerFactory());
    accounts.loginPrivateKey(privkey: key1.privateKey);

    loggedAccount = accounts.getLoggedAccount()!;
    client = blossomFor(accounts);
  });

  tearDown(() async {
    await server.stop();
    await server2.stop();
  });

  group('Blossom Client Integration Tests', () {
    test('Upload and retrieve blob', () async {
      final testData = Uint8List.fromList(utf8.encode('Hello, Blossom!'));

      // Upload blob
      final uploadResponse = await client
          .uploadBlob(
            data: testData,
            serverUrls: ['http://localhost:${server.port}'],
          )
          .done;
      expect(uploadResponse.first.success, true);

      final sha256 = uploadResponse.first.descriptor!.sha256;

      // Retrieve blob
      final getResponse = await client.getBlob(
        sha256: sha256,
        serverUrls: ['http://localhost:${server.port}'],
      );

      final getResponseAuth = await client.getBlob(
        sha256: sha256,
        serverUrls: ['http://localhost:${server.port}'],
        auth: AuthPolicy.require(loggedAccount),
      );
      expect(utf8.decode(getResponse.data), equals('Hello, Blossom!'));
      expect(utf8.decode(getResponseAuth.data), equals('Hello, Blossom!'));
    });

    test('Upload accepts Created response status', () async {
      final createdServer = MockBlossomServer(
        port: statusServerPort,
        uploadStatusCode: 201,
      );
      await createdServer.start();
      addTearDown(createdServer.stop);

      final testData = Uint8List.fromList(utf8.encode('Hello, Created!'));

      final uploadResponse = await client
          .uploadBlob(
            data: testData,
            serverUrls: ['http://localhost:$statusServerPort'],
          )
          .done;

      expect(uploadResponse.first.success, true);
      expect(uploadResponse.first.descriptor, isNotNull);
      expect(uploadResponse.first.descriptor!.size, equals(testData.length));
    });

    test('Upload over the size limit reports 413 and the reason', () async {
      final limitedServer = MockBlossomServer(
        port: statusServerPort,
        maxUploadSize: 8,
      );
      await limitedServer.start();
      addTearDown(limitedServer.stop);

      final uploadResponse = await client
          .uploadBlob(
            data: Uint8List.fromList(utf8.encode('more than eight bytes')),
            serverUrls: ['http://localhost:$statusServerPort'],
          )
          .done;

      expect(uploadResponse.single.success, false);
      expect(uploadResponse.single.statusCode, 413);
      expect(uploadResponse.single.reason, contains('Max allowed size'));
    });

    test('checkUpload answers without sending the blob', () async {
      final limitedServer = MockBlossomServer(
        port: statusServerPort,
        maxUploadSize: 8,
      );
      await limitedServer.start();
      addTearDown(limitedServer.stop);
      final serverUrls = ['http://localhost:$statusServerPort'];

      final tooLarge = await client.checkUpload(
        sha256: 'a' * 64,
        contentLength: 9,
        serverUrls: serverUrls,
      );
      final fits = await client.checkUpload(
        sha256: 'a' * 64,
        contentLength: 8,
        serverUrls: serverUrls,
      );

      expect(tooLarge.single.accepted, false);
      expect(tooLarge.single.statusCode, 413);
      expect(tooLarge.single.reason, contains('Max allowed size'));
      expect(fits.single.accepted, true);
      expect(limitedServer.countRequests(method: 'PUT'), 0);
      expect(
        limitedServer.requests.map((r) => r.authType),
        everyElement('upload'),
      );
    });

    test('checkUpload with media optimisation asks /media', () async {
      await client.checkUpload(
        sha256: 'a' * 64,
        contentLength: 8,
        serverUrls: ['http://localhost:${server.port}'],
        serverMediaOptimisation: true,
      );

      expect(server.requests.single.path, '/media');
      expect(server.requests.single.authType, 'media');
    });

    test('Upload and check blob', () async {
      final testData = Uint8List.fromList(utf8.encode('Hello, Blossom!'));

      // Upload blob
      final uploadResponse = await client
          .uploadBlob(
            data: testData,
            serverUrls: ['http://localhost:${server.port}'],
          )
          .done;
      expect(uploadResponse.first.success, true);

      final sha256 = uploadResponse.first.descriptor!.sha256;

      // Retrieve blob
      final getResponse = client.checkBlob(
        sha256: sha256,
        serverUrls: ['http://localhost:${server.port}'],
      );
      final getResponseAuth = client.checkBlob(
        sha256: sha256,
        serverUrls: ['http://localhost:${server.port}'],
        auth: AuthPolicy.require(loggedAccount),
      );

      /// expect not to throw

      expect(
        getResponse,
        completion('http://localhost:${server.port}/$sha256'),
      );
      expect(
        getResponseAuth,
        completion('http://localhost:${server.port}/$sha256'),
      );

      final getResponseVoid = client.checkBlob(
        sha256: "nonexistent_sha256",
        serverUrls: ['http://localhost:${server.port}'],
      );

      expect(getResponseVoid, throwsException);
    });

    test('Upload and retrieve blob - one out of three', () async {
      final testData = Uint8List.fromList(utf8.encode('Hello World!'));

      // Upload blob
      final uploadResponse = await client
          .uploadBlob(
            data: testData,
            serverUrls: ['http://localhost:${server.port}'],
          )
          .done;
      expect(uploadResponse.first.success, true);

      final sha256 = uploadResponse.first.descriptor!.sha256;

      // Retrieve blob
      final getResponse = await client.getBlob(
        sha256: sha256,
        serverUrls: [
          'http://dead.example.com',
          'http://localhost:${server2.port}',
          'http://localhost:${server.port}',
        ],
      );
      expect(utf8.decode(getResponse.data), equals('Hello World!'));
    });

    test('Upload media uses media authorization type', () async {
      final testData = Uint8List.fromList(utf8.encode('Hello, Blossom media!'));

      final uploadResponse = await client
          .uploadBlob(
            data: testData,
            serverUrls: ['http://localhost:${server.port}'],
            contentType: 'image/png',
            serverMediaOptimisation: true,
          )
          .done;

      expect(uploadResponse.first.success, true);
      expect(uploadResponse.first.descriptor, isNotNull);
    });

    test('List blobs for user', () async {
      // Upload some test blobs first
      final testData1 = Uint8List.fromList(utf8.encode('Test 1'));
      final testData2 = Uint8List.fromList(utf8.encode('Test 2'));

      await client
          .uploadBlob(
            data: testData1,
            serverUrls: ['http://localhost:${server.port}'],
          )
          .done;
      await client
          .uploadBlob(
            data: testData2,
            serverUrls: ['http://localhost:${server.port}'],
          )
          .done;

      final listResponse = await client.listBlobs(
        pubkey: 'test_pubkey',
        serverUrls: ['http://localhost:${server.port}'],
      );

      expect(listResponse.blobs.length, equals(2));
      expect(listResponse.serverUrl, 'http://localhost:${server.port}');
      expect(listResponse.nextCursor, listResponse.blobs.last.sha256);
    });

    test('Delete blob', () async {
      final testData = Uint8List.fromList(utf8.encode('Hello, Blossom!'));

      // Upload blob
      final uploadResponse = await client
          .uploadBlob(
            data: testData,
            serverUrls: ['http://localhost:${server.port}'],
          )
          .done;
      expect(uploadResponse.first.success, true);

      final sha256 = uploadResponse.first.descriptor!.sha256;

      // Delete blob
      final deleteResponse = await client.deleteBlob(
        sha256: sha256,
        serverUrls: ['http://localhost:${server.port}'],
        auth: AuthPolicy.require(loggedAccount),
      );
      expect(deleteResponse.first.success, true);

      // Retrieve blob
      final getResponse = client.getBlob(
        sha256: sha256,
        serverUrls: ['http://localhost:${server.port}'],
      );
      //check that something throws an error
      expect(getResponse, throwsException);
    });

    test('Delete accepts Accepted response status', () async {
      final acceptedServer = MockBlossomServer(
        port: statusServerPort,
        deleteStatusCode: 202,
      );
      await acceptedServer.start();
      addTearDown(acceptedServer.stop);

      final testData = Uint8List.fromList(utf8.encode('Delete accepted'));

      final uploadResponse = await client
          .uploadBlob(
            data: testData,
            serverUrls: ['http://localhost:$statusServerPort'],
          )
          .done;
      expect(uploadResponse.first.success, true);

      final deleteResponse = await client.deleteBlob(
        sha256: uploadResponse.first.descriptor!.sha256,
        serverUrls: ['http://localhost:$statusServerPort'],
        auth: AuthPolicy.require(loggedAccount),
      );

      expect(deleteResponse.first.success, true);
    });
  });

  group('blob urls and failures', () {
    const hash =
        'b1674191a88ec5cdd733e4240a81803105dc412d6c6708d53ab94fc248f4f553';

    test(
      'sha256Regex finds the hash behind an extension, query or fragment',
      () {
        for (final url in [
          'https://cdn.example.com/$hash',
          'https://cdn.example.com/$hash.pdf',
          'https://cdn.example.com/$hash?w=200',
          'https://cdn.example.com/$hash#t=10',
          'https://cdn.example.com/$hash/',
        ]) {
          expect(
            Blossom.sha256Regex.firstMatch(url)?.group(1),
            hash,
            reason: url,
          );
        }
        expect(
          Blossom.sha256Regex.hasMatch('https://cdn.example.com/${hash}a'),
          false,
        );
      },
    );

    test('sha256MatchIn finds the hash every BUD-03 url names', () {
      const pubkey =
          'ec4425ff5e9446080d2f70440188e3ca5d6da8713db7bdeef73d0ed54d9093f0';
      for (final url in [
        'https://blossom.example.com/$hash.pdf',
        'https://cdn.example.com/$hash',
        'https://cdn.example.com/user/$pubkey/media/$hash.pdf',
        'https://cdn.example.com/media/user-name/documents/$hash.pdf',
        'http://download.example.com/downloads/$hash',
        'http://media.example.com/documents/b1/67/$hash.pdf',
      ]) {
        expect(Blossom.sha256MatchIn(url)?.group(1), hash, reason: url);
      }
      expect(Blossom.sha256MatchIn('https://cdn.example.com/a.pdf'), isNull);
    });

    test('mirrorToServers takes a blob url with an extension', () async {
      final uploaded = await client
          .uploadBlob(
            data: Uint8List.fromList(utf8.encode('mirror with extension')),
            serverUrls: ['http://localhost:$primaryServerPort'],
          )
          .done;
      final sha256 = uploaded.single.descriptor!.sha256;

      final mirrored = await client.mirrorToServers(
        blossomUrl: Uri.parse(
          'http://localhost:$primaryServerPort/$sha256.txt',
        ),
        targetServerUrls: ['http://localhost:$secondaryServerPort'],
      );

      expect(mirrored.single.success, true, reason: mirrored.single.error);
      expect(mirrored.single.descriptor!.sha256, sha256);
    });

    test('a server url with a trailing slash', () async {
      const base = 'http://localhost:$primaryServerPort/';

      final uploaded = await client
          .uploadBlob(
            data: Uint8List.fromList(utf8.encode('trailing slash')),
            serverUrls: [base],
          )
          .done;
      expect(uploaded.single.success, true, reason: uploaded.single.error);
      final sha256 = uploaded.single.descriptor!.sha256;

      expect(
        await client.checkBlob(sha256: sha256, serverUrls: [base]),
        'http://localhost:$primaryServerPort/$sha256',
      );
      final blob = await client.getBlob(sha256: sha256, serverUrls: [base]);
      expect(utf8.decode(blob.data), 'trailing slash');
      final page = await client.listBlobs(
        pubkey: 'test_pubkey',
        serverUrls: [base],
      );
      expect(page.blobs, isNotEmpty);
      final deleted = await client.deleteBlob(
        sha256: sha256,
        serverUrls: [base],
        auth: AuthPolicy.require(loggedAccount),
      );
      expect(deleted.single.success, true);

      expect(
        server.requests.map((r) => r.path),
        everyElement(isNot(startsWith('//'))),
      );
    });

    test('a read no server served says why each one failed', () async {
      const primary = 'http://localhost:$primaryServerPort';
      const secondary = 'http://localhost:$secondaryServerPort';
      const dead = 'http://dead.example.com';

      await expectLater(
        client.getBlob(sha256: hash, serverUrls: [primary, secondary]),
        throwsA(
          isA<BlossomRequestException>()
              .having((e) => e.operation, 'operation', 'get')
              .having((e) => e.errors.keys, 'servers', [primary, secondary])
              .having((e) => e.notFound, 'notFound', true),
        ),
      );

      await expectLater(
        client.checkBlob(sha256: hash, serverUrls: [dead, primary]),
        throwsA(
          isA<BlossomRequestException>()
              .having((e) => e.notFound, 'notFound', false)
              .having(
                (e) => e.errors[primary],
                'answer of $primary',
                isA<HttpRequestException>().having(
                  (e) => e.statusCode,
                  'statusCode',
                  404,
                ),
              ),
        ),
      );
    });
  });

  group("blossom upload strategy tests", () {
    test('Upload to first successful server only - firstSuccess', () async {
      final testData = Uint8List.fromList(utf8.encode('strategy test'));

      // Upload blob
      final uploadResponse = await client
          .uploadBlob(
            data: testData,
            serverUrls: [
              'http://dead.example.com',
              'http://localhost:${server2.port}',
              'http://localhost:${server.port}',
            ],
            strategy: UploadStrategy.firstSuccess,
          )
          .done;
      // Assert results by server URL instead of relying on order
      final dead = uploadResponse.firstWhere(
        (r) => r.serverUrl == 'http://dead.example.com',
      );
      final server1Result = uploadResponse.firstWhere(
        (r) => r.serverUrl == 'http://localhost:$secondaryServerPort',
      );

      expect(dead.success, false);
      expect(server1Result.success, true);

      final sha256 = server1Result.descriptor!.sha256;

      final deadServer = client.getBlob(
        sha256: sha256,
        serverUrls: ['http://dead.example.com'],
      );
      expect(deadServer, throwsException);

      final server1 = await client.getBlob(
        sha256: sha256,
        serverUrls: ['http://localhost:${server2.port}'],
      );

      expect(utf8.decode(server1.data), equals('strategy test'));

      final served2 = client.getBlob(
        sha256: sha256,
        serverUrls: ['http://localhost:${server.port}'],
      );

      expect(served2, throwsException);
    });

    test(
      'Upload to first successful server only - mirrorAfterSuccess',
      () async {
        final myData = "strategy test mirrorAfterSuccess";
        final testData = Uint8List.fromList(utf8.encode(myData));

        // Upload blob
        final uploadResponse = await client
            .uploadBlob(
              data: testData,
              serverUrls: [
                'http://dead.example.com',
                'http://localhost:${server2.port}',
                'http://localhost:${server.port}',
              ],
              strategy: UploadStrategy.mirrorAfterSuccess,
            )
            .done;
        // Assert results by server URL instead of relying on order
        final dead = uploadResponse.firstWhere(
          (r) => r.serverUrl == 'http://dead.example.com',
        );
        final server1Result = uploadResponse.firstWhere(
          (r) => r.serverUrl == 'http://localhost:$secondaryServerPort',
        );
        final server2Result = uploadResponse.firstWhere(
          (r) => r.serverUrl == 'http://localhost:$primaryServerPort',
        );

        expect(dead.success, false);
        expect(server1Result.success, true);
        expect(server2Result.success, true);

        final sha256 = server1Result.descriptor!.sha256;

        final deadServer = client.getBlob(
          sha256: sha256,
          serverUrls: ['http://dead.example.com'],
        );
        expect(deadServer, throwsException);

        final server1 = await client.getBlob(
          sha256: sha256,
          serverUrls: ['http://localhost:${server2.port}'],
        );

        expect(utf8.decode(server1.data), equals(myData));

        final served2 = await client.getBlob(
          sha256: sha256,
          serverUrls: ['http://localhost:${server.port}'],
        );

        expect(utf8.decode(served2.data), equals(myData));
      },
    );

    test('Upload to first successful server only - allSimultaneous', () async {
      final myData = "strategy test allSimultaneous";
      final testData = Uint8List.fromList(utf8.encode(myData));

      // Upload blob
      final uploadResponse = await client
          .uploadBlob(
            data: testData,
            serverUrls: [
              'http://dead.example.com',
              'http://localhost:${server2.port}',
              'http://localhost:${server.port}',
            ],
            strategy: UploadStrategy.allSimultaneous,
          )
          .done;
      // Assert results by server URL instead of relying on order
      final dead = uploadResponse.firstWhere(
        (r) => r.serverUrl == 'http://dead.example.com',
      );
      final server1Result = uploadResponse.firstWhere(
        (r) => r.serverUrl == 'http://localhost:$secondaryServerPort',
      );
      final server2Result = uploadResponse.firstWhere(
        (r) => r.serverUrl == 'http://localhost:$primaryServerPort',
      );

      expect(dead.success, false);
      expect(server1Result.success, true);
      expect(server2Result.success, true);

      final sha256 = server1Result.descriptor!.sha256;

      final deadServer = client.getBlob(
        sha256: sha256,
        serverUrls: ['http://dead.example.com'],
      );
      expect(deadServer, throwsException);

      final server1 = await client.getBlob(
        sha256: sha256,
        serverUrls: ['http://localhost:${server2.port}'],
      );

      expect(utf8.decode(server1.data), equals(myData));

      final served2 = await client.getBlob(
        sha256: sha256,
        serverUrls: ['http://localhost:${server.port}'],
      );

      expect(utf8.decode(served2.data), equals(myData));
    });
  });

  group("stream blobs", () {
    final BlossomRepository blossomRepo = HttpBlossomRepository(
      client: http.Client(),
      fileIO: createFileIO(),
    );
    test('getBlobStream should properly stream large files', () async {
      // First upload a test file to the mock server
      final testData = Uint8List.fromList(
        List.generate(5 * 1024 * 1024, (i) => i % 256),
      ); // 5MB test file

      // Upload the test file
      final uploadResponse = await client
          .uploadBlob(
            data: testData,
            serverUrls: ['http://localhost:${server.port}'],
          )
          .done;

      expect(uploadResponse.first.success, true);
      final sha256 = uploadResponse.first.descriptor!.sha256;

      // Now test the streaming download
      final stream = await blossomRepo.getBlobStream(
        sha256: sha256,
        serverUrls: [BlossomServerUrl.parse('http://localhost:${server.port}')],
      );

      // Collect all chunks and verify the data
      final chunks = <Uint8List>[];
      int totalSize = 0;

      expect(stream.mimeType, isNotNull);
      expect(stream.contentLength, equals(testData.length));

      await for (final chunk in stream.data) {
        chunks.add(chunk);
        totalSize += chunk.length;
      }

      // Combine chunks and verify the complete file
      final resultData = Uint8List(totalSize);
      int offset = 0;
      for (final chunk in chunks) {
        resultData.setRange(offset, offset + chunk.length, chunk);
        offset += chunk.length;
      }

      expect(resultData, equals(testData));
      expect(totalSize, equals(testData.length));
    });

    test('getBlobStream hands the blob over as the server sends it', () async {
      final testData = Uint8List.fromList(
        List.generate(1024 * 1024, (i) => i % 256),
      );

      final uploadResponse = await client
          .uploadBlob(
            data: testData,
            serverUrls: ['http://localhost:${server.port}'],
          )
          .done;

      expect(uploadResponse.first.success, true);
      final sha256 = uploadResponse.first.descriptor!.sha256;
      final tailRelease = Completer<void>();
      server.blobTailRelease = tailRelease.future;

      final stream = await blossomRepo.getBlobStream(
        sha256: sha256,
        serverUrls: [BlossomServerUrl.parse('http://localhost:${server.port}')],
      );

      final chunks = <Uint8List>[];
      await for (final chunk in stream.data) {
        chunks.add(chunk);
        if (!tailRelease.isCompleted) tailRelease.complete();
      }
      expect(chunks.length, greaterThan(1));
      expect(stream.contentLength, equals(testData.length));
      expect(
        Uint8List.fromList(chunks.expand((chunk) => chunk).toList()),
        equals(testData),
      );
      expect(server.countRequests(method: 'GET'), equals(1));
    });

    test('getBlobStream should handle server errors gracefully', () async {
      expect(
        () => blossomRepo.getBlobStream(
          sha256: 'nonexistent_sha256',
          serverUrls: [
            BlossomServerUrl.parse('http://localhost:${server.port}'),
          ],
        ),
        throwsException,
      );
    });

    test(
      'getBlobStream should try multiple servers until finding one that works',
      () async {
        final testData = Uint8List.fromList(
          List.generate(2 * 1024 * 1024, (i) => i % 256),
        ); // 2MB test file

        final uploadResponse = await client
            .uploadBlob(
              data: testData,
              serverUrls: ['http://localhost:${server.port}'],
            )
            .done;

        final sha256 = uploadResponse.first.descriptor!.sha256;

        // Test with multiple servers, including non-existent ones
        final stream = await blossomRepo.getBlobStream(
          sha256: sha256,
          serverUrls: [
            BlossomServerUrl.parse('http://nonexistent-server:${server.port}'),
            BlossomServerUrl.parse('http://localhost:${server.port}'),
            BlossomServerUrl.parse('http://another-nonexistent:${server.port}'),
          ],
        );

        final receivedData = await stream.data
            .expand((chunk) => chunk)
            .toList();

        expect(Uint8List.fromList(receivedData), equals(testData));
      },
    );

    test('getBlobStream with auth', () async {
      final testData = Uint8List.fromList(
        List.generate(2 * 1024 * 1024, (i) => i % 256),
      ); // 2MB test file

      final uploadResponse = await client
          .uploadBlob(
            data: testData,
            serverUrls: ['http://localhost:${server.port}'],
          )
          .done;

      final sha256 = uploadResponse.first.descriptor!.sha256;

      // Test with multiple servers, including non-existent ones
      final stream = await client.getBlobStream(
        sha256: sha256,
        serverUrls: [
          'http://nonexistent-server:${server.port}',
          'http://localhost:${server.port}',
          'http://another-nonexistent:${server.port}',
        ],
        auth: AuthPolicy.require(loggedAccount),
      );

      final receivedData = await stream.data.expand((chunk) => chunk).toList();

      expect(Uint8List.fromList(receivedData), equals(testData));
    });
  });

  group("mirror", () {
    test(
      'mirrors a media upload as the blob the server answered with',
      () async {
        const content = 'media to mirror';
        final results = await client
            .uploadBlob(
              data: Uint8List.fromList(utf8.encode(content)),
              serverUrls: [
                'http://localhost:$primaryServerPort',
                'http://localhost:$secondaryServerPort',
              ],
              serverMediaOptimisation: true,
            )
            .done;

        expect(results, hasLength(2));
        expect(results.map((r) => r.success), [
          true,
          true,
        ], reason: '${results.map((r) => r.error)}');
        final optimised = results.first.descriptor!.sha256;
        expect(results.last.descriptor!.sha256, optimised);

        final media = server.requests.singleWhere((r) => r.method == 'PUT');
        expect(media.authType, 'media');
        expect(media.authX, isNot(optimised), reason: 'it names the blob sent');

        final mirror = server2.requests.singleWhere((r) => r.path == '/mirror');
        expect(mirror.authType, 'upload');
        expect(mirror.authX, optimised);

        final served = await client.getBlob(
          sha256: optimised,
          serverUrls: ['http://localhost:$secondaryServerPort'],
        );
        expect(
          utf8.decode(served.data),
          '$content${MockBlossomServer.mediaSuffix}',
        );
      },
    );

    test(
      'mirrorToServers should mirror blob from one server to others',
      () async {
        final myData = "mirror test data";
        final testData = Uint8List.fromList(utf8.encode(myData));

        // Upload blob to first server only
        final uploadResponse = await client
            .uploadBlob(
              data: testData,
              serverUrls: ['http://localhost:$primaryServerPort'],
            )
            .done;
        expect(uploadResponse.first.success, true);

        final sha256 = uploadResponse.first.descriptor!.sha256;
        final blossomUrl = Uri.parse(
          'http://localhost:$primaryServerPort/$sha256',
        );

        // Mirror to the second server
        final mirrorResponse = await client.mirrorToServers(
          blossomUrl: blossomUrl,
          targetServerUrls: ['http://localhost:$secondaryServerPort'],
        );

        expect(mirrorResponse.length, equals(1));
        expect(mirrorResponse.first.success, true);
        expect(mirrorResponse.first.descriptor?.sha256, equals(sha256));

        // Verify both servers now have the blob
        final fromServer1 = await client.getBlob(
          sha256: sha256,
          serverUrls: ['http://localhost:$primaryServerPort'],
        );
        final fromServer2 = await client.getBlob(
          sha256: sha256,
          serverUrls: ['http://localhost:$secondaryServerPort'],
        );

        expect(utf8.decode(fromServer1.data), equals(myData));
        expect(utf8.decode(fromServer2.data), equals(myData));
      },
    );

    test('mirrorToServers accepts Created response status', () async {
      final mirrorServer = MockBlossomServer(
        port: statusServerPort,
        mirrorStatusCode: 201,
      );
      await mirrorServer.start();
      addTearDown(mirrorServer.stop);

      final myData = "mirror created status test";
      final testData = Uint8List.fromList(utf8.encode(myData));

      final uploadResponse = await client
          .uploadBlob(
            data: testData,
            serverUrls: ['http://localhost:$primaryServerPort'],
          )
          .done;
      expect(uploadResponse.first.success, true);

      final sha256 = uploadResponse.first.descriptor!.sha256;
      final blossomUrl = Uri.parse(
        'http://localhost:$primaryServerPort/$sha256',
      );

      final mirrorResponse = await client.mirrorToServers(
        blossomUrl: blossomUrl,
        targetServerUrls: ['http://localhost:$statusServerPort'],
      );

      expect(mirrorResponse.first.success, true);
      expect(mirrorResponse.first.descriptor?.sha256, equals(sha256));
    });

    test(
      'mirrorToServers should mirror to multiple servers simultaneously',
      () async {
        final myData = "multi mirror test";
        final testData = Uint8List.fromList(utf8.encode(myData));

        // Upload to first server
        final uploadResponse = await client
            .uploadBlob(
              data: testData,
              serverUrls: ['http://localhost:$primaryServerPort'],
            )
            .done;
        expect(uploadResponse.first.success, true);

        final sha256 = uploadResponse.first.descriptor!.sha256;
        final blossomUrl = Uri.parse(
          'http://localhost:$primaryServerPort/$sha256',
        );

        // Mirror to second server (we only have 2 servers in tests, but this demonstrates the capability)
        final mirrorResponse = await client.mirrorToServers(
          blossomUrl: blossomUrl,
          targetServerUrls: ['http://localhost:$secondaryServerPort'],
        );

        expect(mirrorResponse.every((r) => r.success), true);

        // Verify all servers have the blob
        final fromServer2 = await client.getBlob(
          sha256: sha256,
          serverUrls: ['http://localhost:$secondaryServerPort'],
        );

        expect(utf8.decode(fromServer2.data), equals(myData));
      },
    );

    test('mirrorToServers should throw error if URL has no SHA256', () async {
      final invalidUrl = Uri.parse(
        'http://localhost:$primaryServerPort/invalid-url',
      );

      expect(
        () => client.mirrorToServers(
          blossomUrl: invalidUrl,
          targetServerUrls: ['http://localhost:$secondaryServerPort'],
        ),
        throwsFormatException,
      );
    });

    test('mirrorToServers should handle server failures gracefully', () async {
      final myData = "mirror failure test";
      final testData = Uint8List.fromList(utf8.encode(myData));

      // Upload blob to first server
      final uploadResponse = await client
          .uploadBlob(
            data: testData,
            serverUrls: ['http://localhost:$primaryServerPort'],
          )
          .done;
      expect(uploadResponse.first.success, true);

      final sha256 = uploadResponse.first.descriptor!.sha256;
      final blossomUrl = Uri.parse(
        'http://localhost:$primaryServerPort/$sha256',
      );

      // Try to mirror to both a working server and a dead one
      final mirrorResponse = await client.mirrorToServers(
        blossomUrl: blossomUrl,
        targetServerUrls: [
          'http://localhost:$secondaryServerPort',
          'http://dead.example.com',
        ],
      );

      expect(mirrorResponse.length, equals(2));

      // Find results by server URL
      final workingServer = mirrorResponse.firstWhere(
        (r) => r.serverUrl == 'http://localhost:$secondaryServerPort',
      );
      final deadServer = mirrorResponse.firstWhere(
        (r) => r.serverUrl == 'http://dead.example.com',
      );

      expect(workingServer.success, true);
      expect(deadServer.success, false);

      // Verify working server has the blob
      final fromWorkingServer = await client.getBlob(
        sha256: sha256,
        serverUrls: ['http://localhost:$secondaryServerPort'],
      );
      expect(utf8.decode(fromWorkingServer.data), equals(myData));
    });
  });

  group("report", () {
    test('report', () async {
      await client.report(
        serverUrl: 'http://localhost:${server.port}',
        sha256: "some_sha256",
        eventId: "some_event_id",
        reportMsg: "some_report_msg",
        reportType: "malware",
      );

      expect(server.reports, hasLength(1));
    });

    test('a report of a blob seen in no event has no e tag', () async {
      await client.report(
        serverUrl: 'http://localhost:${server.port}',
        sha256: "some_sha256",
        reportMsg: "some_report_msg",
        reportType: "malware",
      );

      final tags = List<List<dynamic>>.from(server.reports.last['tags']);
      expect(tags.map((tag) => tag.first), ['x', 'server']);
    });
  });

  test('Get blobs with a logged account', () async {
    final accounts = Accounts(const Bip340SignerFactory());

    final keyPair = Bip340.generateKeyPair();
    accounts.loginPrivateKey(privkey: keyPair.privateKey);

    await blossomFor(accounts).listBlobs(
      pubkey: accounts.loggedPubkey!,
      serverUrls: ["http://localhost:${server.port}"],
    );
  });

  group('File upload and download tests', () {
    late Directory tempDir;

    setUp(() async {
      // Create a temporary directory for test files
      tempDir = await Directory.systemTemp.createTemp('blossom_test_');
    });

    tearDown(() async {
      // Clean up temporary directory and all files in it
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('uploadBlobFromFile should upload a file from disk', () async {
      // Create a test file
      final testFile = File('${tempDir.path}/test_upload.txt');
      final testContent = 'Hello from file upload test!';
      await testFile.writeAsString(testContent);

      // Upload the file
      final uploadResults = <BlobUploadResult>[];
      await for (final progress
          in client
              .uploadBlobFromFile(
                filePath: testFile.path,
                serverUrls: ['http://localhost:$primaryServerPort'],
              )
              .progress) {
        if (progress.completedUploads.isNotEmpty) {
          uploadResults.addAll(progress.completedUploads);
        }
      }

      expect(uploadResults.length, greaterThan(0));
      expect(uploadResults.first.success, true);
      expect(uploadResults.first.descriptor, isNotNull);

      // Verify we can retrieve the uploaded content
      final sha256 = uploadResults.first.descriptor!.sha256;
      final getResponse = await client.getBlob(
        sha256: sha256,
        serverUrls: ['http://localhost:$primaryServerPort'],
      );

      expect(utf8.decode(getResponse.data), equals(testContent));
    });

    test('uploadBlobFromFile media uses media authorization type', () async {
      final testFile = File('${tempDir.path}/test_media_upload.png');
      final testContent = 'Hello from media file upload test!';
      await testFile.writeAsString(testContent);

      final uploadResults = <BlobUploadResult>[];
      await for (final progress
          in client
              .uploadBlobFromFile(
                filePath: testFile.path,
                serverUrls: ['http://localhost:$primaryServerPort'],
                contentType: 'image/png',
                serverMediaOptimisation: true,
              )
              .progress) {
        uploadResults.addAll(progress.completedUploads);
      }

      expect(uploadResults.any((result) => result.success), true);
      expect(
        uploadResults.firstWhere((result) => result.success).descriptor,
        isNotNull,
      );
    });

    test(
      'uploadBlobFromFile emits phase-aware BlobUploadProgress stream',
      () async {
        final testFile = File('${tempDir.path}/test_progress_stream.txt');
        await testFile.writeAsString('Progress stream validation payload');

        final events = <BlobUploadProgress>[];

        await for (final progress
            in client
                .uploadBlobFromFile(
                  filePath: testFile.path,
                  serverUrls: ['http://localhost:$primaryServerPort'],
                )
                .progress) {
          events.add(progress);
        }

        expect(events, isNotEmpty);
        expect(events.first.phase, equals(UploadPhase.hashing));

        final firstUploadingIndex = events.indexWhere(
          (e) => e.phase == UploadPhase.uploading,
        );

        expect(firstUploadingIndex, greaterThan(0));

        // Once upload starts, hashing should not appear again.
        final hasHashingAfterUpload = events
            .skip(firstUploadingIndex)
            .any((e) => e.phase == UploadPhase.hashing);
        expect(hasHashingAfterUpload, isFalse);

        // a single server has nothing to mirror to
        expect(events.where((e) => e.phase == UploadPhase.mirroring), isEmpty);
        for (final event in events) {
          expect(event.phases, [UploadPhase.hashing, UploadPhase.uploading]);
          final share = 1 / event.phases.length;
          final index = event.phases.indexOf(event.phase);
          expect(
            event.progress,
            inInclusiveRange(index * share, (index + 1) * share),
          );
        }
        for (var i = 1; i < events.length; i++) {
          expect(
            events[i].progress,
            greaterThanOrEqualTo(events[i - 1].progress),
          );
        }

        final lastEvent = events.last;
        expect(lastEvent.isComplete, isTrue);
        expect(lastEvent.phase, equals(UploadPhase.uploading));
        expect(lastEvent.progress, 1);
        expect(lastEvent.completedUploads.any((u) => u.success), isTrue);

        expect(
          events
              .where((e) => e.phase == UploadPhase.hashing)
              .map((e) => e.currentServer),
          everyElement(isNull),
        );
        expect(
          events
              .where((e) => e.phase == UploadPhase.uploading && !e.isComplete)
              .map((e) => e.currentServer),
          everyElement('http://localhost:$primaryServerPort'),
        );
        expect(lastEvent.currentServer, isNull);
      },
    );

    test(
      'uploadBlobFromFile with a precomputed hash skips the hashing share',
      () async {
        final testFile = File('${tempDir.path}/test_precomputed.txt');
        await testFile.writeAsString('precomputed hash');

        final events = await client
            .uploadBlobFromFile(
              filePath: testFile.path,
              serverUrls: [
                'http://localhost:$primaryServerPort',
                'http://localhost:$secondaryServerPort',
              ],
              precomputedSha256: crypto.sha256
                  .convert(await testFile.readAsBytes())
                  .toString(),
            )
            .progress
            .toList();

        final pending = events.where((e) => !e.isComplete).toList();
        expect(pending, isNotEmpty);
        for (final event in pending) {
          expect(event.phases, [UploadPhase.uploading, UploadPhase.mirroring]);
        }
        for (final event in pending.where(
          (e) => e.phase == UploadPhase.uploading,
        )) {
          expect(event.progress, inInclusiveRange(0, 0.5));
        }
        expect(events.last.progress, 1);
      },
    );

    test(
      'uploadBlobFromStream hashes what openRead reads, then uploads it',
      () async {
        final data = utf8.encode('streamed upload payload');
        var reads = 0;

        final events = await client
            .uploadBlobFromStream(
              openRead: () {
                reads++;
                return Stream.fromIterable([
                  data.sublist(0, 8),
                  data.sublist(8),
                ]);
              },
              contentLength: data.length,
              serverUrls: ['http://localhost:$primaryServerPort'],
            )
            .progress
            .toList();

        expect(events.first.phase, UploadPhase.hashing);
        expect(events.first.phases, [
          UploadPhase.hashing,
          UploadPhase.uploading,
        ]);
        expect(events.last.progress, 1);
        final result = events.last.completedUploads.single;
        expect(result.success, isTrue);
        expect(
          result.descriptor!.sha256,
          crypto.sha256.convert(data).toString(),
        );
        expect(reads, 2, reason: 'once to hash, once to upload');

        final blob = await client.getBlob(
          sha256: result.descriptor!.sha256,
          serverUrls: ['http://localhost:$primaryServerPort'],
        );
        expect(blob.data, data);
      },
    );

    test(
      'uploadBlobFromStream with a precomputed hash reads once per server',
      () async {
        final data = utf8.encode('precomputed stream');
        var reads = 0;

        final events = await client
            .uploadBlobFromStream(
              openRead: () {
                reads++;
                return Stream.value(data);
              },
              contentLength: data.length,
              serverUrls: [
                'http://localhost:$primaryServerPort',
                'http://localhost:$secondaryServerPort',
              ],
              strategy: UploadStrategy.allSimultaneous,
              precomputedSha256: crypto.sha256.convert(data).toString(),
            )
            .progress
            .toList();

        expect(events.where((e) => e.phase == UploadPhase.hashing), isEmpty);
        expect(
          events.last.completedUploads.where((r) => r.success),
          hasLength(2),
        );
        expect(reads, 2);
      },
    );

    test(
      'uploadBlobFromStream refuses a contentLength openRead does not read',
      () async {
        await expectLater(
          client
              .uploadBlobFromStream(
                openRead: () => Stream.value([1, 2, 3]),
                contentLength: 4,
                serverUrls: ['http://localhost:$primaryServerPort'],
              )
              .done,
          throwsArgumentError,
        );
        expect(server.requests, isEmpty);
      },
    );

    test('downloadBlobToFile should download a blob to disk', () async {
      // First, upload some test data
      final testContent = 'Test content for download to file';
      final testData = Uint8List.fromList(utf8.encode(testContent));

      final uploadResponse = await client
          .uploadBlob(
            data: testData,
            serverUrls: ['http://localhost:$primaryServerPort'],
          )
          .done;
      expect(uploadResponse.first.success, true);

      final sha256 = uploadResponse.first.descriptor!.sha256;

      // Download to a file
      final downloadFile = File('${tempDir.path}/test_download.txt');
      await client.downloadBlobToFile(
        sha256: sha256,
        outputPath: downloadFile.path,
        serverUrls: ['http://localhost:$primaryServerPort'],
      );

      // Verify the file was created and has correct content
      expect(await downloadFile.exists(), true);
      final downloadedContent = await downloadFile.readAsString();
      expect(downloadedContent, equals(testContent));
    });

    test('directDownloadToFile streams a url to disk', () async {
      final testContent = 'Test content for direct download to file';
      final uploadResponse = await client
          .uploadBlob(
            data: Uint8List.fromList(utf8.encode(testContent)),
            serverUrls: ['http://localhost:$primaryServerPort'],
          )
          .done;
      final sha256 = uploadResponse.first.descriptor!.sha256;

      final downloadFile = File('${tempDir.path}/test_direct_download.txt');
      await client.directDownloadToFile(
        url: Uri.parse('http://localhost:$primaryServerPort/$sha256'),
        outputPath: downloadFile.path,
      );

      expect(await downloadFile.readAsString(), equals(testContent));
    });

    test('uploadBlobFromFile and downloadBlobToFile round trip', () async {
      // Create a test file with binary content
      final uploadFile = File('${tempDir.path}/test_binary_upload.bin');
      final testData = Uint8List.fromList(
        List.generate(1024, (i) => i % 256),
      ); // 1KB of test data
      await uploadFile.writeAsBytes(testData);

      // Upload the file
      final uploadResults = <BlobUploadResult>[];
      await for (final progress
          in client
              .uploadBlobFromFile(
                filePath: uploadFile.path,
                serverUrls: ['http://localhost:$primaryServerPort'],
                contentType: 'application/octet-stream',
              )
              .progress) {
        if (progress.completedUploads.isNotEmpty) {
          uploadResults.addAll(progress.completedUploads);
        }
      }

      expect(uploadResults.first.success, true);
      final sha256 = uploadResults.first.descriptor!.sha256;

      // Download to a different file
      final downloadFile = File('${tempDir.path}/test_binary_download.bin');
      await client.downloadBlobToFile(
        sha256: sha256,
        outputPath: downloadFile.path,
        serverUrls: ['http://localhost:$primaryServerPort'],
      );

      // Verify the downloaded file matches the original
      expect(await downloadFile.exists(), true);
      final downloadedData = await downloadFile.readAsBytes();
      expect(downloadedData, equals(testData));
    });

    test('downloadBlobToFile with authentication', () async {
      // Upload test data
      final testContent = 'Authenticated download test';
      final testData = Uint8List.fromList(utf8.encode(testContent));

      final uploadResponse = await client
          .uploadBlob(
            data: testData,
            serverUrls: ['http://localhost:$primaryServerPort'],
          )
          .done;
      final sha256 = uploadResponse.first.descriptor!.sha256;

      // Download with authentication
      final downloadFile = File('${tempDir.path}/test_auth_download.txt');
      await client.downloadBlobToFile(
        sha256: sha256,
        outputPath: downloadFile.path,
        serverUrls: ['http://localhost:$primaryServerPort'],
        auth: AuthPolicy.require(loggedAccount),
      );

      expect(await downloadFile.exists(), true);
      final downloadedContent = await downloadFile.readAsString();
      expect(downloadedContent, equals(testContent));
    });

    test(
      'uploadBlobFromFile with multiple servers - mirrorAfterSuccess',
      () async {
        final testFile = File('${tempDir.path}/test_mirror.txt');
        final testContent = 'Mirror upload test';
        await testFile.writeAsString(testContent);

        // Upload with mirror strategy
        List<BlobUploadResult> uploadResults = const [];
        await for (final progress
            in client
                .uploadBlobFromFile(
                  filePath: testFile.path,
                  serverUrls: [
                    'http://localhost:$primaryServerPort',
                    'http://localhost:$secondaryServerPort',
                  ],
                  strategy: UploadStrategy.mirrorAfterSuccess,
                )
                .progress) {
          if (progress.completedUploads.isNotEmpty) {
            uploadResults = progress.completedUploads;
          }
        }

        // Should have uploaded to both servers
        expect(uploadResults.length, equals(2));
        expect(uploadResults.every((r) => r.success), true);

        final sha256 = uploadResults.first.descriptor!.sha256;

        // Verify both servers have the file
        final fromServer1 = await client.getBlob(
          sha256: sha256,
          serverUrls: ['http://localhost:$primaryServerPort'],
        );
        final fromServer2 = await client.getBlob(
          sha256: sha256,
          serverUrls: ['http://localhost:$secondaryServerPort'],
        );

        expect(utf8.decode(fromServer1.data), equals(testContent));
        expect(utf8.decode(fromServer2.data), equals(testContent));
      },
    );

    test(
      'uploadBlobFromFile mirrorAfterSuccess reports mirrorsTotal and mirrorsCompleted progression',
      () async {
        final testFile = File('${tempDir.path}/test_mirror_progress.txt');
        await testFile.writeAsString('Mirror progress test');

        final events = <BlobUploadProgress>[];
        await for (final progress
            in client
                .uploadBlobFromFile(
                  filePath: testFile.path,
                  serverUrls: [
                    'http://localhost:$primaryServerPort',
                    'http://localhost:$secondaryServerPort',
                  ],
                  strategy: UploadStrategy.mirrorAfterSuccess,
                )
                .progress) {
          events.add(progress);
        }

        final mirrorEvents = events
            .where(
              (e) =>
                  e.phase == UploadPhase.mirroring &&
                  (e.mirrorsTotal > 0 || e.mirrorsCompleted > 0),
            )
            .toList();

        expect(mirrorEvents, isNotEmpty);

        // With 2 servers and first success strategy, only 1 mirror should be needed.
        expect(mirrorEvents.every((e) => e.mirrorsTotal == 1), isTrue);

        // Should emit start of mirroring and completion of mirroring.
        expect(mirrorEvents.any((e) => e.mirrorsCompleted == 0), isTrue);
        expect(
          mirrorEvents.any((e) => e.mirrorsCompleted == e.mirrorsTotal),
          isTrue,
        );

        // Progression should be monotonic.
        for (var i = 1; i < mirrorEvents.length; i++) {
          expect(
            mirrorEvents[i].mirrorsCompleted,
            greaterThanOrEqualTo(mirrorEvents[i - 1].mirrorsCompleted),
          );
        }
      },
    );

    test('downloadBlobToFile should handle server fallback', () async {
      // Upload to one server
      final testContent = 'Fallback test';
      final testData = Uint8List.fromList(utf8.encode(testContent));

      final uploadResponse = await client
          .uploadBlob(
            data: testData,
            serverUrls: ['http://localhost:$primaryServerPort'],
          )
          .done;
      final sha256 = uploadResponse.first.descriptor!.sha256;

      // Try to download with fallback servers
      final downloadFile = File('${tempDir.path}/test_fallback_download.txt');
      await client.downloadBlobToFile(
        sha256: sha256,
        outputPath: downloadFile.path,
        serverUrls: [
          'http://dead.example.com',
          'http://localhost:$primaryServerPort',
          'http://another-dead.example.com',
        ],
      );

      expect(await downloadFile.exists(), true);
      final downloadedContent = await downloadFile.readAsString();
      expect(downloadedContent, equals(testContent));
    });

    test(
      'uploadBlob should work without logged in account using temporary signer',
      () async {
        final accountsNoLogin = Accounts(const Bip340SignerFactory());

        final testData = Uint8List.fromList(
          utf8.encode('Temporary signer test'),
        );

        final uploadResponse = await blossomFor(accountsNoLogin)
            .uploadBlob(
              data: testData,
              serverUrls: ['http://localhost:${server.port}'],
            )
            .done;

        expect(uploadResponse.first.success, true);
        expect(uploadResponse.first.descriptor, isNotNull);
      },
    );
  });
}
