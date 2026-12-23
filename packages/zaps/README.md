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
final lud16Link = Lnurl.linkFromLud16('name@domain.com')!;
final server = await lnurl.getLnurlResponse(lud16Link);

final invoice = await Zaps(lnurl: lnurl).fetchInvoice(
  lud16Link: lud16Link,
  amountSats: 21,
  signer: Bip340Signer(key.privateKey),
  pubkey: recipient,
  relays: [RelayUrl.parse('wss://relay.example.com')],
  lnurlResponse: server,
);

final zapReceipts = ZapReceipts(
  query: (filter, {required timeout}) => myRelays.query(filter, timeout),
  subscribe: (filter) {
    final sub = myRelays.subscribe(filter);
    return (events: sub.events, close: sub.close);
  },
  eventVerifier: const Bip340EventVerifier(),
);
final receipts = await zapReceipts
    .fetchZappedReceipts(pubkey: recipient, nostrPubkey: server.nostrPubkey!)
    .toList();
```

`Zaps` sends zaps and `ZapReceipts` reads their receipts: an app that does one of them only builds that one.

`lnurl` fetches the LNURL-pay metadata and the invoices through `HttpLnurlTransport`, which gives up on a server after its `timeout`, 10 seconds by default.
For another transport, such as a proxy, implement `LnurlTransport`: its one method gives the status and the body that a url answers, and `Lnurl` does the rest.
`query` streams the events relays hold for a filter, with their signatures verified, and ends once they are done or the timeout runs out.
`subscribe` opens a live subscription to a filter and returns its events, with their signatures verified, and a `close` to end it.
Both may give an event several times, as `RelayReqs` of `dostr_core` does when several relays hold it.
Leave out the one your app does not need: without `query`, `fetchZappedReceipts` and `fetchZappedReceiptsOfEvents` throw an `UnsupportedError`, and so does `subscribeToZapReceipts` without `subscribe`.
`eventVerifier` checks that the sender of a zap signed the zap request its receipt carries.

More in [example/](example/), which runs `query` and `subscribe` on the `RelayReqs` of [`dostr_core`](https://pub.dev/packages/dostr_core).

## Invoices

`Lnurl.linkFromLud16` gives the link of a lightning address, the url of its LNURL server, or null for what is not one.
It is an https url, or an http one for an onion domain, which needs a `LnurlTransport` that goes through Tor.

`Zaps.fetchInvoice` asks the LNURL server what it takes, has `signer` sign the zap request, then sends it to the server for an invoice.
Pass `eventId` or `addressableId` to zap an event, with its kind as `eventKind`, and `comment` for a message.
`relays` are where the server publishes the receipt: without any, `fetchInvoice` throws an `ArgumentError`.

When the server does not support zaps, `signer` is not asked and the invoice is a plain lightning one: `invoice.isZap` is false, and paying it publishes no receipt.
`supportsZaps` of the `LnurlResponse` that `getLnurlResponse(link)` returns tells it beforehand.
Pass that answer as `lnurlResponse`, and `fetchInvoice` does not ask the server for it again.

When `isZap` is true, the server says it supports zaps and got the zap request. The description hash of the invoice is not checked against it, so the receipt may still never come.

`fetchInvoice` and `getLnurlResponse` throw a `LnurlException` when they have nothing to give:

- `LnurlAmountOutOfRangeException`: the server does not take this amount, its `minSendable` and `maxSendable` say what it takes. Nothing was signed.
- `LnurlRefusedException`: the server answered with an error, its `reason` says why.
- `LnurlInvoiceAmountException`: the invoice is not for the amount asked, do not pay it.
- `LnurlRequestException`: the server cannot be reached, or does not answer as a LNURL-pay server.

For each step on its own, `Zaps.createZapRequest` signs a zap request, and `Lnurl.fetchInvoice` fetches an invoice from a `LnurlResponse`, with a zap request or without one for a plain payment.

## Splits

An event can name who to zap instead of its author, with weights, in its `zap` tags.
`ZapSplit.fromEvent` reads them and `ZapSplit.share` shares an amount between them, in whole sats that add up to it:

```dart
final splits = ZapSplit.fromEvent(event);
for (final (:split, :amountSats) in ZapSplit.share(1000, splits)) {
  print('$amountSats sats to ${split.pubkey}, found on ${split.relay}');
}
```

Each share is a zap of its own, with its own `fetchInvoice`, to the lightning address of `split.pubkey`.
`splits` is empty when the event names nobody: zap its author.

## Receipts

`fetchZappedReceipts` and `subscribeToZapReceipts` of `ZapReceipts` give the valid receipts (kind `9735`) of the zaps to a recipient, and to an event or addressable event when given, one per zap request:

```dart
final receipts = await zapReceipts
    .fetchZappedReceipts(
      pubkey: author,
      nostrPubkey: nostrPubkey,
      eventId: eventId,
    )
    .toList();

