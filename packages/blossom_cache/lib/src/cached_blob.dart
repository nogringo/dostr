/// The descriptor of a blob stored in a [BlossomCache]: what the cache knows
/// of it, without its bytes.
class CachedBlob {
  /// The sha256 of the blob's bytes, lowercase hex.
  final String sha256;

  /// Size of the blob in bytes.
  final int size;

  /// MIME type, if known.
  final String? type;

  /// When the blob was last put in the cache, in UTC: putting it again
  /// refreshes it.
  final DateTime storedAt;

  /// Holders currently pinning this blob. Unmodifiable.
  final Set<String> pinnedBy;

  /// When `true`, a backend that evicts on its own must skip this blob.
  /// Manual [BlossomCache.delete] still works regardless.
  bool get pinned => pinnedBy.isNotEmpty;

  CachedBlob({
    required this.sha256,
    required this.size,
    required DateTime storedAt,
    this.type,
    Set<String> pinnedBy = const {},
  }) : storedAt = storedAt.toUtc(),
       pinnedBy = Set.unmodifiable(pinnedBy);

  /// A lossless, JSON-encodable map for backends that persist descriptors,
  /// read back by [CachedBlob.fromMap]. It keeps every holder, and dates
  /// as microseconds since epoch.
  Map<String, Object?> toMap() => {
    'sha256': sha256,
    'size': size,
    'type': type,
    'storedAt': storedAt.microsecondsSinceEpoch,
    'pinnedBy': pinnedBy.toList(),
  };

  /// Reads a map written by [toMap].
  factory CachedBlob.fromMap(Map<String, Object?> map) => CachedBlob(
    sha256: map['sha256'] as String,
    size: map['size'] as int,
    type: map['type'] as String?,
    storedAt: DateTime.fromMicrosecondsSinceEpoch(map['storedAt'] as int),
    pinnedBy: {...?(map['pinnedBy'] as List?)?.cast<String>()},
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CachedBlob &&
          sha256 == other.sha256 &&
          size == other.size &&
          type == other.type &&
          storedAt == other.storedAt &&
          pinnedBy.length == other.pinnedBy.length &&
          pinnedBy.containsAll(other.pinnedBy);

  @override
  int get hashCode => Object.hash(
    sha256,
    size,
    type,
    storedAt,
    Object.hashAllUnordered(pinnedBy),
  );

  @override
  String toString() =>
      'CachedBlob(sha256: $sha256, size: $size, type: $type, '
      'storedAt: $storedAt, pinnedBy: $pinnedBy)';
}
