import 'dart:typed_data';

import 'package:dostr_blossom_url/dostr_blossom_url.dart';

/// [value] as an int, from a number or a numeric string, null otherwise
int? _parseInt(Object? value) => switch (value) {
  int number => number,
  String text => int.tryParse(text),
  _ => null,
};

String? _string(Object? value) => value is String ? value : null;

/// [value] as strings: a single string, or the strings of a list
List<String>? _strings(Object? value) => switch (value) {
  String text => [text],
  List list when list.whereType<String>().isNotEmpty =>
    list.whereType<String>().toList(),
  _ => null,
};

/// What a server says of a blob it holds [BUD-02].
class BlobDescriptor {
  /// the url of the blob on the server, such as
  /// `https://cdn.example.com/<sha256>.pdf`
  final String url;

  /// SHA-256 hexencoded string of the file
  final String sha256;

  /// size of file in bytes
  final int? size;

  /// mime type of the file
  final String? type;

  /// time of upload, null when the server did not give it
  final DateTime? uploaded;

  /// NIP-94 metadata
  final BlobNip94? nip94;

  BlobDescriptor({
    required this.url,
    required this.sha256,
    required this.size,
    required this.uploaded,
    this.type,
    this.nip94,
  });

  /// Reads the descriptor a server answered with.
  factory BlobDescriptor.fromJson(Map<String, dynamic> json) {
    final uploaded = _parseInt(json['uploaded']);
    return BlobDescriptor(
      url: _string(json['url']) ?? '',
      sha256: _string(json['sha256']) ?? '',
      size: _parseInt(json['size']),
      type: _string(json['type']),
      uploaded: uploaded == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(uploaded * 1000),
      nip94: switch (json['nip94']) {
        List tags => BlobNip94.fromTags(tags),
        Map<String, dynamic> map => BlobNip94.fromJson(map),
        _ => null,
      },
    );
  }
}

/// Result of a blob upload
class BlobUploadResult {
  final BlossomServerUrl serverUrl;

  /// whether the server answered with the blob it now holds, see
  /// [descriptor]. A 2xx answer that describes no blob, or another blob than
  /// the one sent, is a failure.
  final bool success;

  /// the blob as the server describes it, with a url and a sha256, null when
  /// the upload failed
  final BlobDescriptor? descriptor;
  final String? error;

  /// HTTP status the server answered with, such as 413 for a blob over its
  /// size limit. Null when no answer came back, see [error].
  final int? statusCode;

  /// the server's `X-Reason` header, to show the user but never to branch on
  /// [BUD-01]
  final String? reason;

  BlobUploadResult({
    required this.serverUrl,
    required this.success,
    this.descriptor,
    this.error,
    this.statusCode,
    this.reason,
  });
}

/// A server's answer to whether it would accept an upload, before the blob is
/// sent [BUD-06]
class BlobUploadCheck {
  final BlossomServerUrl serverUrl;

  /// HTTP status the server answered with, such as 413 for a blob over its
  /// size limit. Null when no answer came back, see [error].
  final int? statusCode;

  /// the server's `X-Reason` header, to show the user but never to branch on
  final String? reason;
  final String? error;

  BlobUploadCheck({
    required this.serverUrl,
    this.statusCode,
    this.reason,
    this.error,
  });

  bool get accepted =>
      statusCode != null && statusCode! >= 200 && statusCode! < 300;
}

/// Result of a blob delete
class BlobDeleteResult {
  final BlossomServerUrl serverUrl;
  final bool success;
  final String? error;

  /// HTTP status the server refused the deletion with, such as 403 for a
  /// blob somebody else uploaded. Null when it succeeded, and when no answer
  /// came back, see [error].
  final int? statusCode;

  /// the server's `X-Reason` header, to show the user but never to branch on
  /// [BUD-01]
  final String? reason;

  BlobDeleteResult({
    required this.serverUrl,
    required this.success,
    this.error,
    this.statusCode,
    this.reason,
  });
}

/// A downloaded blob, or what a url fetched as it is served.
class BlobResponse {
  final Uint8List data;
  final String? mimeType;
  final int? contentLength;

  /// whether [data] hashed to the sha256 that was asked for. False for a url
  /// fetched as it is, which nothing checks.
  final bool verified;

  BlobResponse({
    required this.data,
    this.mimeType,
    this.contentLength,
    this.verified = false,
  });
}

