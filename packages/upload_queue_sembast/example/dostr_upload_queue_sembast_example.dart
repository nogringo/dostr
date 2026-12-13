import 'package:blossom_cache/blossom_cache.dart';
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_upload_queue/dostr_upload_queue.dart';
import 'package:dostr_upload_queue_sembast/dostr_upload_queue_sembast.dart';
import 'package:idb_shim/idb_io.dart';
import 'package:sembast/sembast_io.dart';

Future<void> main() async {
  // sembast_io on dart:io targets, sembast_web in the browser.
  final db = await databaseFactoryIo.openDatabase('upload_queue.db');
  final cache = await IdbBlossomCache.open(factory: idbFactorySembastIo);

  final queue = UploadQueue(
    cache: cache,
    store: SembastUploadQueueStore(db),
    signerFactory: const Bip340SignerFactory(),
  )..start();

  for (final record in await queue.watchPending().first) {
    print('${record.sha256} is still owed to ${record.remainingServers}');
  }

  await queue.dispose();
  await db.close();
}
