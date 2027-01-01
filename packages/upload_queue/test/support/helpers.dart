import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:blossom_cache/blossom_cache.dart';
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_signer/dostr_signer.dart';
import 'package:dostr_upload_queue/dostr_upload_queue.dart';
import 'package:dostr_upload_queue/src/queued_upload.dart';
import 'package:dostr_url_set/dostr_url_set.dart';
import 'package:http/http.dart' as http;

import 'fake_accounts.dart';

/// The sha256 of the blob [openCache] holds.
final String sha = sha256Hex(blobBytes());

const holder = defaultPinHolder;

Uint8List blobBytes() => Uint8List.fromList(List<int>.generate(8, (i) => i));

/// A cache in memory holding [blobBytes] under [sha], as a PNG.
Future<BlossomCache> openCache() async {
  final cache = MemoryBlossomCache();
  await cache.put(blobBytes(), sha256: sha, type: 'image/png');
  return cache;
}

/// Puts [count] more blobs in [cache] and gives their hashes.
Future<List<String>> putBlobs(BlossomCache cache, int count) async => [
  for (var i = 0; i < count; i++)
    (await cache.put(Uint8List.fromList([i]), type: 'image/png')).sha256,
];

/// A queue signing with [accounts] and throwaway BIP-340 keys.
UploadQueue newQueue({
  required BlossomCache cache,
  required UploadQueueStore store,
  required http.Client httpClient,
  AuthAccounts? accounts,
  bool throwawayKeys = true,
  UrlListFn? serverListFn,
  Stream<bool>? onlineSignal,
  Duration tickInterval = const Duration(seconds: 30),
  Duration initialBackoff = const Duration(seconds: 30),
  int maxConcurrentUploads = 4,
  int checkUploadMinSize = 1024 * 1024,
  Duration checkUploadTimeout = const Duration(seconds: 30),
  Duration? stallTimeout = defaultStallTimeout,
  int? mirrorMinSize,
  Duration? giveUpAfter = const Duration(days: 7),
  Duration? removeSettledAfter = const Duration(days: 30),
  void Function(Object error, StackTrace stackTrace)? onError,
  Random? random,
  int Function()? now,
}) => UploadQueue(
  cache: cache,
  store: store,
  httpClient: httpClient,
  accounts: accounts ?? FakeAccounts(),
  signerFactory: throwawayKeys ? const Bip340SignerFactory() : null,
  serverListFn: serverListFn,
  onlineSignal: onlineSignal,
  tickInterval: tickInterval,
  initialBackoff: initialBackoff,
  maxConcurrentUploads: maxConcurrentUploads,
  checkUploadMinSize: checkUploadMinSize,
  checkUploadTimeout: checkUploadTimeout,
  stallTimeout: stallTimeout,
  mirrorMinSize: mirrorMinSize,
  giveUpAfter: giveUpAfter,
  removeSettledAfter: removeSettledAfter,
  onError: onError,
  random: random,
  now: now,
);

/// The maps [store] holds, by key.
Future<Map<String, Map<String, Object?>>> storedMaps(
  UploadQueueStore store,
) async => Map.fromEntries(await store.readAll().toList());

/// The record [store] holds at [key], as the queue reads it.
Future<QueuedUpload?> storedRecord(UploadQueueStore store, String key) async {
  final map = await store.read(key);
  return map == null ? null : queuedUploadFromMap(map);
}

/// Polls until [predicate] holds for the record at `(sha256, account)`, or
/// throws.
Future<QueuedUpload> waitFor(
  UploadQueue queue,
  String sha256,
  bool Function(QueuedUpload r) predicate, {
  String? account,
}) async {
  for (var i = 0; i < 400; i++) {
    final r = await queue.get(sha256, account: account);
    if (r != null && predicate(r)) return r;
    await Future.delayed(const Duration(milliseconds: 5));
  }
  throw TimeoutException('condition not met for $sha256');
}

/// The holders pinning [sha256] in [cache].
Future<Set<String>> pinsOf(BlossomCache cache, String sha256) async =>
    (await cache.head(sha256))!.pinnedBy;
