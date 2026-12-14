import 'queued_upload.dart';

/// What `UploadQueue.sync` did, each record it considered in one list, in the
/// order they were queued.
class SyncReport {
  /// Records that every server has accepted.
  final List<QueuedUpload> delivered;

  /// Records attempted that still owe the blob to at least one server. Each
  /// server's reason is in [QueuedUpload.lastErrors], or in
  /// [QueuedUpload.resolutionError] while the server set is unresolved.
  final List<QueuedUpload> failed;

  /// Records settled with at least one server refusing the blob for good, or
  /// cut off by the queue. Each server's reason is in
  /// [QueuedUpload.rejectedServers].
  final List<QueuedUpload> rejected;

  /// Records left untouched because nothing can sign for them right now: their
  /// account is missing from the queue's accounts or cannot sign.
  final List<QueuedUpload> skipped;

  /// Records whose attempt had not finished when the `timeout` of
  /// `UploadQueue.sync` passed, such as one whose signer has not answered.
  /// The attempt goes on in the background.
  final List<QueuedUpload> unfinished;

  const SyncReport({
    required this.delivered,
    required this.failed,
    required this.rejected,
    required this.skipped,
    this.unfinished = const [],
  });
}
