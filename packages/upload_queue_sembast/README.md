# dostr_upload_queue_sembast

Keeps the queue of [`dostr_upload_queue`](https://pub.dev/packages/dostr_upload_queue) in a [sembast](https://pub.dev/packages/sembast) database, so the uploads it holds survive a restart.

## Install

```yaml
dependencies:
  dostr_upload_queue: ^0.1.0
  dostr_upload_queue_sembast: ^0.1.0
```

## Usage

Open a sembast database and give it to the queue:

```dart
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_upload_queue/dostr_upload_queue.dart';
import 'package:dostr_upload_queue_sembast/dostr_upload_queue_sembast.dart';
import 'package:sembast/sembast_io.dart';

final db = await databaseFactoryIo.openDatabase('upload_queue.db');

final queue = UploadQueue(
  cache: cache,
  store: SembastUploadQueueStore(db),
  signerFactory: const Bip340SignerFactory(),
)..start();

...

await queue.dispose();
await db.close();
```

Use `sembast_io` on dart:io targets and `sembast_web` in the browser.
The blobs stay in the queue's `BlossomCache`: the database only holds the records, so the cache must survive a restart too.
The full example is in [example/dostr_upload_queue_sembast_example.dart](example/dostr_upload_queue_sembast_example.dart).

## Semantics

 - The records go in the store named `storeName`, `blob_uploads` by default. The other stores of the database are left untouched, so the queue can share the app's database, and the blob cache's too when it is a sembast one.
 - Each write of the queue is one sembast transaction, durable once it completes.
 - A store serves one queue at a time: the queue reads it once, then reads a record again when it needs it. Give each queue its own `storeName`, and open a queue in a background isolate only while the app's is closed.
 - sembast keeps its whole database in memory, settled records included. The queue never removes a record on its own: `remove` the settled ones you no longer need.
 - Closing the database is up to you, once `dispose` of the queue completed.

## Coming from `blossom_upload_queue_shim_for_ndk`

`SembastUploadQueueStore` moved here from `package:blossom_upload_queue_shim_for_ndk/sembast_store.dart`.
The records keep the format and the keys the shim gave them.
Pass the same database, and the same `storeName` if you changed it, and the queue loads unchanged.
Pass `pinHolder: 'blossom_upload_queue_shim:blob_uploads'` to the queue too, with your `storeName` in place of `blob_uploads`, so it releases the pins the shim took.
