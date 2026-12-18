import 'dart:convert';
import 'dart:io';

import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:dostr_signer/dostr_signer.dart';

/// `dart run example/dostr_blossom_example.dart https://blossom.example.com`
///
/// Uploads a line of text to the servers it is given as a key made for the
/// occasion, reads it back, and deletes it.
Future<void> main(List<String> servers) async {
  if (servers.isEmpty) {
    stderr.writeln('Name at least one Blossom server to upload to');
    exitCode = 64;
    return;
  }

  const signers = Bip340SignerFactory();
  final account = signers.createWithNewKeyPair();
  final blossom = Blossom(signerFactory: signers);
  final files = Files(blossom);

  try {
    // naming the account keeps the right to delete the blob later
    final upload = blossom.uploadBlob(
      data: utf8.encode('hello from dostr_blossom, ${DateTime.now()}'),
      contentType: 'text/plain',
      serverUrls: servers,
      auth: AuthPolicy.require(account),
    );
    upload.progress.listen(
      (progress) =>
          print('${progress.phase.name} ${(progress.progress * 100).round()}%'),
    );

    final results = await upload.done;
    for (final result in results) {
      print(
        result.success
            ? '${result.serverUrl} has it'
            : '${result.serverUrl} refused it: '
                  '${result.reason ?? result.error}',
      );
    }
    final taken = results.where((result) => result.success).firstOrNull;
    if (taken == null) return;
    final descriptor = taken.descriptor!;

    // the url names the blob by its hash, so any of the servers may serve
    // it, and the bytes are checked against that hash
    final blob = await files.download(
      url: descriptor.url,
      serverUrls: servers,
      maxBytes: 1024 * 1024,
    );
    print('${utf8.decode(blob.data)} (verified: ${blob.verified})');

    final deletions = await blossom.deleteBlob(
      sha256: descriptor.sha256,
      serverUrls: servers,
      auth: AuthPolicy.require(account),
    );
    for (final deletion in deletions) {
      print(
        deletion.success
            ? '${deletion.serverUrl} deleted it'
            : '${deletion.serverUrl} kept it: '
                  '${deletion.reason ?? deletion.error}',
      );
    }
  } on BlossomRequestException catch (error) {
    print(error.notFound ? 'No server has the blob any more' : '$error');
  } finally {
    blossom.close();
  }
}
