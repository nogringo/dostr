import 'dart:async';

import 'package:http/http.dart' show RequestAbortedException;

import '../../entities/blob_upload_progress.dart';
import '../../entities/blossom_blobs.dart';

/// One upload on its way to the servers, started by `Blossom.uploadBlob`,
/// `uploadBlobFromFile` or `uploadBlobFromStream`, or by `Files`.
///
/// It starts when it is asked for, whether or not anything listens to it:
/// wait on [done] for how each server answered, and listen to [progress] to
/// follow it meanwhile.
final class BlobUpload {
  final _progress = StreamController<BlobUploadProgress>.broadcast();
  final _done = Completer<List<BlobUploadResult>>();
  late final StreamSubscription<BlobUploadProgress> _uploading;
  final void Function()? _onAbort;
  BlobUploadProgress? _latest;

  /// Starts [upload], whose last progress says how each server answered.
  /// [onAbort] ends what [upload] waits on when [abort] is called, such as a
  /// request a cancelled stream would let finish.
  BlobUpload(Stream<BlobUploadProgress> upload, {void Function()? onAbort})
    : _onAbort = onAbort {
    // an upload nobody waits on has nobody to fail in front of
    _done.future.ignore();
    _uploading = upload.listen(
      (progress) {
        _latest = progress;
        _progress.add(progress);
      },
      onError: _end,
      onDone: _end,
      cancelOnError: true,
    );
  }

  void _end([Object? error, StackTrace? stackTrace]) {
    if (_done.isCompleted) return;
    final latest = _latest;
    if (error != null) {
      _done.completeError(error, stackTrace);
    } else if (latest == null) {
      _done.completeError(StateError('The upload ended without a progress'));
    } else {
      _done.complete(latest.completedUploads);
    }
    unawaited(_progress.close());
  }

  /// Where the upload stands: the latest progress first, when there is one,
  /// then each one that follows, closed once the upload is over. It never
  /// ends with an error: [done] says why an upload failed.
  Stream<BlobUploadProgress> get progress => Stream.multi((listener) {
    if (_latest case final latest?) listener.add(latest);
    if (_done.isCompleted) {
      unawaited(listener.close());
      return;
    }
    final following = _progress.stream.listen(
      listener.add,
      onDone: listener.close,
    );
    listener.onCancel = following.cancel;
  });

  /// How each server answered, once the upload is over. Check
  /// [BlobUploadResult.success]: a server that failed is a result, not an
  /// error.
  ///
  /// Completes with an error when the upload could not go on: a
  /// `BlossomNoServerListException` with no server to send it to, a
  /// `BlossomAuthUnavailableException` with nobody to sign it, a
  /// `RequestAbortedException` once it was aborted.
  Future<List<BlobUploadResult>> get done => _done.future;

  /// Ends the upload, as its `abortTrigger` would: the requests it waits on
  /// are aborted, a mirror included, no other server is tried, and [done]
  /// completes with a `RequestAbortedException`. Does nothing once the upload
  /// is over.
  void abort() {
    if (_done.isCompleted) return;
    _onAbort?.call();
    // the requests it aborted end with an error nobody is left to hear
    _uploading.cancel().ignore();
    _end(RequestAbortedException());
  }
}
