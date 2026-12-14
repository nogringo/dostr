import 'dart:io';
import 'dart:typed_data';

import 'package:blossom_cache_sembast/blossom_cache_sembast.dart';
import 'package:path/path.dart' as p;
import 'package:sembast/sembast_io.dart';

Future<void> main() async {
  // In a Flutter app, getApplicationSupportDirectory() of path_provider.
  final root = await Directory.systemTemp.createTemp('blossom_cache_');

  final db = await databaseFactoryIo.openDatabase(p.join(root.path, 'app.db'));
  final cache = await SembastBlossomCache.open(
    db,
    directory: p.join(root.path, 'blobs'),
  );

  final descriptor = await cache.put(
    Uint8List.fromList('hello'.codeUnits),
    type: 'text/plain',
    pinBy: 'drafts',
  );
  print('Stored ${descriptor.sha256} (${descriptor.size} B)');

  final range = await cache.getStream(descriptor.sha256, start: 1, end: 4);
  print('Bytes 1 to 3: ${String.fromCharCodes(await range!.first)}');

  await db.close();
  await root.delete(recursive: true);
}
