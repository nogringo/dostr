/// Metadata describing a blob stored in a [BlossomCache].
///
/// The shape mirrors the descriptor returned by Blossom servers (BUD-02), so
/// it can be serialized over a protocol boundary if needed.
class BlobDescriptor {
  /// The sha256 of the blob's bytes, lowercase hex.
  final String sha256;

  /// Size of the blob in bytes.
  final int size;

  /// MIME type, if known.
  final String? type;

  /// When the blob was added to the cache.
  final DateTime uploadedAt;

  /// Holders currently pinning this blob. Unmodifiable.
  final Set<String> pinnedBy;

  /// When `true`, a backend that evicts on its own must skip this blob.
  /// Manual [BlossomCache.delete] still works regardless.
  bool get pinned => pinnedBy.isNotEmpty;

  BlobDescriptor({
    required this.sha256,
    required this.size,
    required this.uploadedAt,
    this.type,
    Set<String> pinnedBy = const {},
  }) : pinnedBy = Set.unmodifiable(pinnedBy);

  /// JSON shape compatible with Blossom protocol responses. The `pinned`
  /// field is a local extension and not part of the standard Blossom spec.
  Map<String, Object?> toJson() => {
    'sha256': sha256,
    'size': size,
    if (type != null) 'type': type,
    'uploaded': uploadedAt.millisecondsSinceEpoch ~/ 1000,
    if (pinned) 'pinned': true,
  };

  /// A lossless, JSON-encodable map for backends that persist descriptors,
  /// read back by [BlobDescriptor.fromMap]. Unlike [toJson], it keeps every
  /// holder and microsecond precision. Dates are microseconds since epoch.
  Map<String, Object?> toMap() => {
    'sha256': sha256,
    'size': size,
    'type': type,
    'uploadedAt': uploadedAt.microsecondsSinceEpoch,
    'pinnedBy': pinnedBy.toList(),
  };

  /// Reads a map written by [toMap]. Dates come back in UTC.
  factory BlobDescriptor.fromMap(Map<String, Object?> map) => BlobDescriptor(
    sha256: map['sha256'] as String,
    size: map['size'] as int,
    type: map['type'] as String?,
    uploadedAt: _utc(map['uploadedAt'] as int),
    pinnedBy: {...?(map['pinnedBy'] as List?)?.cast<String>()},
  );

  static DateTime _utc(int microseconds) =>
      DateTime.fromMicrosecondsSinceEpoch(microseconds, isUtc: true);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BlobDescriptor &&
          sha256 == other.sha256 &&
          size == other.size &&
          type == other.type &&
          uploadedAt == other.uploadedAt &&
          pinnedBy.length == other.pinnedBy.length &&
          pinnedBy.containsAll(other.pinnedBy);

  @override
  int get hashCode => Object.hash(
    sha256,
    size,
    type,
    uploadedAt,
    Object.hashAllUnordered(pinnedBy),
  );

  @override
  String toString() =>
      'BlobDescriptor(sha256: $sha256, size: $size, type: $type, pinnedBy: $pinnedBy)';
}
