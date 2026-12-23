# dostr_zaps

[NIP-57](https://github.com/nostr-protocol/nips/blob/master/57.md) zaps for Nostr: create zap requests, share a zap between several recipients, fetch the invoice to pay from a lightning address ([LUD-06](https://github.com/lnurl/luds/blob/luds/06.md), [LUD-16](https://github.com/lnurl/luds/blob/luds/16.md)), and read zap receipts.
Paying the invoice is up to your wallet.

## Standalone

```yaml
dependencies:
  dostr_zaps: ^0.1.0
  dostr_bip340: ^0.1.0
  dostr_relay_url: ^0.1.0
  http: ^1.6.0
```

```dart
import 'package:http/http.dart' as http;
import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_relay_url/dostr_relay_url.dart';
import 'package:dostr_zaps/dostr_zaps.dart';

final lnurl = Lnurl(transport: HttpLnurlTransport(http.Client()));
final zaps = Zaps(
  query: (filter, {required timeout}) => myRelays.query(filter, timeout),
  subscribe: (filter) {
    final sub = myRelays.subscribe(filter);
    return (events: sub.events, close: sub.close);
  },
  lnurl: lnurl,
  eventVerifier: Bip340EventVerifier(),
);

final lud16Link = Lnurl.getLud16LinkFromLud16('name@domain.com')!;
final zapRequest = await zaps.createZapRequest(
  amountSats: 21,
  signer: Bip340Signer(key.privateKey),
  pubkey: recipient,
  lud16Link: lud16Link,
  relays: [RelayUrl.parse('wss://relay.example.com')],
);
final invoice = await zaps.fetchInvoice(
  lud16Link: lud16Link,
  amountSats: 21,
  zapRequest: zapRequest,
);

final server = await lnurl.getLnurlResponse(lud16Link);
final receipts = await zaps
    .fetchZappedReceipts(pubkey: recipient, nostrPubkey: server.nostrPubkey!)
    .toList();
```

`query` streams the events relays hold for a filter, with their signatures verified, and ends once they are done or the timeout runs out.
`subscribe` opens a live subscription to a filter and returns its events, with their signatures verified, and a `close` to end it.
`lnurl` fetches the LNURL-pay metadata and the invoices, `HttpLnurlTransport` does it over HTTPS.
It gives up on a server after its `timeout`, 10 seconds by default.
`eventVerifier` checks that the sender of a zap signed the zap request its receipt carries.

`Lnurl.getLud16LinkFromLud16` returns null for what is not a lightning address.

Pass `eventId` or `addressableId` to `createZapRequest` to zap an event, with its kind as `eventKind`, and `comment` for a message.
`lud16Link` adds the `lnurl` tag that NIP-57 recommends.

The invoice carries the zap request only when the LNURL server supports zaps.
Otherwise, or without a zap request, it is a plain lightning invoice: `invoice.isZap` is false, and paying it publishes no receipt.

`fetchInvoice` and `getLnurlResponse` throw a `LnurlException` when they have nothing to give:

- `LnurlAmountOutOfRangeException`: the server does not take this amount, its `minSendable` and `maxSendable` say what it takes.
- `LnurlRefusedException`: the server answered with an error, its `reason` says why.
- `LnurlInvoiceAmountException`: the invoice is not for the amount asked, do not pay it.
- `LnurlRequestException`: the server cannot be reached, or does not answer as a LNURL-pay server.

More in [example/](example/), which runs `query` and `subscribe` on the `RelayReqs` of [`dostr_core`](https://pub.dev/packages/dostr_core).

## Splits

An event can name who to zap instead of its author, with weights, in its `zap` tags.
`ZapSplit.fromEvent` reads them and `ZapSplit.share` shares an amount between them, in whole sats that add up to it:

```dart
final splits = ZapSplit.fromEvent(event);
for (final (:split, :amountSats) in ZapSplit.share(1000, splits)) {
  print('$amountSats sats to ${split.pubkey}, found on ${split.relay}');
}
```

Each share is a zap of its own, with its own zap request and invoice, to the lightning address of `split.pubkey`.
`splits` is empty when the event names nobody: zap its author.

## Receipts

`fetchZappedReceipts` and `subscribeToZapReceipts` give the valid receipts (kind `9735`) of the zaps to a recipient, and to an event or addressable event when given:

```dart
final receipts = await zaps
    .fetchZappedReceipts(
      pubkey: author,
      nostrPubkey: nostrPubkey,
      eventId: eventId,
    )
    .toList();

final live = zaps.subscribeToZapReceipts(
  pubkey: author,
  nostrPubkey: nostrPubkey,
);
live.receipts.listen((receipt) => print(receipt.amountSats));
await live.close();
```

`nostrPubkey` is the `nostrPubkey` of the recipient's LNURL server, which `getLnurlResponse(link)` of your `Lnurl` returns.
It is null when that server does not support zaps.
Only the receipts it signed are asked for, and only those that pass `ZapReceipt.isValid`, the checks of NIP-57, and whose zap request is signed by its sender, come out.
`ZapReceipt.isValid` checks that:

- The receipt names the recipient of the zap request it carries.
- The invoice has the amount of the zap request, to the millisat.
- The `lnurl` of the zap request, when it has one, is the recipient's, when you pass it as `recipientLnurl`. `Lnurl.encodeLink(lud16Link)` gives it.

Per NIP-57 this proves the receipt came from that server, not that the payment happened.
The signature of the zap request proves who asked for the invoice: without it, a server could show a zap from anyone.
Receipts from a server the recipient used before no longer pass.
`ZapReceipt.isValid` checks no signature, so `query` and `subscribe` must verify the ones of the receipts, as `RelayReqs` of `dostr_core` does.
If you read receipts with `ZapReceipt.fromEvent`, verify `zapRequest` too before you show its `sender`.

Relays cap how many events they return, so a total over a much zapped recipient needs several queries.
`fetchZappedReceipts` takes `since`, `until` and `limit` for that: ask again with the `paidAt` of the oldest receipt as `until`, and skip the receipts whose `id` you already have.
Page through one relay at a time, since each one stops at a different date.

`ZapReceipt.fromEvent(event)` reads a receipt without checking it, and `bolt11AmountMsats(invoice)` reads the amount of an invoice.

## Coming from `ndk`

`Zaps`, `ZapRequest`, `ZapReceipt`, `InvoiceResponse`, `Lnurl` and `LnurlResponse` keep their names, and `LnurlTransportHttpImpl` is now `HttpLnurlTransport`.
The deep imports under `package:ndk/domain_layer/usecases/zaps/`, `package:ndk/domain_layer/usecases/lnurl/`, `package:ndk/domain_layer/repositories/lnurl_transport.dart` and `package:ndk/data_layer/repositories/lnurl_http_impl.dart` are now `package:dostr_zaps/dostr_zaps.dart`.
`Zaps` takes `query` and `subscribe` instead of `requests`, and an `eventVerifier`.
`fetchZappedReceipts` and `subscribeToZapReceipts` take the `nostrPubkey` of the recipient's LNURL server, and give only the receipts that pass `ZapReceipt.isValid` and whose zap request is signed.
`fetchInvoice` and `getLnurlResponse` throw a `LnurlException` instead of returning null, and `fetchInvoice` an `ArgumentError` for a zap request that is not signed or is for another amount.
`subscribeToZapReceipts` returns a `ZapReceiptsSubscription` instead of an `NdkResponse`: read the `ZapReceipt`s of `receipts` instead of the events of `stream`, and call `close()` instead of `ndk.requests.closeSubscription(response.requestId)`.
`Lnurl.getAmountFromBolt11(bolt11)` is now `bolt11AmountMsats(bolt11)`, in millisats, and null rather than 0 for an invoice it cannot read.
`ZapReceipt`, `LnurlResponse` and `InvoiceResponse` are immutable.
`ZapReceipt.anon` comes from the zap request instead of the receipt.