/// A blob as a server sends it, see `Blossom.getBlobStream`.
///
/// It holds its connection until [data] was read to the end, the
/// subscription to it was cancelled, or the `abortTrigger` it was asked with
/// completed. One that is not read after all is let go of with
/// `data.listen(null).cancel()`.
class BlobStream {
  /// The bytes of the blob, in the chunks the server sends, read as the
  /// listener reads them, less those of the `resumeFrom` it was asked with.
  /// Ends with a `BlossomHashMismatchException` when they do not hash to the
  /// sha256 that was asked for. Once a server was cut or stopped sending them
  /// and no other goes on from there, it ends with the error of that server,
  /// such as a `ClientException` or a `TimeoutException`.
  final Stream<Uint8List> data;
  final String? mimeType;

  /// the size the server said the whole blob has, what a `resumeFrom` gave
  /// included, null when it gave none
  final int? contentLength;

  BlobStream({required this.data, this.mimeType, this.contentLength});
}

/// A page of the blobs a server lists for a pubkey [BUD-12].
class BlobListPage {
  /// the server that answered, the only one to ask for the next page: another
  /// would not know the blob [nextCursor] names
  final BlossomServerUrl serverUrl;

  /// the blobs of the page, the latest upload first
  final List<BlobDescriptor> blobs;

  BlobListPage({required this.serverUrl, required this.blobs});

  /// the `cursor` the next page is asked with, null when this page is empty,
  /// which makes it the last
  String? get nextCursor => blobs.lastOrNull?.sha256;
}

/// The NIP-94 metadata a server gives with a blob descriptor [BUD-08]. It is
/// read from a descriptor, not from a kind 1063 event, and a required field
/// the server left out is an empty string.
class BlobNip94 {
  /// the content of the nostr event
  final String content;

  /// the url to download the file
  final String url;

  /// a string indicating the data type of the file.
  final String mimeType;

  /// SHA-256 hexencoded string of the file
  final String sha256;

  /// size of file in bytes
  final int? size;

  /// size of the file in pixels, as `<width>x<height>`
  final String? dimensions;

  /// URI to torrent magnet
  final String? magnet;

  /// torrent infohash
  final String? torrentInfoHash;

  /// the blurhash to show while the file is being loaded by the client
  final String? blurhash;

  /// ["thumb", <string with thumbnail URI>, <Hash SHA-256>]
  final List<String>? thumbnail;

  /// ["image", <string with preview URI>, <Hash SHA-256>]
  final List<String>? image;

  /// text excerpt
  final String? summary;

  /// description for accessibility
  final String? alt;

  /// zero or more fallback file sources in case url fails
  final List<String>? fallback;

  /// service type which is serving the file (eg. NIP-96)
  final String? service;

  BlobNip94({
    required this.content,
    required this.url,
    required this.mimeType,
    required this.sha256,
    required this.size,
    this.magnet,
    this.torrentInfoHash,
    this.blurhash,
    this.thumbnail,
    this.image,
    this.summary,
    this.alt,
    this.fallback,
    this.service,
    this.dimensions,
  });

  /// Reads the `nip94` field of a descriptor written as a JSON object. One
  /// written as an array of tags goes through [BlobNip94.fromTags].
  factory BlobNip94.fromJson(Map<String, dynamic> json) {
    // servers can't be trusted to send the types they should
    return BlobNip94(
      content: _string(json['content']) ?? '',
      url: _string(json['url']) ?? '',
      mimeType: _string(json['m']) ?? '',
      sha256: _string(json['x']) ?? '',
      size: _parseInt(json['size']),
      dimensions: json['dim']?.toString(),
      magnet: _string(json['magnet']),
      torrentInfoHash: _string(json['i']),
      blurhash: _string(json['blurhash']),
      thumbnail: _strings(json['thumb']),
      image: _strings(json['image']),
      summary: _string(json['summary']),
      alt: _string(json['alt']),
      fallback: _strings(json['fallback']),
      service: _string(json['service']),
    );
  }

  /// parses the BUD-08 `nip94` field, an array of NIP-94 tags
  factory BlobNip94.fromTags(List<dynamic> tags) {
    final valid = tags.whereType<List>().where((t) => t.length > 1);
    List<List<String>> all(String name) => valid
        .where((t) => t[0] == name)
        .map((t) => t.skip(1).map((v) => v.toString()).toList())
        .toList();
    List<String>? first(String name) => all(name).firstOrNull;
    String? value(String name) => first(name)?.first;
    final fallbacks = all('fallback').map((v) => v.first).toList();

    return BlobNip94(
      content: '',
      url: value('url') ?? '',
      mimeType: value('m') ?? '',
      sha256: value('x') ?? '',
      size: _parseInt(value('size')),
      dimensions: value('dim'),
      magnet: value('magnet'),
      torrentInfoHash: value('i'),
      blurhash: value('blurhash'),
      thumbnail: first('thumb'),
      image: first('image'),
      summary: value('summary'),
      alt: value('alt'),
      fallback: fallbacks.isEmpty ? null : fallbacks,
      service: value('service'),
    );
  }
}
