import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:web/web.dart';

import '../../domain_layer/entities/file_hash_progress.dart';
import 'file_io.dart';

/// how long a download keeps its object url: some browsers only read it
/// after the click that started the download returned
const _objectUrlLifetime = Duration(seconds: 40);

UnsupportedError _noFilePaths() => UnsupportedError(
  'A browser has no file paths to read: upload with uploadBlobFromStream, '
  'from the file the app picked',
);

/// Web implementation: a browser has no file paths, so reading one fails with
/// an [UnsupportedError], and writing one hands the bytes to the browser's
/// download, the path naming the file.
class WebFileIO implements FileIO {
  @override
  Stream<List<int>> readFileAsStream(String filePath) =>
      Stream.error(_noFilePaths());

  /// Hands each chunk to the browser as it arrives, which keeps the blob out
  /// of the Dart heap and lets the browser spill it to disk. The download
  /// itself only starts once the stream is done.
  @override
  Future<void> writeFileStream(
    String filePath,
    Stream<Uint8List> dataStream,
  ) async {
    final parts = <Blob>[];
    await for (final chunk in dataStream) {
      parts.add(Blob([chunk.toJS].toJS));
    }
    _download(filePath, Blob(parts.toJS));
  }

  @override
  Future<int> getFileSize(String filePath) async => throw _noFilePaths();

  @override
  Stream<FileHashProgress> computeFileHash(String filePath) =>
      Stream.error(_noFilePaths());

  /// Hashes with the browser's own SHA-256, which runs off the main thread.
  @override
  Future<String> computeHash(Uint8List data) async {
    final JSAny? digest;
    try {
      digest = await window.crypto.subtle
          .digest('SHA-256'.toJS, data.toJS)
          .toDart;
    } catch (_) {
      // a page served over plain http has no SubtleCrypto
      return sha256.convert(data).toString();
    }
    return Digest((digest as JSArrayBuffer).toDart.asUint8List()).toString();
  }

  /// Download a file to the user's downloads folder using browser download
  /// This is the web equivalent of saving to a file path
  void _download(String filename, Blob blob) {
    final url = URL.createObjectURL(blob);
    final anchor = document.createElement('a') as HTMLAnchorElement;
    anchor.href = url;
    anchor.download = filename;
    anchor.style.display = 'none';

    document.body!.appendChild(anchor);
    anchor.click();
    anchor.remove();
    Timer(_objectUrlLifetime, () => URL.revokeObjectURL(url));
  }
}
