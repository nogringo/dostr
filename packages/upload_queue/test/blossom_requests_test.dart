import 'dart:async';
import 'dart:typed_data';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:dostr_upload_queue/dostr_upload_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'support/fake_accounts.dart';
import 'support/fake_blossom.dart';
import 'support/helpers.dart';

const _a = 'https://a';
const _b = 'https://b';

void main() {
  late MemoryUploadQueueStore store;
  late BlossomCache cache;
  late FakeBlossom fake;
  late FakeAccounts accounts;

  setUp(() async {
    store = MemoryUploadQueueStore();
    cache = await openCache();
    fake = FakeBlossom();
    accounts = FakeAccounts();
  });

  UploadQueue queueWith({
    http.Client? httpClient,
    int checkUploadMinSize = 0,
    Duration checkUploadTimeout = const Duration(seconds: 30),
    Duration? stallTimeout = defaultStallTimeout,
    int Function()? now,
  }) => newQueue(
    cache: cache,
    store: store,
    httpClient: httpClient ?? fake.client,
    accounts: accounts,
    checkUploadMinSize: checkUploadMinSize,
    checkUploadTimeout: checkUploadTimeout,
    stallTimeout: stallTimeout,
    now: now,
  );

  group('refusals', () {
    for (final status in [413, 415]) {
      test('a $status refuses the server for good', () async {
        fake
          ..ackAll([_a])
          ..answer(_b, status, reason: 'no thanks');
        final queue = queueWith();

        await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a, _b]));
        final report = await queue.sync();

        final record = report.rejected.single;
        expect(record.status, QueuedUploadStatus.rejected);
        expect(record.ackedServers, [_a]);
        expect(record.rejectedServers, {_b: 'HTTP $status: no thanks'});
        expect(record.lastErrors, isEmpty);
        expect(record.remainingServers, isEmpty);
        expect((await cache.head(sha))!.pinned, isFalse);
        expect(await queue.watchPending().first, isEmpty);

        final again = await queue.sync();
        expect(again.rejected, isEmpty);
        expect(fake.calls, hasLength(1), reason: 'a refusal is not retried');

        await queue.dispose();
      });
    }

    test('a server storing another blob refuses it for good', () async {
      final other = 'ab' * 32;
      fake
        ..ackAll([_a])
        ..responders[_b] = () =>
            http.Response('{"sha256":"$other","size":8}', 201);
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a, _b]));
      final report = await queue.sync();

      final record = report.rejected.single;
      expect(record.ackedServers, [_a]);
      expect(record.rejectedServers, {_b: 'HTTP 201: stored as $other'});

      await queue.dispose();
    });

    test('a blob descriptor naming the blob sent is an ack', () async {
      fake.responders[_a] = () =>
          http.Response('{"sha256":"${sha.toUpperCase()}","size":8}', 200);
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));

      expect((await queue.sync()).delivered.single.ackedServers, [_a]);

      await queue.dispose();
    });

    test('any other status stays retryable', () async {
      fake.answer(_a, 402, reason: 'pay first');
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));
      final report = await queue.sync();

      final record = report.failed.single;
      expect(record.status, QueuedUploadStatus.pending);
      expect(record.rejectedServers, isEmpty);
      expect(record.lastErrors[_a], 'HTTP 402: pay first');

      await queue.dispose();
    });

    test('a refusal without a reason keeps its status code', () async {
      fake.answer(_a, 413);
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));
      final report = await queue.sync();

      expect(report.rejected.single.rejectedServers, {_a: 'HTTP 413'});

      await queue.dispose();
    });

    test('enqueue keeps a refusal', () async {
      fake.answer(_a, 413);
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));
      await queue.sync();
      final again = await queue.enqueue(
        sha,
        serverSet: const UrlSet.explicit([_a]),
      );
      await queue.sync();

      expect(again.status, QueuedUploadStatus.rejected);
      expect((await cache.head(sha))!.pinned, isFalse);
      expect(fake.calls, hasLength(1));

      await queue.dispose();
    });

    test('reupload(sha, server:) tries a refused server again', () async {
      fake
        ..ackAll([_a])
        ..answer(_b, 413);
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a, _b]));
      await queue.sync();

      fake.ackAll([_b]);
      final reopened = await queue.reupload(sha, server: _b);
      expect(reopened!.status, QueuedUploadStatus.pending);
      expect(reopened.rejectedServers, isEmpty);
      expect(await pinsOf(cache, sha), {holder});

      final delivered = await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
      );
      expect(delivered.ackedServers, unorderedEquals([_a, _b]));
      expect(fake.calls.last.servers, [_b]);
      expect((await cache.head(sha))!.pinned, isFalse);

      await queue.dispose();
    });

    test('reupload(sha) tries every refused server again', () async {
      fake
        ..ackAll([_a])
        ..answer(_b, 415);
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a, _b]));
      await queue.sync();

      fake.ackAll([_b]);
      final reopened = await queue.reupload(sha);
      expect(reopened!.status, QueuedUploadStatus.pending);

      final delivered = await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
      );
      expect(delivered.rejectedServers, isEmpty);
      expect(fake.calls.last.servers, unorderedEquals([_a, _b]));

      await queue.dispose();
    });

    test('a refusal of a reupload keeps the ack', () async {
      fake.ackAll([_a]);
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));
      await queue.sync();
      fake.answer(_a, 413);
      await queue.reupload(sha);
      final record = await waitFor(
        queue,
        sha,
        (r) => r.attempts == 2 && r.forcedServers == null,
      );

      expect(record.status, QueuedUploadStatus.rejected);
      expect(record.ackedServers, [_a]);
      expect(record.rejectedServers, {_a: 'HTTP 413'});
      expect((await cache.head(sha))!.pinned, isFalse);

      await queue.dispose();
    });
  });

  group('authorizations', () {
    List<String> blobsOf(Map<String, dynamic> authorization) => [
      for (final tag in authorization['tags'] as List)
        if (tag[0] == 'x') tag[1] as String,
    ];

    Future<List<String>> queueBlobs(UploadQueue queue, int count) async {
      final hashes = [sha, ...await putBlobs(cache, count - 1)];
      for (final hash in hashes) {
        await queue.enqueue(
          hash,
          serverSet: const UrlSet.explicit([_a]),
          account: alice,
        );
      }
      return hashes;
    }

    test('the records of an account share one authorization', () async {
      fake.ackAll([_a]);
      final queue = queueWith();
      final hashes = await queueBlobs(queue, 3);

      final report = await queue.sync();

      expect(report.delivered, hasLength(3));
      expect(accounts.signers[alice]!.signatures, 1);
      expect({for (final call in fake.calls) call.header}, hasLength(1));
      final authorization = fake.calls.first.authorization;
      expect(authorization['content'], 'Upload 3 blobs');
      expect(blobsOf(authorization), unorderedEquals(hashes));

      await queue.dispose();
    });

    test('an authorization covers 32 blobs at most', () async {
      fake.ackAll([_a]);
      final queue = queueWith();
      final hashes = await queueBlobs(queue, 40);

      expect((await queue.sync()).delivered, hasLength(40));

      expect(accounts.signers[alice]!.signatures, 2);
      final covered = {
        for (final call in fake.calls) call.header: blobsOf(call.authorization),
      }.values;
      expect(covered.map((blobs) => blobs.length), unorderedEquals([32, 8]));
      expect(covered.expand((blobs) => blobs), unorderedEquals(hashes));

      await queue.dispose();
    });

    test('a record queued after it gets one of its own', () async {
      fake.ackAll([_a]);
      final queue = queueWith();
      final [first, second] = await queueBlobs(queue, 2);
      await queue.sync();

      final third = (await cache.put(
        Uint8List.fromList([9]),
        type: 'image/png',
      )).sha256;
      await queue.enqueue(
        third,
        serverSet: const UrlSet.explicit([_a]),
        account: alice,
      );
      await queue.sync();

      expect(accounts.signers[alice]!.signatures, 2);
      expect(
        blobsOf(fake.calls.first.authorization),
        unorderedEquals([first, second]),
      );
      expect(blobsOf(fake.calls.last.authorization), [third]);

      await queue.dispose();
    });

    test('a signer turning it down settles every record it covers', () async {
      fake.ackAll([_a]);
      accounts.signers[alice]!.error = SignerRequestRejectedException(
        originalMessage: 'denied',
      );
      final queue = queueWith();
      await queueBlobs(queue, 2);

      final report = await queue.sync();

      expect(report.rejected, hasLength(2));
      for (final record in report.rejected) {
        expect(record.rejectionCauses, {_a: RejectionCause.signer});
      }
      expect(fake.calls, isEmpty);

      await queue.dispose();
    });

    test('a server refusing the account costs one signature more', () async {
      fake.answer(_a, 401);
      final queue = queueWith();
      await queueBlobs(queue, 5);

      for (var i = 0; i < 5; i++) {
        expect((await queue.sync()).failed, hasLength(5));
      }

      expect(accounts.signers[alice]!.signatures, 2);
      expect(
        {
          for (final call in fake.calls)
            call.header: blobsOf(call.authorization).length,
        }.values,
        [5, 1],
      );

      fake.ackAll([_a]);
      expect((await queue.sync()).delivered, hasLength(5));
      expect(accounts.signers[alice]!.signatures, 2);

      await queue.dispose();
    });

    test('a server reading one blob of it gets one per blob', () async {
      fake
        ..ackAll([_a])
        ..readingOneTag.add(_a);
      final queue = queueWith();
      final hashes = await queueBlobs(queue, 4);

      expect((await queue.sync()).delivered, hasLength(1));
      expect((await queue.sync()).delivered, hasLength(1));
      expect((await queue.sync()).delivered, hasLength(2));

      expect(accounts.signers[alice]!.signatures, 4);
      final acked = {
        for (final call in fake.calls)
          if (blobsOf(call.authorization).first == call.sha256) call.sha256,
      };
      expect(acked, unorderedEquals(hashes));

      await queue.dispose();
    });

    test('another record asks when the one asking alone is removed', () async {
      fake
        ..ackAll([_a])
        ..readingOneTag.add(_a);
      final queue = queueWith();
      await queueBlobs(queue, 3);

      final failed = {
        for (final record in (await queue.sync()).failed) record.sha256,
      };
      final asking = fake.checkCalls
          .map((call) => call.sha256!)
          .firstWhere(failed.contains);
      await queue.remove(asking, account: alice);

      final report = await queue.sync();
      expect({
        for (final record in report.delivered) record.sha256,
      }, failed.difference({asking}));
      expect(accounts.signers[alice]!.signatures, 2);

      await queue.dispose();
    });
  });

  group('records with different servers', () {
    List<String> tagsOf(FakeAttempt call, String name) => [
      for (final tag in call.authorization['tags'] as List)
        if (tag[0] == name) tag[1] as String,
    ];

    test('share no authorization', () async {
      fake.ackAll([_a, _b]);
      final queue = queueWith();
      final [onB, onBoth] = await putBlobs(cache, 2);

      for (final (hash, servers) in [
        (sha, [_a]),
        (onB, [_b]),
        (onBoth, [_a, _b]),
      ]) {
        await queue.enqueue(
          hash,
          serverSet: UrlSet.explicit(servers),
          account: alice,
        );
      }
      expect((await queue.sync()).delivered, hasLength(3));

      expect(accounts.signers[alice]!.signatures, 3);
      for (final call in fake.calls) {
        expect(tagsOf(call, 'x'), [call.sha256]);
        expect(tagsOf(call, 'server'), [
          for (final server in call.servers) Uri.parse(server).host,
        ], reason: 'no server learns of one that gets another blob');
      }

      await queue.dispose();
    });

    test('share none on two ports of one host either', () async {
      const first = 'https://a:1', second = 'https://a:2';
      fake.ackAll([first, second]);
      final queue = queueWith();
      final [other] = await putBlobs(cache, 1);

      for (final hash in [sha, other]) {
        await queue.enqueue(
          hash,
          serverSet: const UrlSet.explicit([first]),
          account: alice,
        );
      }
      await queue.sync();
      await queue.reupload(sha, account: alice, server: second);
      await queue.sync();

      expect(fake.calls.last.servers, [second]);
      expect(tagsOf(fake.calls.last, 'x'), [sha]);

      await queue.dispose();
    });

    test('a server that took the blob already sets none apart', () async {
      fake
        ..ackAll([_a])
        ..fail(_b);
      var now = 1700000000000;
      final queue = queueWith(now: () => now);
      final [other] = await putBlobs(cache, 1);
      const both = UrlSet.explicit([_a, _b]);

      await queue.enqueue(sha, serverSet: both, account: alice);
      await queue.sync();
      now += const Duration(hours: 12).inMilliseconds;
      await queue.enqueue(other, serverSet: both, account: alice);
      await queue.sync();

      expect(accounts.signers[alice]!.signatures, 2);
      expect(tagsOf(fake.calls.last, 'x'), unorderedEquals([sha, other]));

      await queue.dispose();
    });
  });

  group('a server that answers nothing', () {
    late Completer<void> silence;

    setUp(() {
      silence = Completer();
      fake.ackAll([_a, _b]);
    });

    Future<void> silent(String server) =>
        server == _a ? silence.future : Future.value();

    Future<void> expectOnlyAWaits() async {
      final queue = queueWith();
      await queue.upload(sha, serverSet: const UrlSet.explicit([_a, _b]));
      await waitFor(queue, sha, (r) => r.ackedServers.contains(_b));
      expect([for (final u in fake.uploads) u.url.origin], [_b]);

      silence.complete();
      await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
      );
      await queue.dispose();
    }

    test('to OPTIONS holds back no other', () async {
      fake.beforeOptions = silent;
      await expectOnlyAWaits();
    });

    test('to the BUD-06 check holds back no other', () async {
      fake.beforeCheck = silent;
      await expectOnlyAWaits();
    });
  });

  group('endpoints', () {
    List<String> uploadPaths() => [for (final r in fake.uploads) r.url.path];

    test(
      'a server advertising PUT at /<sha256> gets the upload there',
      () async {
        fake
          ..advertise([_a], 'OPTIONS, GET, HEAD, PUT, POST')
          ..ackAll([_a]);
        final queue = queueWith();
        final [other] = await putBlobs(cache, 1);

        await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));
        await queue.enqueue(other, serverSet: const UrlSet.explicit([_a]));
        final report = await queue.sync();

        expect(report.delivered, hasLength(2));
        expect(uploadPaths(), unorderedEquals(['/$sha', '/$other']));
        expect(fake.options, hasLength(1), reason: 'asked once while it runs');
        expect(fake.options.single.headers, isNot(contains('authorization')));

        await queue.dispose();
      },
    );

    test('a server without both method lists gets PUT /upload', () async {
      fake.ackAll([_a, _b]);
      fake.optionsResponders[_a] = () =>
          http.Response('', 204, headers: {'allow': 'OPTIONS, PUT'});
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a, _b]));
      await queue.sync();

      expect(uploadPaths(), ['/upload', '/upload']);

      await queue.dispose();
    });

    test('a path upload the server lacks gives way to PUT /upload', () async {
      fake
        ..advertise([_a], 'OPTIONS, PUT')
        ..withoutPathUpload.add(_a)
        ..ackAll([_a]);
      final queue = queueWith();
      final [other] = await putBlobs(cache, 1);

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));
      expect((await queue.sync()).delivered, hasLength(1));
      await queue.enqueue(other, serverSet: const UrlSet.explicit([_a]));
      expect((await queue.sync()).delivered, hasLength(1));

      expect(uploadPaths(), ['/$sha', '/upload', '/upload']);

      await queue.dispose();
    });

    test('a 409 to a path upload refuses the server for good', () async {
      fake
        ..advertise([_a], 'OPTIONS, PUT')
        ..answer(_a, 409, reason: 'hash mismatch');
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));
      final report = await queue.sync();

      expect(report.rejected.single.rejectedServers, {
        _a: 'HTTP 409: hash mismatch',
      });

      await queue.dispose();
    });

    test('a 409 to PUT /upload stays retryable', () async {
      fake.answer(_a, 409);
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));
      final report = await queue.sync();

      expect(report.failed.single.lastErrors, {_a: 'HTTP 409'});

      await queue.dispose();
    });

    test('a server OPTIONS gets no answer from is asked again', () async {
      fake.ackAll([_a]);
      fake.optionsResponders[_a] = () => throw http.ClientException('down');
      final queue = queueWith();
      final [other] = await putBlobs(cache, 1);

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));
      await queue.sync();
      await queue.enqueue(other, serverSet: const UrlSet.explicit([_a]));
      await queue.sync();

      expect(fake.options, hasLength(2));
      expect(uploadPaths(), ['/upload', '/upload']);

      await queue.dispose();
    });

    for (final status in [429, 500, 502, 503, 504, 521]) {
      test('a server answering $status to OPTIONS is asked again', () async {
        fake.answer(_a, status);
        fake.optionsResponders[_a] = () => http.Response('', status);
        final queue = queueWith();

        await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));
        expect((await queue.sync()).failed, hasLength(1));
        fake
          ..advertise([_a], 'OPTIONS, PUT')
          ..ackAll([_a]);
        expect((await queue.sync()).delivered, hasLength(1));

        expect(fake.options, hasLength(2));
        expect(uploadPaths(), ['/upload', '/$sha']);

        await queue.dispose();
      });
    }

    for (final status in [404, 501]) {
      test(
        'a server answering $status to OPTIONS is not asked again',
        () async {
          fake.ackAll([_a]);
          fake.optionsResponders[_a] = () => http.Response('', status);
          final queue = queueWith();
          final [other] = await putBlobs(cache, 1);

          await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));
          await queue.sync();
          await queue.enqueue(other, serverSet: const UrlSet.explicit([_a]));
          await queue.sync();

          expect(fake.options, hasLength(1));

          await queue.dispose();
        },
      );
    }
  });

  group('BUD-06 check', () {
    test('a server refusing the check never receives the blob', () async {
      fake
        ..ackAll([_a, _b])
        ..answerCheck(_b, 413, reason: 'max 10 MB');
      final queue = queueWith();

      await queue.enqueue(
        sha,
        serverSet: const UrlSet.explicit([_a, _b]),
        account: alice,
      );
      final report = await queue.sync();

      final check = fake.checkCalls.single;
      expect(check.sha256, sha);
      expect(check.contentLength, blobBytes().length);
      expect(check.servers, [_a, _b]);
      expect(check.contentType, 'image/png');
      expect(check.pubkey, alice);
      expect(fake.calls.single.servers, [_a]);
      expect(
        fake.calls.single.authorization,
        check.authorization,
        reason: 'one signature covers the check and the upload',
      );
      expect(accounts.signers[alice]!.signatures, 1);
      expect(report.rejected.single.rejectedServers, {
        _b: 'HTTP 413: max 10 MB',
      });

      await queue.dispose();
    });

    test('a refusal from every server skips the upload', () async {
      fake
        ..ackAll([_a])
        ..answerCheck(_a, 413);
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));
      final report = await queue.sync();

      expect(fake.calls, isEmpty);
      expect(report.rejected.single.attempts, 1);

      await queue.dispose();
    });

    test('an inconclusive check lets the upload go ahead', () async {
      fake
        ..ackAll([_a, _b])
        ..answerCheck(_a, 404)
        ..answerCheck(_b, 500);
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a, _b]));
      final report = await queue.sync();

      expect(fake.calls.single.servers, [_a, _b]);
      expect(report.delivered.single.sha256, sha);

      await queue.dispose();
    });

    for (final status in [401, 402, 403]) {
      test('a $status to the check holds the upload back', () async {
        fake
          ..ackAll([_a, _b])
          ..answerCheck(_b, status, reason: 'not now');
        final queue = queueWith();

        await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a, _b]));
        final report = await queue.sync();

        expect(fake.calls.single.servers, [_a]);
        final record = report.failed.single;
        expect(record.ackedServers, [_a]);
        expect(record.lastErrors, {_b: 'HTTP $status: not now'});
        expect(record.rejectedServers, isEmpty);
        expect(record.onlineFailures, 1);

        fake.checkResponders.remove(_b);
        expect((await queue.sync()).delivered.single.ackedServers, [_a, _b]);

        await queue.dispose();
      });
    }

    test('a failing check lets the upload go ahead', () async {
      fake
        ..ackAll([_a])
        ..checkError = http.ClientException('offline');
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));
      final report = await queue.sync();

      expect(fake.checkCalls, hasLength(1));
      expect(report.delivered.single.sha256, sha);

      await queue.dispose();
    });

    test('a check without an answer in time is aborted', () async {
      fake
        ..ackAll([_a, _b])
        ..beforeCheck = (server) =>
            server == _b ? Completer<void>().future : Future.value();
      final queue = queueWith(
        checkUploadTimeout: const Duration(milliseconds: 50),
      );

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a, _b]));
      final report = await queue.sync();

      expect(fake.aborted.single.method, 'HEAD');
      expect(fake.aborted.single.url.toString(), '$_b/upload');
      expect(fake.calls.single.servers, [_a, _b]);
      expect(report.delivered.single.sha256, sha);

      await queue.dispose();
    });

    test('blobs under checkUploadMinSize are not checked', () async {
      fake
        ..ackAll([_a])
        ..answerCheck(_a, 413);
      final queue = queueWith(checkUploadMinSize: blobBytes().length + 1);

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));
      final report = await queue.sync();

      expect(fake.checkCalls, isEmpty);
      expect(report.delivered.single.sha256, sha);

      await queue.dispose();
    });

    for (final status in [400, 401, 402, 403, 404, 500, 507]) {
      test('a $status to an upload has the next ones checked', () async {
        fake
          ..answer(_a, status)
          ..answerCheck(_a, 403);
        final queue = queueWith(checkUploadMinSize: blobBytes().length + 1);
        final [other] = await putBlobs(cache, 1);

        await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));
        await queue.sync();
        expect(fake.uploads, hasLength(1));
        expect(fake.checkCalls, isEmpty);

        for (var i = 0; i < 3; i++) {
          final record = (await queue.sync()).failed.single;
          expect(record.lastErrors, {_a: 'HTTP 403'});
        }
        expect(fake.uploads, hasLength(1), reason: 'its bytes are not resent');
        expect(fake.checkCalls, hasLength(3));

        fake
          ..ackAll([_a])
          ..checkResponders.remove(_a);
        expect((await queue.sync()).delivered, hasLength(1));
        expect(fake.checkCalls, hasLength(4));

        await queue.enqueue(other, serverSet: const UrlSet.explicit([_a]));
        expect((await queue.sync()).delivered, hasLength(1));
        expect(fake.checkCalls, hasLength(4), reason: 'it takes blobs again');

        await queue.dispose();
      });
    }

    test('a blob denied before a restart is checked after it', () async {
      fake
        ..answer(_a, 400)
        ..answerCheck(_a, 403);
      for (var launch = 0; launch < 3; launch++) {
        final queue = queueWith(checkUploadMinSize: blobBytes().length + 1);
        if (launch == 0) {
          await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));
        }
        await queue.sync();
        await queue.dispose();
      }
      expect(fake.uploads, hasLength(1));
      expect(fake.checkCalls, hasLength(2));
    });
  });

  group('requests', () {
    const port = 'https://b.example:8443';

    test(
      'one BUD-11 authorization covers every server of an attempt',
      () async {
        fake.ackAll([_a, port]);
        final queue = queueWith(now: () => 1700000000000);

        await queue.enqueue(
          sha,
          serverSet: const UrlSet.explicit([_a, port]),
          account: alice,
        );
        await queue.sync();

        final attempt = fake.calls.single;
        expect(attempt.servers, [_a, port]);
        expect(attempt.sha256, sha);
        expect(attempt.contentType, 'image/png');
        expect(attempt.contentLength, blobBytes().length);
        expect(attempt.pubkey, alice);
        expect(attempt.header, matches(RegExp(r'^Nostr [A-Za-z0-9_-]+$')));
        expect(attempt.authorization['kind'], 24242);
        expect(attempt.authorization['created_at'], 1700000000);
        expect(attempt.authorization['content'], 'Upload blob');
        expect(attempt.authorization['tags'], [
          ['t', 'upload'],
          ['x', sha],
          ['expiration', '${1700000000 + 24 * 60 * 60}'],
          ['server', 'a'],
          ['server', 'b.example'],
        ]);

        await queue.dispose();
      },
    );

    test('an attempt streams the blob to each server', () async {
      cache = _ChunkedCache();
      await cache.put(blobBytes(), type: 'image/png');
      final lengths = <String, int?>{};
      final bodies = <String, List<int>>{};
      final client = MockClient.streaming((request, body) async {
        if (request.method == 'PUT') {
          lengths['${request.url}'] = request.contentLength;
          bodies['${request.url}'] = await body.toBytes();
        }
        return http.StreamedResponse(const Stream.empty(), 200);
      });
      final queue = queueWith(httpClient: client);

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a, _b]));
      final report = await queue.sync();

      expect(report.delivered.single.sha256, sha);
      expect(lengths, {
        '$_a/upload': blobBytes().length,
        '$_b/upload': blobBytes().length,
      });
      expect(bodies, {'$_a/upload': blobBytes(), '$_b/upload': blobBytes()});

      await queue.dispose();
    });

    test('a record without an account gets a new key each attempt', () async {
      fake.fail(_a);
      final queue = queueWith();

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));
      await queue.sync();
      await queue.sync();

      final events = [
        for (final attempt in fake.calls)
          Nip01Event.fromJson(attempt.authorization),
      ];
      expect(events, hasLength(2));
      final verifier = Bip340EventVerifier();
      for (final event in events) {
        expect(await verifier.verify(event), isTrue);
      }
      expect(events.first.pubkey, isNot(events.last.pubkey));

      await queue.dispose();
    });

    test(
      'the retries of a record under an account reuse its authorization',
      () async {
        fake.fail(_a);
        final queue = queueWith();

        await queue.enqueue(
          sha,
          serverSet: const UrlSet.explicit([_a]),
          account: alice,
        );
        await queue.sync();
        await queue.sync();

        expect(fake.calls, hasLength(2));
        expect(fake.calls.last.header, fake.calls.first.header);
        expect(accounts.signers[alice]!.signatures, 1);

        await queue.dispose();
      },
    );

    test('a server the authorization does not cover gets a new one', () async {
      fake
        ..fail(_a)
        ..ackAll([_b]);
      final queue = queueWith();

      await queue.enqueue(
        sha,
        serverSet: const UrlSet.explicit([_a]),
        account: alice,
      );
      await queue.sync();
      await queue.reupload(sha, account: alice, server: _b);
      await queue.sync();

      expect(accounts.signers[alice]!.signatures, 2);
      expect(fake.calls.last.servers, unorderedEquals([_a, _b]));
      expect(fake.calls.last.authorization['tags'], [
        ['t', 'upload'],
        ['x', sha],
        ['expiration', isA<String>()],
        ['server', 'b'],
        ['server', 'a'],
      ]);

      await queue.dispose();
    });

    test('an authorization is signed again after 12 hours', () async {
      fake.fail(_a);
      var now = 1700000000000;
      final queue = queueWith(now: () => now);

      await queue.enqueue(
        sha,
        serverSet: const UrlSet.explicit([_a]),
        account: alice,
      );
      await queue.sync();
      now += const Duration(hours: 12).inMilliseconds - 1;
      await queue.sync();
      expect(accounts.signers[alice]!.signatures, 1);

      now += 1;
      await queue.sync();
      expect(accounts.signers[alice]!.signatures, 2);
      expect(fake.calls.last.authorization['created_at'], now ~/ 1000);

      await queue.dispose();
    });

    test('a clock set back signs the authorization again', () async {
      fake.fail(_a);
      var now = 1700000000000;
      final queue = queueWith(now: () => now);

      await queue.enqueue(
        sha,
        serverSet: const UrlSet.explicit([_a]),
        account: alice,
      );
      await queue.sync();
      now -= 1000;
      await queue.sync();

      expect(accounts.signers[alice]!.signatures, 2);

      await queue.dispose();
    });

    test('a signature under another pubkey fails the attempt', () async {
      fake.ackAll([_a]);
      accounts.signers[alice]!.signsAs = bob;
      final queue = queueWith();

      await queue.enqueue(
        sha,
        serverSet: const UrlSet.explicit([_a]),
        account: alice,
      );
      final report = await queue.sync();

      expect(report.failed.single.lastErrors[_a], contains(bob));
      expect(fake.calls, isEmpty);

      await queue.dispose();
    });

    test('an ack is saved without waiting for a slower server', () async {
      final gate = Completer<void>();
      fake
        ..ackAll([_a, _b])
        ..beforeUpload = (server) =>
            server == _b ? gate.future : Future.value();
      final queue = queueWith();

      await queue.upload(sha, serverSet: const UrlSet.explicit([_a, _b]));
      final partial = await waitFor(
        queue,
        sha,
        (r) => r.ackedServers.isNotEmpty,
      );
      expect(partial.ackedServers, [_a]);
      expect(partial.attempts, 0);

      gate.complete();
      final delivered = await waitFor(
        queue,
        sha,
        (r) => r.status == QueuedUploadStatus.delivered,
      );
      expect(delivered.ackedServers, [_a, _b]);
      expect(delivered.attempts, 1);

      await queue.dispose();
    });

    test('an upload without progress for stallTimeout is aborted', () async {
      final queue = queueWith(
        httpClient: MockClient.streaming(
          (request, body) => request.method != 'PUT'
              ? Future.value(http.StreamedResponse(const Stream.empty(), 200))
              : Completer<http.StreamedResponse>().future,
        ),
        stallTimeout: const Duration(milliseconds: 50),
      );

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));
      final report = await queue.sync().timeout(const Duration(seconds: 1));

      expect(report.failed.single.lastErrors[_a], startsWith('no progress'));

      await queue.dispose();
    });

    test('an upload making progress outlasts stallTimeout', () async {
      cache = _ChunkedCache();
      await cache.put(blobBytes(), type: 'image/png');
      final client = MockClient.streaming((request, body) async {
        if (request.method == 'PUT') {
          await for (final _ in body) {
            await Future.delayed(const Duration(milliseconds: 30));
          }
        }
        return http.StreamedResponse(const Stream.empty(), 200);
      });
      final queue = queueWith(
        httpClient: client,
        stallTimeout: const Duration(milliseconds: 100),
      );

      await queue.enqueue(sha, serverSet: const UrlSet.explicit([_a]));
      final report = await queue.sync();

      expect(report.delivered.single.ackedServers, [_a]);

      await queue.dispose();
    });

    test('an upload making progress outlasts stallTimeout when the cache gives '
        'the blob whole', () async {
      const chunk = 64 * 1024;
      final bytes = Uint8List(8 * chunk);
      final blob = await cache.put(bytes, type: 'image/png');
      final client = MockClient.streaming((request, body) async {
        if (request.method == 'PUT') {
          await for (final taken in body) {
            await Future.delayed(
              const Duration(milliseconds: 30) * (taken.length / chunk),
            );
          }
        }
        return http.StreamedResponse(const Stream.empty(), 200);
      });
      final queue = queueWith(
        httpClient: client,
        stallTimeout: const Duration(milliseconds: 100),
      );

      await queue.enqueue(blob.sha256, serverSet: const UrlSet.explicit([_a]));
      final report = await queue.sync();

      expect(report.failed, isEmpty);
      expect(report.delivered.single.ackedServers, [_a]);

      await queue.dispose();
    });

    test('dispose aborts an upload without counting the attempt', () async {
      fake
        ..ackAll([_a, _b])
        ..beforeUpload = (server) =>
            server == _b ? Completer<void>().future : Future.value();
      final queue = queueWith();

      await queue.upload(sha, serverSet: const UrlSet.explicit([_a, _b]));
      await waitFor(queue, sha, (r) => r.ackedServers.isNotEmpty);
      await queue.dispose().timeout(const Duration(seconds: 1));

      expect(fake.aborted.single.url.toString(), '$_b/upload');
      final record = (await storedRecord(store, sha))!;
      expect(record.ackedServers, [_a]);
      expect(record.lastErrors, isEmpty);
      expect(record.attempts, 0);
      expect(await pinsOf(cache, sha), {holder});
    });

    test('dispose does not wait for a client ignoring the abort', () async {
      final queue = queueWith(
        httpClient: MockClient((_) => Completer<http.Response>().future),
      );

      await queue.upload(sha, serverSet: const UrlSet.explicit([_a]));
      await Future.delayed(const Duration(milliseconds: 20));
      await queue.dispose().timeout(const Duration(seconds: 1));

      expect((await storedRecord(store, sha))!.attempts, 0);
    });

    test('dispose does not wait for a pending signature', () async {
      fake.ackAll([_a]);
      accounts.signers[alice]!.gate = Completer<void>().future;
      final queue = queueWith();

      await queue.upload(
        sha,
        serverSet: const UrlSet.explicit([_a]),
        account: alice,
      );
      await Future.delayed(const Duration(milliseconds: 20));
      await queue.dispose().timeout(const Duration(seconds: 1));

      expect(fake.calls, isEmpty);
      final key = QueuedUpload.keyFor(sha256: sha, account: alice);
      expect((await storedRecord(store, key))!.attempts, 0);
    });

    test('dispose leaves open the client it was given', () async {
      var closed = false;
      final client = _ClosingClient(fake.client, () => closed = true);
      final queue = queueWith(httpClient: client);

      await queue.dispose();
      expect(closed, isFalse);
    });
  });
}

/// Serves its blobs one byte per chunk, and never whole.
class _ChunkedCache extends MemoryBlossomCache {
  @override
  Future<Uint8List?> get(String sha256) =>
      throw UnsupportedError('read through getStream');

  @override
  Future<Stream<List<int>>?> getStream(
    String sha256, {
    int start = 0,
    int? end,
  }) async {
    final bytes = await super.get(sha256);
    if (bytes == null) return null;
    return Stream.fromIterable([
      for (final byte in bytes.sublist(start, end)) [byte],
    ]);
  }
}

class _ClosingClient extends http.BaseClient {
  _ClosingClient(this._inner, this._onClose);

  final http.Client _inner;
  final void Function() _onClose;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);

  @override
  void close() => _onClose();
}
