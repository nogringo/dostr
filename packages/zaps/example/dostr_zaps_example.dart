import 'dart:async';

import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_zaps/dostr_zaps.dart';
import 'package:http/http.dart' as http;

/// `dart run example/dostr_zaps_example.dart wss://relay.example.com <hex pubkey> name@domain.com`
///
/// Lists the valid zap receipts of the pubkey, whose lightning address is
/// `name@domain.com`, then fetches a 21 sat zap invoice for it and waits two
/// minutes for its receipt.
Future<void> main(List<String> args) async {
  final relay = RelayUrl.parse(args[0]);
  final recipient = args[1];
  final lud16Link = Lnurl.linkFromLud16(args[2])!;
  final lnurl = Lnurl(transport: HttpLnurlTransport(http.Client()));
  final relayManager = RelayManager(
    nostrTransportFactory: webSocketTransportFactory(),
  );
  const eventVerifier = Bip340EventVerifier();
  final relayReqs = RelayReqs(
    relayManager: relayManager,
    eventVerifier: eventVerifier,
  );

  final zapReceipts = ZapReceipts(
    query: (filter, {required timeout}) => relayReqs
        .req(
          relays: {
            relay: [filter],
          },
          timeout: timeout,
        )
        .events
        .map((received) => received.event),
    subscribe: (filter) {
      final req = relayReqs.req(
        relays: {
          relay: [filter],
        },
        closeOnEose: false,
      );
      return (
        events: req.events.map((received) => received.event),
        close: req.close,
      );
    },
    eventVerifier: eventVerifier,
  );

  try {
    await run(zapReceipts, lnurl, lud16Link, recipient, relay);
  } on LnurlException catch (e) {
    print('${args[2]}: $e');
  } finally {
    await relayManager.dispose();
  }
}

Future<void> run(
  ZapReceipts zapReceipts,
  Lnurl lnurl,
  String lud16Link,
  String recipient,
  RelayUrl relay,
) async {
  final server = await lnurl.getLnurlResponse(lud16Link);
  final nostrPubkey = server.nostrPubkey;
  if (nostrPubkey == null) {
    print('the recipient does not take zaps');
  } else {
    final receipts = zapReceipts.fetchZappedReceipts(
      pubkey: recipient,
      nostrPubkey: nostrPubkey,
      limit: 100,
    );
    await for (final receipt in receipts) {
      print(
        '${receipt.amountSats} sats from ${receipt.sender}: ${receipt.comment}',
      );
    }
  }

  // the clock of the server may be late
  final since = DateTime.now().subtract(const Duration(minutes: 10));
  final key = Bip340.generateKeyPair();
  final invoice = await Zaps(lnurl: lnurl).fetchInvoice(
    lud16Link: lud16Link,
    amountSats: 21,
    signer: Bip340Signer(key.privateKey),
    pubkey: recipient,
    relays: [relay],
    lnurlResponse: server,
  );
  print('${invoice.isZap ? 'zap' : 'plain'} invoice: ${invoice.invoice}');
  if (!invoice.isZap) return;

  final live = zapReceipts.subscribeToZapReceipts(
    pubkey: recipient,
    nostrPubkey: invoice.nostrPubkey!,
    since: since.millisecondsSinceEpoch ~/ 1000,
  );
  try {
    final receipt = await live.receipts
        .firstWhere((receipt) => receipt.bolt11 == invoice.invoice)
        .timeout(const Duration(minutes: 2));
    print('zapped ${receipt.amountSats} sats');
  } on TimeoutException {
    print('no receipt yet');
  } finally {
    await live.close();
  }
}
