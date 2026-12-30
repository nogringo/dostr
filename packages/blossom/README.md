# dostr_blossom

[Blossom](https://github.com/hzrd149/blossom) file storage for Nostr: upload, download, mirror, list and delete blobs, on the servers you pick or on a user's server list (kind `10063`).
`Files` wraps it in a simpler API that also takes plain urls and `blossom:` URIs.

It signs through [`dostr_signer`](https://pub.dev/packages/dostr_signer), which also gives it its accounts and auth policies, and asks you how to read a user's server list.

## Install

```yaml
dependencies:
  dostr_blossom: ^0.1.1
  dostr_bip340: ^0.1.0
  dostr_core: ^0.1.0
  dostr_fetchers: ^0.1.0
```

## Usage

Name the account of a write with `auth`: the write goes to that account's server list, signed as that account.
Here the fetchers of [`dostr_fetchers`](https://pub.dev/packages/dostr_fetchers) read a user's server list from their write relays:

```dart
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_blossom/dostr_blossom.dart';
import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_fetchers/dostr_fetchers.dart';

final relayManager = RelayManager(
  nostrTransportFactory: webSocketTransportFactory(),
);
final reqs = RelayReqs(
  relayManager: relayManager,
  eventVerifier: Bip340EventVerifier(),
);
final nip65 = Nip65Fetcher(reqs: reqs);
final serverLists = BlossomServersFetcher(reqs: reqs, nip65Fetcher: nip65);

final blossom = Blossom(
  signerFactory: const Bip340SignerFactory(),
  getUserServerList: (pubkey) async {
    final serverList = await serverLists.fetch(pubkey);
    return serverList == null ? null : blossomServersOf(serverList);
  },
);

// high level: a Blossom url goes through Blossom, any other url is fetched directly
final files = Files(blossom);
final file = await files.download(
  url: 'https://cdn.hzrd149.com/b1674191a88ec5cdd733e4240a81803105dc412d6c6708d53ab94fc248f4f553.pdf',
);

// low level: every BUD operation, with the servers you choose
final blob = await blossom.getBlob(
  sha256: 'b1674191a88ec5cdd733e4240a81803105dc412d6c6708d53ab94fc248f4f553',
  serverUrls: ['https://cdn.example.com', 'https://blossom.example.com'],
);
print('${blob.mimeType}, ${blob.data.length} bytes');

// a write to the server list of the account it names, any NostrSigner
final account = const Bip340SignerFactory().create(privateKey);
final results = await blossom
    .uploadBlob(data: bytes, auth: AuthPolicy.require(account))
    .done;
```

A client that only reads needs none of that: `Files(Blossom())` downloads any blob.

An app with a logged account can give `Blossom` its `accounts`, an [`AuthAccounts`](https://pub.dev/packages/dostr_signer#accounts-and-authentication): a write without `auth` then goes to the logged account's server list.
It is signed as that account only with an `authHandler`, see [Server authentication](#server-authentication-bud-11).

More in [example/](example/).

## Servers

Upload, list and delete use the user's server list (kind `10063`) when no `serverUrls` are given.

A read tries `serverUrls` first.
Given `pubkeyToFetchUserServerList` too, it reads that user's server list only once none of `serverUrls` had the blob, and then tries the servers it did not try yet.
When `serverUrls` names no server url it accepts, it reads that list at once.

Every server url is normalized with `BlossomServerUrl.tryParse`, from [`dostr_blossom_url`](https://pub.dev/packages/dostr_blossom_url), so an operation talks to each server once however the urls spell it, and a trailing slash, as kind `10063` lists often write it, changes nothing.
A url it refuses is skipped, as if it were not there: one with user info, which can hide the real host, one with a query, or one whose scheme is not `http` or `https`.

The authorization events are signed automatically and are valid for five minutes (`defaultBlossomAuthExpiration`), or for the `authExpiration` passed to the `Blossom` constructor.
An operation that outlives it, such as a large upload sent to one server after the other, signs a new event when a server refuses the expired one.

One operation signs one event, whatever the number of servers.
The event names the domain of each of them in a `server` tag (BUD-11), so a server that receives it cannot use it on a server the operation never meant.
A read that moves on to a user's server list therefore signs a second event for those servers, when it authorises at all.
A read given `authForAnyBlob` signs one event for every blob of its servers instead, see [Pins and inbox servers](#pins-and-inbox-servers).

The event is sent as base64url without padding, as BUD-11 asks.
Its `content` ends with up to two spaces that make its JSON a multiple of 3 bytes, so the header is also the padded base64 that a server older than BUD-11 asks for.

A hash is sent in lowercase, in the paths and in the events, however the call spells it.
A `sha256` or a `pubkey` that is not 64 hex characters fails with a `FormatException` before anything is sent, since it goes into the path of a request.

## Cancelling

Every operation takes an `abortTrigger`, as the requests of `package:http` do.
Once it completes, with a value or an error, that operation ends with a `RequestAbortedException` and tries no other server, while the others go on:

```dart
final cancel = Completer<void>();
final blob = blossom.getBlob(
  sha256: hash,
  serverUrls: servers,
  abortTrigger: cancel.future,
);
cancel.complete(); // the screen showing it closed
```

An upload also ends with the `abort()` of its `BlobUpload`, see [uploadBlob](#uploadblob).
`blossom.abortPending()` ends every operation in flight the same way, and the instance stays usable.
An operation waiting on a signer, on relays or on the `AuthHandler` ends once that wait is over, without sending anything more.

## Timeouts

A server that sends nothing for `responseTimeout` failed, with a `TimeoutException`, so a read moves on to the next server instead of waiting on a dead one:

```dart
final blossom = Blossom(responseTimeout: Duration(seconds: 5));
```

Without it, `defaultBlossomResponseTimeout` applies (10 seconds).
It times the wait for the answer to start, then each wait for more of it, never the answer as a whole: a large download takes as long as it needs while it keeps coming.
A blob nobody reads for a while, such as a `BlobStream` whose listener paused, is not timed meanwhile.
The answer to an upload or to a mirror may take any time to start, since a server gives it once it has the blob.
End those with an `abortTrigger`.

An upload is timed while its body goes out instead: a server that cannot be reached, or that takes nothing of the body for `responseTimeout`, failed with a `TimeoutException` too, and the upload moves on to the next server.
What the connection holds in its buffers counts as gone out, so a server that stops reading a small blob is not told from one that is slow to answer.

## HTTP client

`Blossom` talks to the servers through an `http.Client` of its own, or through the `httpClient` you give it, such as a `cupertino_http` or `cronet_http` client in a Flutter app.
`blossom.close()` ends what is in flight and closes the client it made.
A client you gave it stays open, since it is yours to close.

In a browser, the client `Blossom` makes hands an upload to the browser chunk by chunk, and reports the progress the browser gives.
A client you gave it sends the uploads too, its own way: the `BrowserClient` of `package:http` reads a whole body into memory before it sends anything, so the progress then says what was read, not what went out.

## Errors

A read that no server served (`getBlob`, `checkBlob`, `getBlobStream`, `downloadBlobToFile`, `listBlobs`) throws a `BlossomRequestException`.
Its `errors` say why each server failed, by server url, in the order they were tried: an `HttpRequestException` carries the status the server answered with.

```dart
try {
  await blossom.getBlob(sha256: hash, serverUrls: servers);
} on BlossomRequestException catch (e) {
  if (e.notFound) {
    // no server has the blob
  }
}
```

A download checks that the bytes hash to the sha256 it asked for.
A server that serves anything else fails with a `BlossomHashMismatchException`: `getBlob` and `downloadBlobToFile` move on to the next server, and nothing of those bytes is saved.
`getBlobStream` ends with it instead, since the bytes were handed over by then.
Drop them all, and what a `resumeFrom` gave: nothing says which part is wrong.

A download takes whatever size the server sends, unless you give it `maxBytes`.
A server that serves more bytes than that, or says it will, then fails with a `BlossomBlobTooLargeException`, and the same reads move on to the next server.
Give one to `getBlob` and `Files.download` for a blob nobody vouches for, such as one named in a note: they hold it in memory.
The body of a refusal is read up to 64 KiB, which is all an `HttpRequestException` keeps of it.
An answer that is not a blob has its limit too, whatever the call: 64 KiB for one that describes a blob, as an upload or a mirror gets, and 16 MiB for a list of blobs.
A server that sends more failed.
In a browser, the refusal of an upload that holds more than 64 KiB comes without its body.

An operation with no server to talk to throws a `BlossomNoServerListException` before sending anything: the user has no server list (kind `10063`), or one without a server url `BlossomServerUrl.tryParse` accepts, or the call named no server url it accepts and no pubkey to read a list for.
Its `pubkey` says whose list is missing.

Writes report each server in their results instead: `BlobUploadResult` and `BlobDeleteResult` say whether that server succeeded, and why not, with the `statusCode` it answered and the `reason` of its `X-Reason` header.
A write never fails for a server that failed, not even when they all did, so check `success`.
An upload gives its results, and the error that kept it from going on when there is one, through the `done` of its `BlobUpload`.
An upload succeeded only when the server answered with the blob it holds: a 2xx answer that describes no blob, or another blob than the one sent, is a failure.

Every server url these results and exceptions give is a `BlossomServerUrl`, normalized, so it compares equal to the url `BlossomServerUrl.tryParse` makes from any spelling of that server.

## Server authentication (BUD-11)

Some servers only serve a private blob, or only accept an upload, from a client that signed a kind `24242` event.
The `auth` parameter says which identity a server may learn, with the same `AuthPolicy` as relays use for [NIP-42](https://pub.dev/packages/dostr_core#nip-42-authentication):

```dart
final response = await blossom.getBlob(
  sha256: hash,
  serverUrls: ['https://cdn.example.com'],
  auth: AuthPolicy.allow(account),
);
```

| policy | what goes out | what a server learns |
| --- | --- | --- |
| `AuthPolicy.never()` | no authorization, ever | nothing. A server that refuses without one simply does not serve the request |
| `AuthPolicy.allow(a)` | nothing at first, then the signed event once a server answered 401, or 403 as some do | who you are, but only after that server refused the request without it |
| `AuthPolicy.require(a)` | the signed event on the first request | who you are, as soon as you ask it for anything |

The account does not have to be one of `accounts`.
`allow` costs a refused HTTP round trip, so prefer `require` when the server is known to ask.
For an upload that round trip carries the body, which is then sent twice, unless the server was [asked first](#uploadblob).
If `require` names an account that cannot sign, nothing is sent and the call throws `BlossomAuthUnavailableException`.

Without `auth`, reads stay anonymous, and everything else but a deletion authorises as a throwaway key.
The throwaway key comes from the `signerFactory` given to the constructor: without one, such an operation throws a `StateError` before sending anything.
Give `Blossom` an `authHandler` and it authorises as the logged account instead, only on the servers the handler agrees to.

A deletion never goes out as a throwaway key: a server deletes a blob for its uploader alone, so that request would only be refused.
Without `auth`, and without an `authHandler` to agree to the logged account, `deleteBlob` throws a `BlossomAuthUnavailableException` before sending anything.

A blob uploaded as a throwaway key belongs to nobody.
A server that only takes uploads from the pubkeys it knows refuses it, and nobody can delete it from a server that deletes a blob for its uploader alone.
To upload a blob you can delete later, name the account, or give `Blossom` an `authHandler`:

```dart
final results = await blossom
    .uploadBlob(data: bytes, auth: AuthPolicy.require(account))
    .done;
await blossom.deleteBlob(sha256: hash, auth: AuthPolicy.require(account));
```

## Payments (BUD-07)

A server may want a request paid, and answers 402 with a Cashu payment request, a Lightning invoice, or both.
Give `Blossom` a `paymentHandler` and it pays, then sends the request again with the proof:

```dart
final blossom = Blossom(
  paymentHandler: (request) async {
    // request.cashu is a NUT-24 payment request, request.lightning a BOLT-11 invoice
    final invoice = request.lightning;
    if (invoice == null) return null; // leaves the request refused
    final preimage = await wallet.pay(invoice);
    return BlossomPayment.lightning(preimage);
  },
);
```

A Cashu payment answers `BlossomPayment.cashu(token)`, with a serialized `cashuB` token.
The handler is asked once per request.
An upload sends its body again with the proof, unless the server was [asked first](#uploadblob): the body then goes out once, with the proof.
The `method` and the `url` of the `BlossomPaymentRequest` are those of the request the proof goes out with.
Without a handler, such a server refused the request: the 402 is in the `BlossomRequestException` of a read and in the result of a write.

`checkUpload` and `checkBlob` pay nothing.
A 402 there says that the upload or the download that follows wants paying.

## Pins and inbox servers

A server that pins blobs keeps a blob for the pubkeys that asked it to, and may serve it to them alone ([Blob pinning](https://openspecs.uid.ovh/spec/npub1kg4sdvz3l4fr99n2jdz2vdxe2mpacva87hkdetv76ywacsfq5leqquw5te/bud-blob-pinning), a draft BUD).
`pinFor` names those pubkeys on an upload, an upload check or a mirror, each in a `p` tag of the authorization:

```dart
final results = await blossom
    .uploadBlob(data: bytes, serverUrls: inboxServers, pinFor: [recipient])
    .done;
```

The servers then keep the blob for `recipient`, and not for who signed the upload: a throwaway key unless you say otherwise, see [Server authentication](#server-authentication-bud-11).
A server that refuses one of the pubkeys answers 403, and one that knows nothing of pins ignores them.
Without `pinFor`, or with an empty one, a server that pins keeps the blob for who signed the upload.
The mirrors of the upload name the same pubkeys, as does the `HEAD /upload` that describes a large blob first.

That is how a blob is sent to somebody ([Inbox servers](https://openspecs.uid.ovh/spec/npub1kg4sdvz3l4fr99n2jdz2vdxe2mpacva87hkdetv76ywacsfq5leqquw5te/bud-inbox-servers), a draft BUD): upload it to the servers of their inbox server list (kind `11708`), or of their server list (kind `10063`) when they have none, and name them in `pinFor`.
An inbox server list holds `server` tags like a server list, so `blossomServersOf` reads it, and an `OutboxFetcher` of [`dostr_fetchers`](https://pub.dev/packages/dostr_fetchers) fetches it:

```dart
final inboxLists = OutboxFetcher(reqs: reqs, kind: 11708, nip65Fetcher: nip65);
final inboxList = await inboxLists.fetch(recipient);
final inboxServers = inboxList == null ? null : blossomServersOf(inboxList);
```

The recipient reads what they were sent from their own inbox servers, which serve it to nobody else, so name the account with `AuthPolicy.require`.
With `authForAnyBlob`, the `get` authorization names no blob (BUD-11), and the servers it names take it for any blob they serve that account:

```dart
final blob = await blossom.getBlob(
  sha256: hash,
  serverUrls: inboxServers,
  auth: AuthPolicy.require(account),
  authForAnyBlob: true,
);
```

`Blossom` keeps that authorization: until it expires, the reads that ask for the same as the same account on the same servers send it again rather than sign another.
With a remote signer, that is one prompt for the blobs read within five minutes, where each blob had its own.
A longer `authExpiration` given to the constructor makes it last longer, as it does every authorization.
Reads asked for at once wait on one signature, and a signature the user declined fails those reads alone: the next one asks again.
Under `AuthPolicy.allow` each read still goes out bare first, and only the signature is spared.

## Files

`Files` uploads, downloads and deletes files with a simpler API than `Blossom`: it takes any url, and goes through Blossom only when the url names a blob.

```dart
final files = Files(blossom);

final blob = await files.download(
  url: 'https://cdn.example.com/b1674191a88ec5cdd733e4240a81803105dc412d6c6708d53ab94fc248f4f553.pdf',
);

final json = await files.download(
  url: 'https://example.com/.well-known/nostr.json',
);

final results = await files
    .upload(file: BlossomFile(data: bytes, mimeType: 'image/png'))
    .done;
```

A url naming a sha256, with or without a file extension (`https://cdn.example.com/<sha256>.pdf`), goes through Blossom.
When it holds several, such as a pubkey before the hash, the last one names the blob (BUD-03).
Its own server is tried first, then `serverUrls`, then the server list of `pubkeyToFetchUserServerList`, which is read only once the others failed.
The bytes must hash to that sha256.
Any other url is fetched directly.

A `blossom:` URI (BUD-10) goes through Blossom too:

```dart
final blob = await files.download(
  url: 'blossom:b1674191a88ec5cdd733e4240a81803105dc412d6c6708d53ab94fc248f4f553.pdf'
      '?xs=cdn.example.com&as=ec4425ff5e9446080d2f70440188e3ca5d6da8713db7bdeef73d0ed54d9093f0',
);
```

The servers it names (`xs`) are tried first, then `serverUrls`, then the server list of each author it names (`as`), then that of `pubkeyToFetchUserServerList`.
A server named without a scheme is tried over https, and over http once every https url failed.
A URI that says the size of its blob (`sz`) is read up to that size, or up to `maxBytes` when that is less.
`BlossomUri.parse` reads such a URI, and a `BlossomUri` writes one with `toString()`, to share a blob with the servers that have it.

Not every http url holding a sha256 names a blob: a NIP-96 url holds the hash of the original file, and serves another.
So once no server served the blob, `download` and `downloadToFile` fetch the url as it is, like any other url, and what it serves is not checked.
`BlobResponse.verified` says which it was: true for bytes that hashed to the sha256 of the url, false for a url fetched as it is.
`downloadToFile` completes with the same answer.
When the bytes must be those of the blob, pass `strict: true`: the url then gives that blob or fails, as `Blossom.getBlob` does.
A `blossom:` URI names nothing to fetch, so it only ever gives the blob.

`upload`, `uploadFromFile` and `delete` use the logged account's server list (kind `10063`) when no `serverUrls` are given.

`checkUrl` answers the url itself when its server has the blob, extension included, and otherwise the url of a server that has it.
For a `blossom:` URI, that url ends with the extension of the URI.
An http url whose blob no server has is asked as it is, as `download` fetches it, and is the answer when it can be read, unless `strict: true`.

`upload` takes the same `strategy` as `Blossom.uploadBlob`, and answers the same `BlobUpload`, as `uploadFromFile` and `uploadFromStream` do.
A `BlossomFile` that already knows its `sha256` is not hashed again.
`uploadFromFile` and `downloadToFile` stream from and to disk, so a large file is never held whole in memory.
`uploadFromStream` uploads a file the app picked, on every platform, as `Blossom.uploadBlobFromStream` does.

Every method takes the same `auth` parameter as `Blossom`, see [Server authentication](#server-authentication-bud-11).
It is ignored for a plain url, which is fetched directly.
The uploads take the same `pinFor`, and the reads the same `authForAnyBlob`, see [Pins and inbox servers](#pins-and-inbox-servers).

## Methods

### uploadBlob

Uploads a blob.
It answers a `BlobUpload` at once, and the upload goes on whether or not anything listens to it:

```dart
final upload = blossom.uploadBlob(data: bytes);
upload.progress.listen((progress) => print(progress.progress)); // from 0 to 1
final results = await upload.done;
```

`done` completes with how each server answered, or with an error when the upload could not go on, for want of a server or of somebody to sign it.
`progress` gives the latest `BlobUploadProgress` first, then each one that follows.
It closes once the upload is over and never ends with an error, which `done` has.
With `UploadStrategy.allSimultaneous`, each one is about one server, named by its `currentServer`, and its `progress` says how far the servers went together.
`abort()` ends the upload as its `abortTrigger` would, the requests it waits on included.

A server that says it takes `PUT /<sha256>` (BUD-13) is sent the blob there, and any other on `PUT /upload` (BUD-02).
Each server is asked what it takes with an `OPTIONS` request, once an hour.
With `serverMediaOptimisation`, the `/media` endpoint is used (BUD-05), and the server's hash differs from the original.

A blob of 1 MiB or more is first described to a server that says it answers `HEAD /upload` (BUD-06), or `HEAD /media`.
A server that would refuse it, for its size or its type for instance, is not sent it: the result carries the status of that answer.
A server that wants an authorization or a payment gets it with the blob, so the body goes out once.
A smaller blob is sent at once, since sending it again costs less than asking first.

With `UploadStrategy.mirrorAfterSuccess`, the other servers mirror the blob the first one answered with.
A server that could not mirror it, for want of BUD-04 or because it could not reach the first server, is sent the blob instead.
A server that gave no answer is not, nor one whose answer an upload would get too: 401, 402, 403, 413, 415 or 429.
After a `/media` upload that blob has a new hash, so the mirrors sign their own `upload` authorization naming it (BUD-11): with a remote signer, that is a second prompt.
That blob is the server's, so a server that could not mirror it is sent nothing.

A large `data` is hashed in another isolate, and with the browser's own SHA-256 on the web, so the app stays responsive meanwhile.

```dart
BlobUpload uploadBlob({
  required Uint8List data,
  List<String>? serverUrls,
  String? contentType,
  UploadStrategy strategy = UploadStrategy.mirrorAfterSuccess,
  bool serverMediaOptimisation = false,
  AuthPolicy? auth,
  String? pubkeyToFetchUserServerList,
  String? precomputedSha256,
  List<String>? pinFor,
  Future<void>? abortTrigger,
})
```

### uploadBlobFromFile

Reads the file in chunks, so a large file is never held whole in memory.
Native platforms only: a browser has no file paths, so there its `done` fails with an `UnsupportedError`.
Upload a picked file with `uploadBlobFromStream` instead.

```dart
BlobUpload uploadBlobFromFile({
  required String filePath,
  List<String>? serverUrls,
  String? contentType,
  UploadStrategy strategy = UploadStrategy.mirrorAfterSuccess,
  bool serverMediaOptimisation = false,
  AuthPolicy? auth,
  String? pubkeyToFetchUserServerList,
  String? precomputedSha256,
  List<String>? pinFor,
  Future<void>? abortTrigger,
})
```

### uploadBlobFromStream

Uploads the `contentLength` bytes `openRead` reads, on every platform, without holding them in memory.
In a browser each chunk is handed to the browser as it is read, unless you gave `Blossom` an [HTTP client](#http-client) of your own.
It takes what a file picker gives, such as `PlatformFile.readAsByteStream` of `file_picker` or `XFile.openRead`:

```dart
final file = await FilePicker.pickFile();
final upload = blossom.uploadBlobFromStream(
  openRead: file!.readAsByteStream,
  contentLength: await file.length(),
);
```

`openRead` must read the same bytes from the start on every call: once to hash them, unless `precomputedSha256` is given, then once per server, and once more when a server refuses the body it was sent for want of an authorization or of a payment.
Hashing fails with an `ArgumentError` when it reads another length than `contentLength`.

```dart
BlobUpload uploadBlobFromStream({
  required Stream<List<int>> Function() openRead,
  required int contentLength,
  List<String>? serverUrls,
  String? contentType,
  UploadStrategy strategy = UploadStrategy.mirrorAfterSuccess,
  bool serverMediaOptimisation = false,
  AuthPolicy? auth,
  String? pubkeyToFetchUserServerList,
  String? precomputedSha256,
  List<String>? pinFor,
  Future<void>? abortTrigger,
})
```

### checkUpload

Asks each server whether it would take the upload before any byte is sent (BUD-06).
Branch on `statusCode` (413 means too large) and show `reason` to the user.
BUD-06 is optional: a server without it answers something like 404, which says nothing about the upload.
A 402 says the upload wants paying, see [Payments](#payments-bud-07).
A refused upload reports the same `statusCode` and `reason` in its `BlobUploadResult`.

```dart
Future<List<BlobUploadCheck>> checkUpload({
  required String sha256,
  required int contentLength,
  String? contentType,
  List<String>? serverUrls,
  bool serverMediaOptimisation = false,
  AuthPolicy? auth,
  String? pubkeyToFetchUserServerList,
  List<String>? pinFor,
  Future<void>? abortTrigger,
})
```

### getBlob

Downloads the blob, falling back to the next server when one does not have it, is offline, or serves other bytes.
The bytes hashed to `sha256`, so the blob is always `verified`.
With `maxBytes`, a server that serves more bytes than that is moved on from too.
When a server is cut, or stops sending (see [Timeouts](#timeouts)), the next one that has the blob goes on from there.
If the bytes of several servers do not make the blob, the last of them is asked for the whole of it, since nothing says which part is wrong.

```dart
Future<BlobResponse> getBlob({
  required String sha256,
  AuthPolicy? auth,
  bool authForAnyBlob = false,
  List<String>? serverUrls,
  String? pubkeyToFetchUserServerList,
  int? maxBytes,
  Future<void>? abortTrigger,
})
```

### downloadBlobToFile

Writes the blob to a file without holding it in memory, falling back to the next server as `getBlob` does.
Nothing is saved before the bytes proved to be the blob, so a download that fails leaves the file that was there.
A file that cannot be written fails with its own error, and no other server is tried.
On the web it opens the browser's download dialog, `outputPath` naming the file.

```dart
Future<void> downloadBlobToFile({
  required String sha256,
  required String outputPath,
  AuthPolicy? auth,
  bool authForAnyBlob = false,
  List<String>? serverUrls,
  String? pubkeyToFetchUserServerList,
  int? maxBytes,
  Future<void>? abortTrigger,
})
```

### checkBlob

Returns the url of a server that has the blob, without downloading it.
Useful for a video player that takes a url.

```dart
Future<String> checkBlob({
  required String sha256,
  AuthPolicy? auth,
  bool authForAnyBlob = false,
  List<String>? serverUrls,
  String? pubkeyToFetchUserServerList,
  Future<void>? abortTrigger,
})
```

### getBlobStream

Like `getBlob`, but streams the data in the chunks the server sends, read as you read them, which helps with large files such as videos.
The `BlobStream` gives the `mimeType` and the `contentLength` the server announced, and the bytes as `data`.
The bytes are checked once they were all read, so other bytes end `data` with a `BlossomHashMismatchException` rather than fall back to the next server.
With `maxBytes`, a server that says it will serve more is moved on from, and `data` ends with a `BlossomBlobTooLargeException` once one that did not say so serves more.
When a server is cut, or stops sending (see [Timeouts](#timeouts)), the next one that has the blob goes on from there.
When none does, `data` ends with the error of that cut, such as a `ClientException` or a `TimeoutException`.

A `BlobStream` holds its connection until `data` was read to the end, its subscription was cancelled or the `abortTrigger` completed.
Let go of one you will not read after all with `blob.data.listen(null).cancel()`.

```dart
final blob = await blossom.getBlobStream(sha256: hash, serverUrls: servers);
await for (final chunk in blob.data) {
  // ...
}
```

Keep what came of a download that was cut, and give it as `resumeFrom` to go on from there, on any server that has the blob:

```dart
final partial = File('$hash.part');
final blob = await blossom.getBlobStream(
  sha256: hash,
  serverUrls: servers,
  resumeFrom: await partial.exists() ? partial.openRead : null,
);
await blob.data.cast<List<int>>().pipe(
  partial.openWrite(mode: FileMode.append),
);
```

`data` is then what comes after those bytes, `contentLength` is still the size of the whole blob, and the hash is checked over both.
A server that does not send a part of a blob sends it whole, and its start is dropped, so `data` is the same.

```dart
Future<BlobStream> getBlobStream({
  required String sha256,
  AuthPolicy? auth,
  bool authForAnyBlob = false,
  List<String>? serverUrls,
  String? pubkeyToFetchUserServerList,
  Stream<List<int>> Function()? resumeFrom,
  int? maxBytes,
  Future<void>? abortTrigger,
})
```

### listBlobs

Lists the blobs a pubkey uploaded, as the first server that answers knows them (BUD-12).
The endpoint is optional and unrecommended, so many servers do not have it.

A `BlobListPage` holds at most `limit` blobs, the latest upload first, and names the server that answered.
For the next page, give its `nextCursor` as `cursor` and its `serverUrl` as `serverUrls`, since another server would not know the blob the cursor names.
A server that knows nothing of pages sends its whole list each time: the page is cut out of it, so this loop ends on such a server too:

```dart
var page = await blossom.listBlobs(pubkey: pubkey, limit: 100);
while (page.blobs.isNotEmpty) {
  // ...
  page = await blossom.listBlobs(
    pubkey: pubkey,
    serverUrls: [page.serverUrl],
    limit: 100,
    cursor: page.nextCursor,
  );
}
```

```dart
Future<BlobListPage> listBlobs({
  required String pubkey,
  List<String>? serverUrls,
  AuthPolicy? auth,
  String? cursor,
  int? limit,
  DateTime? since,
  DateTime? until,
  Future<void>? abortTrigger,
})
```

### deleteBlob

A server deletes a blob for whoever uploaded it, so name the uploader with `auth`.
Without it, the deletion is asked as the logged account, on the servers an `authHandler` agrees to.
With nobody to delete as, it throws a `BlossomAuthUnavailableException` before sending anything.

```dart
Future<List<BlobDeleteResult>> deleteBlob({
  required String sha256,
  List<String>? serverUrls,
  AuthPolicy? auth,
  String? pubkeyToFetchUserServerList,
  Future<void>? abortTrigger,
})
```

### mirrorToServers

Copies a blob that already lives somewhere else onto other servers, without downloading it first.
`blossomUrl` may end with a file extension, such as `https://cdn.example.com/<sha256>.pdf`.
A server that says it takes `POST /<sha256>` (BUD-13) is asked there, and any other on `PUT /mirror` (BUD-04).

```dart
Future<List<BlobUploadResult>> mirrorToServers({
  required Uri blossomUrl,
  required List<String> targetServerUrls,
  AuthPolicy? auth,
  List<String>? pinFor,
  Future<void>? abortTrigger,
})
```

### directDownload

Downloads any url, without Blossom.
Nothing checks what it serves, so the `BlobResponse` is not `verified`.
`directDownloadToFile` writes it to a file, and `directCheck` asks whether it can be read without downloading it.

```dart
Future<BlobResponse> directDownload({
  required Uri url,
  int? maxBytes,
  Future<void>? abortTrigger,
})
```

### report

The report is a signed event in the request body, so `never()` signs it with a throwaway key rather than sending nothing.
A server that refuses the report makes it throw an `HttpRequestException`, with the status it answered.
`eventId` is the event the blob was seen in, when there is one.

```dart
Future<void> report({
  required String sha256,
  required String reportType,
  required String reportMsg,
  required String serverUrl,
  String? eventId,
  AuthPolicy? auth,
  Future<void>? abortTrigger,
})
```

## Publishing a server list

`BlossomUserServerList` publishes the logged account's server list, the most trusted server first.
Its `accounts` is an [`AuthAccounts`](https://pub.dev/packages/dostr_signer#accounts-and-authentication), an interface to implement on the accounts of your app.
It takes a `publish` that signs an event as the logged account and sends it to its author's write relays:

```dart
final publishes = RelayPublishes(relayManager: relayManager);

final serverList = BlossomUserServerList(
  publish: (event) async {
    final signed = await accounts.getLoggedAccount()!.sign(event);
    final relayList = await nip65.fetch(signed.pubkey);
    return publishes
        .publish(
          signed,
          relays: relayList == null ? const [] : writeRelaysOf(relayList),
        )
        .done;
  },
  accounts: accounts,
);

await serverList.publishUserServerList(
  serverUrlsOrdered: ['https://blossom.example.com', 'https://cdn.example.com'],
);
```

`publishUserServerList` completes with whatever `publish` returns, here the answer of each relay.
Before signing anything, it throws a `FormatException` for a url that is not a server url, an `ArgumentError` for an empty list, and a `StateError` when nobody is logged in.

To read a user's server list, use `BlossomServersFetcher` and `blossomServersOf`, as in [Usage](#usage).
