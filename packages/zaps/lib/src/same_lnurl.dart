import 'dart:convert';

import 'bech32.dart';
import 'lnurl.dart';

/// Whether [a] and [b] hold the same LNURL-pay link, ignoring case. Each is in
/// bech32, as NIP-57 wants it, or a lightning address or the link itself, as
/// some clients write it.
bool isSameLnurl(String a, String b) => _linkOf(a) == _linkOf(b);

String _linkOf(String lnurl) {
  final link = switch (decodeBech32('lnurl', lnurl)) {
    final bytes? => utf8.decode(bytes, allowMalformed: true),
    null => Lnurl.getLud16LinkFromLud16(lnurl) ?? lnurl,
  };
  return link.toLowerCase();
}
