/// Returns `true` when the host portion of [url] is a public-internet
/// address, i.e. not loopback, private, link-local or shared (CGNAT), and not
/// a `localhost`, mDNS `.local`, `.internal` or `.home.arpa` name.
///
/// Used by the connectivity layer to decide whether a connected relay is
/// evidence that the device can reach the internet at large.
bool isPublicRelayHost(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null) return false;
  final host = uri.host.toLowerCase();
  if (host.isEmpty) return false;
  if (host == 'localhost' || _localSuffixes.any(host.endsWith)) return false;
  if (_parse(Uri.parseIPv4Address, host) case final address?) {
    return !_isLocalIPv4(address);
  }
  if (host.contains(':')) {
    final address = _parse(Uri.parseIPv6Address, host.split('%').first);
    return address != null && !_isLocalIPv6(address);
  }
  return true;
}

const _localSuffixes = ['.localhost', '.local', '.internal', '.home.arpa'];

List<int>? _parse(List<int> Function(String host) parse, String host) {
  try {
    return parse(host);
  } on FormatException {
    return null;
  }
}

bool _isLocalIPv4(List<int> address) => switch (address) {
  [0, ...] || [10, ...] || [127, ...] => true,
  [100, final b, ...] when b >= 64 && b <= 127 => true, // 100.64.0.0/10
  [169, 254, ...] || [192, 168, ...] => true,
  [172, final b, ...] when b >= 16 && b <= 31 => true,
  _ => false,
};

bool _isLocalIPv6(List<int> address) {
  final zerosUntil = address.indexWhere((byte) => byte != 0);
  // `::` and `::1`.
  if (zerosUntil == -1 || (zerosUntil == 15 && address[15] == 1)) return true;
  // IPv4-mapped, ::ffff:0:0/96.
  if (zerosUntil == 10 && address[10] == 0xff && address[11] == 0xff) {
    return _isLocalIPv4(address.sublist(12));
  }
  final first = address[0];
  // fc00::/7 unique local, fe80::/10 link-local.
  return (first & 0xfe) == 0xfc || (first == 0xfe && address[1] & 0xc0 == 0x80);
}
