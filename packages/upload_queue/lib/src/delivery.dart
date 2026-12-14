import 'dart:async';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:dostr_blossom_url/dostr_blossom_url.dart';
import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:http/http.dart' as http;

import 'authorizations.dart';
import 'blossom_http.dart' as blossom;
import 'queued_upload.dart';

/// The requests of the attempts of an `UploadQueue`: signs their
/// authorization, checks a large blob with its servers (BUD-06), then sends
/// it to them (BUD-02).
class Delivery {
  final BlossomCache _cache;
  final http.Client _client;
  final AuthAccounts? _accounts;
  final LocalSignerFactory? _signerFactory;
  final int _checkMinSize;
  final Duration _checkTimeout;
  final int Function() _now;
  final Authorizations _authorizations = Authorizations();

  Delivery({
    required BlossomCache cache,
    required http.Client client,
    required AuthAccounts? accounts,
    required LocalSignerFactory? signerFactory,
    required int checkMinSize,
    required Duration checkTimeout,
    required int Function() now,
  }) : _cache = cache,
       _client = client,
       _accounts = accounts,
       _signerFactory = signerFactory,
       _checkMinSize = checkMinSize,
       _checkTimeout = checkTimeout,
       _now = now;

  /// Sends [record]'s blob to [targets], checking it with them first when it
  /// is large. Hands each server's answer to [onAnswer] as soon as it comes
  /// back, so a slower server never holds back the others. Returns early
  /// once [cancellation] completes.
  Future<void> send(
    QueuedUpload record,
    List<BlossomServerUrl> targets,
    Completer<void> cancellation,
    Future<void> Function(BlossomServerUrl server, blossom.BlossomAnswer answer)
    onAnswer,
  ) async {
    final descriptor = await _cache.head(record.sha256);
    if (descriptor == null) throw const _MissingBlob();
    final authorization = await _authorize(record, targets, cancellation);
    if (authorization == null) return;
    final stopped = descriptor.size < _checkMinSize
        ? const <BlossomServerUrl, blossom.BlossomAnswer>{}
        : await _check(
            record,
            targets,
            descriptor.size,
            authorization,
            cancellation.future,
          );
    if (cancellation.isCompleted) return;
    for (final MapEntry(key: server, value: answer) in stopped.entries) {
      await onAnswer(server, answer);
    }
    await Future.wait([
      for (final server in targets)
        if (!stopped.containsKey(server))
          _send((abort) async {
            final body = await _cache.getStream(record.sha256);
            if (body == null) throw const _MissingBlob();
            return blossom.upload(
              _client,
              server,
              body: body,
              size: descriptor.size,
              sha256: record.sha256,
              contentType: record.contentType,
              authorization: authorization,
              abort: abort,
            );
          }, cancellation.future).then((answer) async {
            if (answer != null) await onAnswer(server, answer);
          }),
    ]);
  }

  /// The header of the kind 24242 event every request of this attempt
  /// carries. A record queued under an account reuses the one an earlier
  /// attempt signed, see [Authorizations]. Otherwise signs one as [record]'s
  /// account, or as a new throwaway key for a record queued under none.
  /// Returns null when [cancellation] completes before the signer answers.
  Future<String?> _authorize(
    QueuedUpload record,
    List<BlossomServerUrl> targets,
    Completer<void> cancellation,
  ) async {
    final now = _now();
    final domains = blossom.serverDomains(targets);
    final account = record.account;
    if (account != null) {
      if (_authorizations.reusable(record.key, domains, now)
          case final header?) {
        return header;
      }
    }
    final signer = account == null
        ? _signerFactory!.createWithNewKeyPair()
        : _accounts?.getAccount(account) ??
              (throw StateError('no account $account to sign with'));
    final event = blossom.uploadAuthorization(
      pubkey: account ?? signer.publicKey,
      sha256: record.sha256,
      domains: domains,
      createdAt: now ~/ 1000,
      validity: Authorizations.validity,
    );
    final signed = await Future.any<Nip01Event?>([
      signer.sign(event),
      cancellation.future.then((_) => null),
    ]);
    if (signed == null) return null;
    if (signed.pubkey != event.pubkey) {
      throw StateError('signed as ${signed.pubkey} instead of ${event.pubkey}');
    }
    final header = blossom.authorizationHeader(signed);
    if (account != null) {
      _authorizations.keep(record.key, header, domains, now);
    }
    return header;
  }

  /// Asks [targets] about [record]'s blob before it is sent (BUD-06), and
  /// gives the answers that stop its upload: a refusal for good, or a denial
  /// the upload would get too. Any other answer, failure or timeout
  /// included, lets the upload go ahead.
  Future<Map<BlossomServerUrl, blossom.BlossomAnswer>> _check(
    QueuedUpload record,
    List<BlossomServerUrl> targets,
    int size,
    String authorization,
    Future<void> cancelled,
  ) async {
    final answers = await Future.wait([
      for (final target in targets)
        _send(
          (abort) => blossom.checkUpload(
            _client,
            target,
            sha256: record.sha256,
            size: size,
            contentType: record.contentType,
            authorization: authorization,
            abort: abort,
          ),
          cancelled,
          timeout: _checkTimeout,
        ),
    ]);
    return {
      for (final (i, answer) in answers.indexed)
        if (answer != null && (answer.isRefusal || answer.isDenial))
          targets[i]: answer,
    };
  }

  /// Sends one request, aborted once [cancelled] completes or [timeout]
  /// elapses. Resolves to null when cancelled. Stops waiting at that point
  /// even for a client that ignores the abort.
  Future<blossom.BlossomAnswer?> _send(
    Future<blossom.BlossomAnswer> Function(Future<void> abort) request,
    Future<void> cancelled, {
    Duration? timeout,
  }) {
    final stop = Completer<blossom.BlossomAnswer?>();
    void stopWith(blossom.BlossomAnswer? answer) {
      if (!stop.isCompleted) stop.complete(answer);
    }

    final timer = timeout == null
        ? null
        : Timer(
            timeout,
            () => stopWith(
              blossom.BlossomAnswer(
                error: 'no answer within ${timeout.inSeconds}s',
              ),
            ),
          );
    cancelled.then((_) => stopWith(null));
    return Future.any([
      stop.future,
      request(stop.future),
    ]).whenComplete(() => timer?.cancel());
  }
}

class _MissingBlob implements Exception {
  const _MissingBlob();

  @override
  String toString() => 'blob bytes missing from cache';
}
