import 'dart:typed_data';

import '../../domain_layer/entities/file_hash_progress.dart';

/// Reads and writes files, with `dart:io` on native platforms and with the
/// browser's download in a browser.
abstract class FileIO {
  /// Reads the file in chunks of [chunkSize] bytes.
  Stream<Uint8List> readFileAsStream(String filePath, {int chunkSize = 8192});

  /// Writes [data] to the file, which is created or replaced.
  Future<void> writeFile(String filePath, Uint8List data);

  /// Writes [dataStream] to the file, which is created or replaced.
  Future<void> writeFileStream(String filePath, Stream<Uint8List> dataStream);

  /// The size of the file in bytes.
  Future<int> getFileSize(String filePath);

  Future<bool> fileExists(String filePath);

  /// Reads the whole file into memory.
  Future<Uint8List> readFile(String filePath);

  /// Hashes the file, reading it in chunks, and reports the progress. The
  /// last event carries [FileHashProgress.hash].
  Stream<FileHashProgress> computeFileHash(String filePath);

  /// The hex sha256 of [data], in lowercase, hashed away from the calling
  /// isolate when [data] is large enough to hold it up.
  Future<String> computeHash(Uint8List data);
}
