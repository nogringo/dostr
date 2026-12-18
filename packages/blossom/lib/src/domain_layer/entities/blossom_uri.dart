final _blossomUri = RegExp(
  r'^blossom:([0-9a-f]{64})\.([a-z0-9]+)(?:\?([^#]*))?(?:#.*)?$',
  caseSensitive: false,
);

final _pubkey = RegExp(r'^[0-9a-f]{64}$');

/// [server] as a query value, its scheme left readable as BUD-10 writes it
String _hint(String server) => Uri.encodeQueryComponent(
  server,
).replaceAll('%3A', ':').replaceAll('%2F', '/');

/// A `blossom:` URI [BUD-10]: a blob named by its hash, with hints on where
/// to find it.
class BlossomUri {
  /// the sha256 of the blob, in lowercase hex
  final String sha256;

  /// the file extension, without its dot, `bin` when the type is unknown
  final String extension;

  /// the servers the blob may be on (`xs`), as the URI writes them: a domain
  /// name, with or without a scheme
  final List<String> servers;

  /// the pubkeys of users who uploaded the blob (`as`), whose server lists
  /// (kind 10063) may name a server that has it
  final List<String> authors;

  /// the size of the blob in bytes (`sz`), null when the URI does not say
  final int? size;

  const BlossomUri({
    required this.sha256,
    this.extension = 'bin',
    this.servers = const [],
    this.authors = const [],
    this.size,
  });

  /// Reads [uri], or throws a [FormatException] if it is not a `blossom:` URI.
  factory BlossomUri.parse(String uri) =>
      tryParse(uri) ?? (throw FormatException('Not a blossom: URI', uri));

  /// Reads [uri], or returns null if it is not a `blossom:` URI. A hint it
  /// cannot read, such as an author that is not a hex pubkey, is dropped.
  static BlossomUri? tryParse(String uri) {
    final match = _blossomUri.firstMatch(uri.trim());
    if (match == null) return null;

    final Map<String, List<String>> hints;
    try {
      hints = Uri(query: match[3] ?? '').queryParametersAll;
    } on FormatException {
      return null;
    }
    final size = int.tryParse(hints['sz']?.firstOrNull ?? '');
    return BlossomUri(
      sha256: match[1]!.toLowerCase(),
      extension: match[2]!,
      servers: [
        for (final server in hints['xs'] ?? const <String>[])
          if (server.isNotEmpty) server,
      ],
      authors: [
        for (final author in hints['as'] ?? const <String>[])
          if (_pubkey.hasMatch(author.toLowerCase())) author.toLowerCase(),
      ],
      size: size != null && size > 0 ? size : null,
    );
  }

  /// The server urls to try, in the order of [servers]. A server written
  /// without a scheme is tried over https, and over http only once every
  /// https url was tried, since a server that lacks the blob over one lacks
  /// it over the other.
  List<String> get serverUrls => [
    for (final server in servers)
      server.contains('://') ? server : 'https://$server',
    for (final server in servers)
      if (!server.contains('://')) 'http://$server',
  ];

  @override
  String toString() {
    final hints = [
      for (final server in servers) 'xs=${_hint(server)}',
      for (final author in authors) 'as=$author',
      if (size != null) 'sz=$size',
    ];
    return 'blossom:$sha256.$extension'
        '${hints.isEmpty ? '' : '?${hints.join('&')}'}';
  }
}
