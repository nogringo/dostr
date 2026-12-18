import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:test/test.dart';

final _hash =
    'b1674191a88ec5cdd733e4240a81803105dc412d6c6708d53ab94fc248f4f553';
final _author =
    'ec4425ff5e9446080d2f70440188e3ca5d6da8713db7bdeef73d0ed54d9093f0';

void main() {
  test('a minimal uri names a blob and its extension', () {
    final uri = BlossomUri.parse('blossom:$_hash.pdf');

    expect(uri.sha256, _hash);
    expect(uri.extension, 'pdf');
    expect(uri.servers, isEmpty);
    expect(uri.authors, isEmpty);
    expect(uri.size, isNull);
  });

  test('hints are read in order, repeated ones included', () {
    final uri = BlossomUri.parse(
      'blossom:$_hash.pdf?xs=cdn.satellite.earth&as=$_author'
      '&xs=https://blossom.primal.net&sz=184292',
    );

    expect(uri.servers, ['cdn.satellite.earth', 'https://blossom.primal.net']);
    expect(uri.authors, [_author]);
    expect(uri.size, 184292);
  });

  test('a server without a scheme is tried over https, then over http', () {
    final uri = BlossomUri.parse(
      'blossom:$_hash.png?xs=a.example&xs=http://b.example&xs=c.example',
    );

    expect(uri.serverUrls, [
      'https://a.example',
      'http://b.example',
      'https://c.example',
      'http://a.example',
      'http://c.example',
    ]);
  });

  test('a hash in uppercase is read in lowercase', () {
    expect(
      BlossomUri.parse('BLOSSOM:${_hash.toUpperCase()}.bin').sha256,
      _hash,
    );
  });

  test('a hint that cannot be read is dropped', () {
    final uri = BlossomUri.parse(
      'blossom:$_hash.bin?as=npub1notahexkey&sz=-3&xs=',
    );

    expect(uri.authors, isEmpty);
    expect(uri.size, isNull);
    expect(uri.servers, isEmpty);
  });

  test('what is not a blossom uri is not read', () {
    for (final uri in [
      'https://cdn.example.com/$_hash.pdf',
      'blossom:$_hash',
      'blossom:${_hash.substring(1)}.pdf',
      'blossom:${_hash}0.pdf',
      'blossom://$_hash.pdf',
    ]) {
      expect(BlossomUri.tryParse(uri), isNull, reason: uri);
      expect(() => BlossomUri.parse(uri), throwsFormatException, reason: uri);
    }
  });

  test('a uri is written as it is read', () {
    for (final uri in [
      'blossom:$_hash.bin',
      'blossom:$_hash.pdf?xs=cdn.satellite.earth&xs=https://blossom.primal.net'
          '&as=$_author&sz=184292',
    ]) {
      expect(BlossomUri.parse(uri).toString(), uri);
    }

    expect(BlossomUri(sha256: _hash).toString(), 'blossom:$_hash.bin');
  });
}
