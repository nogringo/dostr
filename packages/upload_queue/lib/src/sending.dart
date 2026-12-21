import 'dart:async';

import 'package:dostr_blossom_url/dostr_blossom_url.dart';

import 'delivery.dart';
import 'queued_upload.dart';
import 'unreachable_servers.dart';

/// One attempt in flight at a record. Attempts at the same record overlap as
/// long as they share no server.
final class Sending {
  /// The record as it was when the attempt started.
  final QueuedUpload record;

  /// The servers the record owed then, save those another attempt was sending
  /// it to.
  final List<BlossomServerUrl> owed;

  /// The owed servers left out while they wait out their backoff.
  final Map<BlossomServerUrl, UnreachableServer> waiting;

  /// The servers it sends the blob to: those `reupload` forced and the owed
  /// servers not [waiting].
  final Set<BlossomServerUrl> targets;

  /// The attempts in flight at the record, this one included, as they come and
  /// go.
  final Set<Sending> inFlight;

  final int startedAt;

  final Stops stops = Stops();

  /// Whether the signer answered, so that only the servers are left to wait
  /// for.
  bool authorized = false;

  /// Whether `enqueue` or `reupload` made the record due meanwhile, so that
  /// this attempt does not put it off by a backoff.
  bool madeDue = false;

  /// Whether a call asked for one of [targets] again meanwhile.
  bool askedAgain = false;

  final Completer<void> _stored = Completer();
  final Completer<void> _done = Completer();

  Sending({
    required this.record,
    required this.owed,
    required this.waiting,
    required this.targets,
    required this.inFlight,
    required this.startedAt,
  });

  Iterable<Sending> get others =>
      inFlight.where((sending) => !identical(sending, this));

  /// Completes once a server of [targets] took the blob, never if none does.
  Future<void> get firstStored => _stored.future;

  /// Completes once the attempt is recorded or abandoned.
  Future<void> get done => _done.future;

  void markStored() {
    if (!_stored.isCompleted) _stored.complete();
  }

  void markDone() => _done.complete();

  /// Whether [current], the record as it is now, asks for one of [targets]
  /// beyond this attempt: it is still owed, or `reupload` pushes to it anew.
  bool isAskedBy(QueuedUpload current) =>
      current.remainingServers.any(targets.contains) ||
      (current.forcedServers ?? const []).any(
        (server) =>
            targets.contains(server) &&
            record.pushes[server] != current.pushes[server],
      );
}