final live = zapReceipts.subscribeToZapReceipts(
  pubkey: author,
  nostrPubkey: nostrPubkey,
  limit: 20,
);
live.receipts.listen((receipt) => print(receipt.amountSats));
await live.close();
```

A subscription first gives the receipts the relays hold, then each new one.
`limit` and `since` bound the ones they hold: without either, it starts with all the past zaps of the recipient.
`since` is compared to the clock of the LNURL server, so leave it a margin.

`nostrPubkey` is the `nostrPubkey` of the recipient's LNURL server, which `getLnurlResponse(link)` of your `Lnurl` returns.
It is null when that server names no key for its receipts.
Only the receipts it signed are asked for, and only those that pass `ZapReceipt.verify` come out: `ZapReceipt.isValid`, the checks of NIP-57, and the signature of the sender on the zap request.
`ZapReceipt.isValid` checks that:

- The receipt names the recipient of the zap request it carries, and no other event than the one it zaps.
- The invoice has the amount of the zap request, to the millisat.
- The `lnurl` of the zap request, when it has one, is the recipient's, when you pass it as `recipientLnurl`. `Lnurl.encodeLink(lud16Link)` gives it. Some clients write the lightning address there instead of the bech32 form, which passes too.

Per NIP-57 this proves the receipt came from that server, not that the payment happened.
The signature of the zap request proves who asked for the invoice: without it, a server could show a zap from anyone.
One zap request gives one receipt, whatever the number of invoices: otherwise a server could make many zaps out of the one its sender signed.
The sender vouches for the amount only when the zap request has an `amount` tag, which is optional.
Receipts from a server the recipient used before no longer pass.
Neither `isValid` nor `verify` checks the signature of the receipt itself, so `query` and `subscribe` must, as `RelayReqs` of `dostr_core` does.

Relays cap how many events they return, so a total over a much zapped recipient needs several queries.
`fetchZappedReceipts` takes `since`, `until` and `limit` for that: ask again with the `paidAt` of the oldest receipt as `until`, and skip the receipts whose `zapRequest` you already have.
Page through one relay at a time, since each one stops at a different date.

`ZapReceipt.fromEvent(event)` reads a receipt without checking it, and `bolt11AmountMsats(invoice)` reads the amount of an invoice.

### The receipt of your own zap

The receipt of an invoice has it as its `bolt11`:

```dart
// the clock of the server may be late
final since = DateTime.now().subtract(const Duration(minutes: 10));
final invoice = await zaps.fetchInvoice(...);
await wallet.pay(invoice.invoice);

