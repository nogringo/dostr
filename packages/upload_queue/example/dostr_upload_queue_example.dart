import 'dart:convert';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:dostr_accounts/dostr_accounts.dart';
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_fetchers/dostr_fetchers.dart';
import 'package:dostr_upload_queue/dostr_upload_queue.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:idb_shim/idb_client_memory.dart';

Future<void> main() async {
  final relayManager = RelayManager(
    nostrTransportFactory: webSocketTransportFactory(),
  );
  final reqs = RelayReqs(
    relayManager: relayManager,
    eventVerifier: Bip340EventVerifier(),
  );
  final nip65 = Nip65Fetcher(reqs: reqs);

  final accounts = Accounts(const Bip340SignerFactory())
    ..loginPrivateKey(privkey: Bip340.generateKeyPair().privateKey);
  final pubkey = accounts.getLoggedAccount()!.publicKey;

  // Keeps nothing across runs: open the cache on disk, and keep the queue in
  // a database with dostr_upload_queue_sembast.
  final cache = await IdbBlossomCache.open(factory: newIdbFactoryMemory());
  final queue = UploadQueue(
    cache: cache,
    store: MemoryUploadQueueStore(),
    accounts: accounts,
    signerFactory: const Bip340SignerFactory(),
    serverListFn: fetcherUrlListFn(
      nip65: nip65,
      dmRelays: DmRelaysFetcher(reqs: reqs, nip65Fetcher: nip65),
      blossomServers: BlossomServersFetcher(reqs: reqs, nip65Fetcher: nip65),
    ),
  )..start();

  final blob = await cache.put(
    utf8.encode('hello, offline-first blossom'),
    type: 'text/plain',
  );

  // Returns once the record is stored: the account's servers are looked up
  // later, offline included, and a new account without any falls back to the
  // explicit server.
  await queue.upload(
    sha256: blob.sha256,
    serverSet: UrlSet.fallback([
      UrlSet.blossom(pubkey),
      const UrlSet.explicit(['https://blossom.primal.net']),
    ]),
    account: pubkey,
  );

  await for (final record in queue.watch(blob.sha256, account: pubkey)) {
    if (record == null || record.status == QueuedUploadStatus.pending) {
      continue;
    }
    print('${record.status.name} on ${record.ackedServers}');
    break;
  }

  await queue.dispose();
  await relayManager.dispose();
}
