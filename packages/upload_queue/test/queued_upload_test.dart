import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_upload_queue/src/queued_upload.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:test/test.dart';

final String _sha = 'a' * 64;

BlossomServerUrl _server(String url) => BlossomServerUrl.tryParse(url)!;

QueuedUpload _record({
  String? account,
  List<String> servers = const ['https://a', 'https://b'],
  UrlSet? pendingServerSet,
}) => newQueuedUpload(
  sha256: _sha,
  account: account,
  contentType: 'image/png',
  servers: servers.map(_server).toList(),
  pendingServerSet: pendingServerSet,
  now: 0,
);

void main() {
  test('keyFor composes account and sha256, bare without an account', () {
    expect(QueuedUpload.keyFor(sha256: _sha), _sha);
    expect(QueuedUpload.keyFor(sha256: _sha, account: 'pk'), 'pk|$_sha');
    expect(_record(account: 'pk').key, 'pk|$_sha');
  });

  test('status follows acks and refusals', () {
    final record = _record();
    expect(record.status, QueuedUploadStatus.pending);
    expect(record.remainingServers, ['https://a', 'https://b']);

    final acked = record.copyWith(ackedServers: [_server('https://a')]);
    expect(acked.remainingServers, ['https://b']);
    expect(acked.answeredByAll, isFalse);

    final answered = acked.copyWith(
      rejectedServers: {_server('https://b'): 'HTTP 413'},
    );
    expect(answered.answeredByAll, isTrue);
    expect(answered.remainingServers, isEmpty);
    expect(
      answered.status,
      QueuedUploadStatus.pending,
      reason: 'a record settles when the queue says so',
    );
    expect(
      answered.copyWith(deliveredAt: 1).status,
      QueuedUploadStatus.rejected,
    );
    expect(
      acked
          .copyWith(
            ackedServers: [_server('https://a'), _server('https://b')],
            deliveredAt: 1,
          )
          .status,
      QueuedUploadStatus.delivered,
    );
  });

  test('rejectionCauses tells a refusal from a cut-off of the queue', () {
    final record =
        _record(
          servers: const ['https://a', 'https://b', 'https://c'],
        ).copyWith(
          rejectedServers: {
            _server('https://a'): 'HTTP 413: too large',
            _server('https://b'): 'signer-refused: denied',
            _server('https://c'): 'gave-up: HTTP 402',
          },
        );
    expect(record.rejectionCauses, {
      'https://a': RejectionCause.server,
      'https://b': RejectionCause.signer,
      'https://c': RejectionCause.gaveUp,
    });
    expect(_record().rejectionCauses, isEmpty);
  });

  test('a server set to resolve keeps the record unanswered', () {
    final record = _record(
      servers: const [],
      pendingServerSet: const UrlSet.blossom('pk'),
    );
    expect(record.answeredByAll, isFalse);
    expect(record.remainingServers, isEmpty);
  });

  test('its lists and maps cannot be changed', () {
    final record = _record().copyWith(
      lastErrors: {_server('https://a'): 'offline'},
      deniedUntil: {_server('https://a'): 1},
      denials: {_server('https://a'): 1},
      forcedServers: [_server('https://a')],
    );
    expect(
      () => record.servers.add(_server('https://c')),
      throwsUnsupportedError,
    );
    expect(() => record.lastErrors.clear(), throwsUnsupportedError);
    expect(() => record.rejectedServers.clear(), throwsUnsupportedError);
    expect(() => record.deniedUntil.clear(), throwsUnsupportedError);
    expect(() => record.denials.clear(), throwsUnsupportedError);
    expect(() => record.ackedServers.clear(), throwsUnsupportedError);
    expect(() => record.forcedServers!.clear(), throwsUnsupportedError);
  });

  test('equals a record holding the same', () {
    final record = _record().copyWith(
      lastErrors: {_server('https://a'): 'offline'},
    );
    final same = queuedUploadFromMap(record.toMap());

    expect(same, record);
    expect(same.hashCode, record.hashCode);
    expect(record.copyWith(attempts: 1), isNot(record));
    expect(record.copyWith(lastErrors: const {}), isNot(record));
    expect(
      record.copyWith(deniedUntil: {_server('https://a'): 1}),
      isNot(record),
    );
    expect(record.copyWith(denials: {_server('https://a'): 1}), isNot(record));
    expect(
      record.copyWith(forcedServers: [_server('https://a')]),
      isNot(record),
    );
    expect(
      record.copyWith(heldBackServers: [_server('https://a')]),
      isNot(record),
    );
  });

  test('fromMap holds back the servers that failed of a record stored '
      'without', () {
    final map = _record()
        .copyWith(lastErrors: {_server('https://a'): 'HTTP 503'})
        .toMap();
    expect(queuedUploadFromMap(map).readyServers, ['https://a', 'https://b']);
    map.remove('heldBackServers');
    expect(queuedUploadFromMap(map).readyServers, ['https://b']);
  });

  test('toString shows where the record stands', () {
    final record = _record(account: 'pk').copyWith(
      ackedServers: [_server('https://a')],
      lastErrors: {_server('https://b'): 'HTTP 503'},
    );

    expect(
      '$record',
      'QueuedUpload($_sha, account: pk, pending, '
          'servers: [https://a, https://b], acked: [https://a], '
          'lastErrors: {https://b: HTTP 503})',
    );
  });

  test('toMap then fromMap gives the record back', () {
    final original =
        _record(
          account: 'pk',
          servers: const ['https://a', 'https://b', 'https://c'],
          pendingServerSet: UrlSet.fallback([
            const UrlSet.blossom('pk'),
            const UrlSet.explicit(['https://d']),
          ]),
        ).copyWith(
          resolutionAttempts: 2,
          resolutionError: 'offline',
          ackedServers: [_server('https://a')],
          lastErrors: {_server('https://b'): 'HTTP 500'},
          rejectedServers: {_server('https://c'): 'HTTP 413: too big'},
          deniedUntil: {_server('https://b'): 30},
          denials: {_server('https://b'): 2},
          attempts: 3,
          onlineFailures: 2,
          failingSince: 15,
          failingAttempts: 2,
          firstAttemptAt: 10,
          lastAttemptAt: 20,
          nextAttemptAt: 30,
          nextResolutionAt: 35,
          deliveredAt: 40,
          forcedServers: [_server('https://b')],
        );
    final restored = queuedUploadFromMap(original.toMap());

    expect(restored.key, original.key);
    expect(restored.account, 'pk');
    expect(restored.contentType, 'image/png');
    expect(restored.servers, original.servers);
    expect(restored.pendingServerSet, original.pendingServerSet);
    expect(restored.resolutionAttempts, 2);
    expect(restored.resolutionError, 'offline');
    expect(restored.ackedServers, original.ackedServers);
    expect(restored.lastErrors, original.lastErrors);
    expect(restored.rejectedServers, original.rejectedServers);
    expect(restored.deniedUntil, original.deniedUntil);
    expect(restored.denials, original.denials);
    expect(restored.attempts, 3);
    expect(restored.onlineFailures, 2);
    expect(restored.failingSince, 15);
    expect(restored.failingAttempts, 2);
    expect(restored.firstAttemptAt, 10);
    expect(restored.lastAttemptAt, 20);
    expect(restored.nextAttemptAt, 30);
    expect(restored.nextResolutionAt, 35);
    expect(restored.deliveredAt, 40);
    expect(restored.createdAt, 0);
    expect(restored.forcedServers, original.forcedServers);
  });

  test('toMap gives JSON-compatible values', () {
    final map = _record(
      pendingServerSet: const UrlSet.blossom('pk'),
    ).copyWith(lastErrors: {_server('https://a'): 'offline'}).toMap();

    expect(map['servers'], isA<List<String>>());
    expect(map['lastErrors'], isA<Map<String, String>>());
    expect(map['pendingServerSet'], isA<Map<String, Object?>>());
  });

  test('fromMap reads a record of blossom_upload_queue_shim_for_ndk', () {
    final restored = queuedUploadFromMap({
      'sha256': _sha,
      'pubkey': 'pk',
      'contentType': null,
      'servers': ['https://A/', 'https://a', 'not a server'],
      'ackedServers': ['https://a'],
      'lastErrors': {'not a server': 'offline'},
      'rejectedServers': <String, String>{},
      'attempts': 1,
      'firstAttemptAt': 5,
      'lastAttemptAt': 5,
      'nextAttemptAt': 9,
      'deliveredAt': 6,
      'createdAt': 4,
      'forcedServers': null,
      'pendingServerSet': null,
      'resolutionAttempts': 0,
      'resolutionError': null,
      'pinnedByShim': true,
    });

    expect(restored.account, 'pk');
    expect(restored.servers, ['https://a']);
    expect(restored.ackedServers, ['https://a']);
    expect(restored.lastErrors, isEmpty);
    expect(restored.status, QueuedUploadStatus.delivered);
    expect(restored.forcedServers, isNull);
  });

  test('fromMap dates the lookup of a record stored without', () {
    final map = _record(
      pendingServerSet: const UrlSet.blossom('pk'),
    ).copyWith(nextAttemptAt: 3).toMap()..remove('nextResolutionAt');
    expect(queuedUploadFromMap(map).nextResolutionAt, 3);

    final resolved = queuedUploadFromMap({...map, 'pendingServerSet': null});
    expect(resolved.nextResolutionAt, isNull);
  });

  test('fromMap reads a record written before server sets', () {
    final restored = queuedUploadFromMap({
      'sha256': _sha,
      'pubkey': null,
      'servers': ['https://a'],
      'ackedServers': <String>[],
      'lastErrors': <String, String>{},
      'attempts': 0,
      'nextAttemptAt': 0,
      'createdAt': 0,
    });

    expect(restored.account, isNull);
    expect(restored.pendingServerSet, isNull);
    expect(restored.resolutionAttempts, 0);
    expect(restored.rejectedServers, isEmpty);
    expect(restored.deniedUntil, isEmpty);
    expect(restored.denials, isEmpty);
    expect(restored.status, QueuedUploadStatus.pending);
  });
}
