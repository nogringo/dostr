class FileHashProgress {
  final int processedBytes;
  final int totalBytes;
  final bool isComplete;
  final String? hash;

  FileHashProgress({
    required this.processedBytes,
    required this.totalBytes,
    this.isComplete = false,
    this.hash,
  });

  /// how far the hashing went, from 0 to 1
  double get progress => totalBytes > 0 ? processedBytes / totalBytes : 0;
}
