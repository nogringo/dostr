import 'dart:async';

import 'package:dostr_blossom_url/dostr_blossom_url.dart';

/// How far the attempts in flight for a record have sent its blob.
final class UploadProgress {
  /// The size of the blob, in bytes.
  final int size;

  /// The bytes of the blob the HTTP client took so far for each server the
  /// attempts send it to. A server asked to mirror the blob takes none from
  /// the device.
  final Map<BlossomServerUrl, int> sent;

  UploadProgress._(this.size, Map<BlossomServerUrl, int> sent)
    : sent = Map.unmodifiable(sent);

  @override
  String toString() => 'UploadProgress($sent of $size bytes)';
}

/// The progress of the attempts in flight, by record key. Kept in memory
/// only: an attempt starts its own over.
class ProgressBoard {
  final Map<String, UploadProgress> _byKey = {};

  /// How many attempts send the blob of each key.
  final Map<String, int> _sending = {};
  final StreamController<(String, UploadProgress?)> _changes =
      StreamController.broadcast();

  /// An attempt of [key] starts sending a blob of [size] bytes to [servers].
  void start(String key, int size, List<BlossomServerUrl> servers) {
    _sending[key] = (_sending[key] ?? 0) + 1;
    _set(
      key,
      UploadProgress._(size, {
        ...?_byKey[key]?.sent,
        for (final s in servers) s: 0,
      }),
    );
  }

  /// An attempt of [key] sent [sent] bytes to [server] so far.
  void update(String key, BlossomServerUrl server, int sent) {
    if (_byKey[key] case final current?) {
      _set(
        key,
        UploadProgress._(current.size, {...current.sent, server: sent}),
      );
    }
  }

  /// An attempt of [key] that started sends nothing anymore. What it sent is
  /// kept until the others end too.
  void end(String key) {
    final left = _sending[key]! - 1;
    if (left > 0) {
      _sending[key] = left;
      return;
    }
    _sending.remove(key);
    _byKey.remove(key);
    _changed(key, null);
  }

  /// The progress of [key] now, then each time it changes.
  Stream<UploadProgress?> watch(String key) {
    StreamSubscription<(String, UploadProgress?)>? changes;
    late final StreamController<UploadProgress?> controller;
    controller = StreamController<UploadProgress?>(
      onListen: () {
        controller.add(_byKey[key]);
        changes = _changes.stream.listen((change) {
          if (change.$1 == key) controller.add(change.$2);
        }, onDone: controller.close);
      },
      onCancel: () => changes?.cancel(),
    );
    return controller.stream;
  }

  /// Ends the streams of [watch].
  Future<void> close() => _changes.close();

  void _set(String key, UploadProgress progress) {
    _byKey[key] = progress;
    _changed(key, progress);
  }

  void _changed(String key, UploadProgress? progress) {
    if (!_changes.isClosed) _changes.add((key, progress));
  }
}