if (invoice.isZap) {
  final live = zapReceipts.subscribeToZapReceipts(
    pubkey: recipient,
    nostrPubkey: invoice.nostrPubkey!,
    since: since.millisecondsSinceEpoch ~/ 1000,
  );
  try {
    final receipt = await live.receipts
        .firstWhere((receipt) => receipt.bolt11 == invoice.invoice)
        .timeout(const Duration(seconds: 30));
    print('zapped ${receipt.amountSats} sats');
  } on TimeoutException {
    print('paid, but the server published no receipt yet');
  } finally {
    await live.close();
  }
}
```

`subscribe` must reach the `relays` given to `fetchInvoice`, since the server publishes the receipt there.
A receipt published before the subscription opens is not missed: `since` covers it.
A missing receipt does not mean that the payment failed, only your wallet knows that.

### Many events at once

`fetchZappedReceiptsOfEvents` asks for the receipts of all the notes of a feed in one request, and gives the valid ones, one per zap request:

```dart
// nostrPubkeys: the nostrPubkey of the LNURL server of each author
final receipts = zapReceipts.fetchZappedReceiptsOfEvents(
  recipients: {
    for (final note in notes)
      note.id: [
        if (nostrPubkeys[note.pubkey] case final nostrPubkey?)
          ZapRecipient(pubkey: note.pubkey, nostrPubkey: nostrPubkey),
      ],
  },
);
await for (final receipt in receipts) {
  print('${receipt.amountSats} sats on ${receipt.eventId}');
}
```

`recipients` says who each note is to zap: its author, or for a note with [splits](#splits), one `ZapRecipient` per split.
Zaps to anyone else are dropped: otherwise anyone could add zaps to the notes of others by zapping themselves.
A note without recipients is not asked for.

`limit` counts the receipts of all the notes together, so a much zapped one can leave none for the others.
The receipt of a zap on an addressable event may name it by its coordinate only: use `fetchZappedReceipts` with its `addressableId`.

## Coming from `ndk`

`ZapRequest`, `ZapReceipt`, `InvoiceResponse`, `Lnurl` and `LnurlResponse` keep their names, and `LnurlTransportHttpImpl` is now `HttpLnurlTransport`.
`LnurlTransport` has one method, `get`, instead of `requestLnurlResponse` and `fetchInvoice`: `Lnurl` reads the answers and their errors itself.
`Lnurl.getLud16LinkFromLud16` is now `Lnurl.linkFromLud16`.
The deep imports under `package:ndk/domain_layer/usecases/zaps/`, `package:ndk/domain_layer/usecases/lnurl/`, `package:ndk/domain_layer/repositories/lnurl_transport.dart` and `package:ndk/data_layer/repositories/lnurl_http_impl.dart` are now `package:dostr_zaps/dostr_zaps.dart`.
`Zaps` is now two classes: `Zaps`, which takes a `lnurl` only, for `fetchInvoice` and `createZapRequest`, and `ZapReceipts`, which takes `query`, `subscribe` or both instead of `requests`, and an `eventVerifier`, for `fetchZappedReceipts` and `subscribeToZapReceipts`.
`Zaps.fetchInvoice` makes and signs the zap request itself: give it what `createZapRequest` took instead of a `zapRequest`. `Lnurl.fetchInvoice` still takes one.
`createZapRequest` is static, no longer takes a `pollOption`, and throws an `ArgumentError` for empty `relays`.
`fetchZappedReceipts` and `subscribeToZapReceipts` take the `nostrPubkey` of the recipient's LNURL server, and give only the receipts that pass `ZapReceipt.verify`, one per zap request.
`fetchInvoice` and `getLnurlResponse` throw a `LnurlException` instead of returning null, and `Lnurl.fetchInvoice` an `ArgumentError` for a zap request that is not signed or is for another amount.
`subscribeToZapReceipts` returns a `ZapReceiptsSubscription` instead of an `NdkResponse`: read the `ZapReceipt`s of `receipts` instead of the events of `stream`, and call `close()` instead of `ndk.requests.closeSubscription(response.requestId)`.
`Lnurl.getAmountFromBolt11(bolt11)` is now `bolt11AmountMsats(bolt11)`, in millisats, and null rather than 0 for an invoice it cannot read.
`ZapReceipt`, `LnurlResponse` and `InvoiceResponse` are immutable.
`ZapReceipt.anon` comes from the zap request instead of the receipt.
`ZapRequest.nip01Event` throws an `ArgumentError` for an event of another kind instead of changing its kind.
