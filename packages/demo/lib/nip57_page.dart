import 'dart:async';

import 'package:dostr_bip340/dostr_bip340.dart';
import 'package:dostr_core/dostr_core.dart' show RelayUrl;
import 'package:dostr_fetchers/dostr_fetchers.dart';
import 'package:dostr_flutter/dostr_flutter.dart';
import 'package:dostr_nip19/dostr_nip19.dart';
import 'package:dostr_zaps/dostr_zaps.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'main.dart';

const _receiptsShown = 20;

typedef _Recipient = ({
  String pubkey,
  String lud16,
  String lud16Link,
  LnurlResponse server,
  List<RelayUrl> relays,
});

class Nip57Page extends StatefulWidget {
  const Nip57Page({super.key});

  @override
  State<Nip57Page> createState() => _Nip57PageState();
}

class _Nip57PageState extends State<Nip57Page> {
  final _recipientController = TextEditingController(
    text: accounts.loggedPubkey ?? '',
  );
  final _amountController = TextEditingController(text: '21');
  final _commentController = TextEditingController();

  bool _loading = false;
  _Recipient? _recipient;
  String? _recipientError;

  bool _fetchingInvoice = false;
  InvoiceResponse? _invoice;
  String? _invoiceError;

  ZapReceiptsSubscription? _live;
  final List<ZapReceipt> _receipts = [];

  @override
  void dispose() {
    _live?.close();
    _recipientController.dispose();
    _amountController.dispose();
    _commentController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final input = _recipientController.text.trim();
    final pubkey = Npub.tryDecode(input)?.pubkey ?? input;
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(pubkey)) {
      setState(
        () => _recipientError = 'Recipient must be an npub or a hex pubkey',
      );
      return;
    }

    _live?.close();
    _live = null;
    setState(() {
      _loading = true;
      _recipient = null;
      _recipientError = null;
      _invoice = null;
      _invoiceError = null;
      _receipts.clear();
    });

    try {
      final recipient = await _fetchRecipient(pubkey);
      if (!mounted) return;
      setState(() => _recipient = recipient);
      _listenToReceipts(recipient);
    } catch (e) {
      if (mounted) setState(() => _recipientError = _describe(e));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<_Recipient> _fetchRecipient(String pubkey) async {
    final (metadata, relayList) = await (
      dostrFlutter.loadMetadata(pubkey),
      nip65Fetcher.fetch(pubkey),
    ).wait;
    final lud16 = metadata?.lud16?.trim() ?? '';
    final lud16Link = Lnurl.linkFromLud16(lud16);
    if (lud16Link == null) {
      throw const FormatException('This account has no lightning address');
    }
    final readRelays = relayList == null
        ? const <RelayUrl>[]
        : readRelaysOf(relayList);
    return (
      pubkey: pubkey,
      lud16: lud16,
      lud16Link: lud16Link,
      server: await lnurl.getLnurlResponse(lud16Link),
      relays: readRelays.isEmpty ? defaultIndexerRelays : readRelays,
    );
  }

  void _listenToReceipts(_Recipient recipient) {
    final nostrPubkey = recipient.server.nostrPubkey;
    if (nostrPubkey == null) return;

    final live =
        ZapReceipts(
          subscribe: (filter) {
            final req = relayReqs.req(
              relays: {
                for (final relay in recipient.relays) relay: [filter],
              },
              closeOnEose: false,
            );
            return (
              events: req.events.map((received) => received.event),
              close: req.close,
            );
          },
          eventVerifier: eventVerifier,
        ).subscribeToZapReceipts(
          pubkey: recipient.pubkey,
          nostrPubkey: nostrPubkey,
          limit: _receiptsShown,
        );
    _live = live;
    live.receipts.listen((receipt) {
      if (!mounted || _live != live) return;
      setState(() {
        _receipts
          ..add(receipt)
          ..sort((a, b) => b.paidAt.compareTo(a.paidAt));
      });
    });
  }

  Future<void> _fetchInvoice(_Recipient recipient) async {
    final amountSats = int.tryParse(_amountController.text.trim());
    if (amountSats == null || amountSats <= 0) {
      setState(() => _invoiceError = 'Amount must be a number of sats');
      return;
    }

    setState(() {
      _fetchingInvoice = true;
      _invoice = null;
      _invoiceError = null;
    });
    try {
      final account = accounts.getLoggedAccount();
      final invoice = await Zaps(lnurl: lnurl).fetchInvoice(
        lud16Link: recipient.lud16Link,
        amountSats: amountSats,
        signer: account != null && account.canSign
            ? account
            : Bip340Signer(Bip340.generateKeyPair().privateKey),
        pubkey: recipient.pubkey,
        relays: recipient.relays,
        comment: _commentController.text.trim(),
        lnurlResponse: recipient.server,
      );
      if (mounted) setState(() => _invoice = invoice);
    } catch (e) {
      if (mounted) setState(() => _invoiceError = _describe(e));
    } finally {
      if (mounted) setState(() => _fetchingInvoice = false);
    }
  }

  String _describe(Object error) => switch (error) {
    LnurlAmountOutOfRangeException(:final minSendable, :final maxSendable) =>
      'The server takes ${_range(minSendable, maxSendable)}',
    LnurlRefusedException(:final reason) => 'The server refused: $reason',
    LnurlInvoiceAmountException() =>
      'The server gave an invoice of another amount, do not pay it',
    LnurlRequestException(:final host) =>
      '$host does not answer as a LNURL-pay server',
    FormatException(:final message) => message,
    _ => '$error',
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final recipient = _recipient;
    final invoice = _invoice;

    return Scaffold(
      appBar: AppBar(title: const Text('NIP-57 Zaps')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TextField(
            controller: _recipientController,
            enabled: !_loading && !_fetchingInvoice,
            decoration: const InputDecoration(
              labelText: 'Recipient',
              hintText: 'npub or hex pubkey',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _loading || _fetchingInvoice ? null : _load,
            icon: _loading ? const _Spinner() : const Icon(Icons.search),
            label: const Text('Find the lightning address'),
          ),
          if (_recipientError != null) _ErrorText(_recipientError!),
          if (recipient != null) ...[
            const SizedBox(height: 16),
            Card(
              child: ListTile(
                leading: NPicture(
                  dostrFlutter: dostrFlutter,
                  pubkey: recipient.pubkey,
                ),
                title: Text(recipient.lud16),
                subtitle: Text(
                  '${recipient.server.supportsZaps ? 'Takes zaps' : 'Takes payments, but no zaps'}'
                  ', ${_range(recipient.server.minSendable, recipient.server.maxSendable)}',
                ),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _amountController,
              enabled: !_fetchingInvoice,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: 'Amount in sats',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _commentController,
              enabled: !_fetchingInvoice,
              decoration: InputDecoration(
                labelText: 'Comment',
                helperText: accounts.canSign
                    ? null
                    : 'Nobody is logged in: a one-time key signs the zap',
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: _fetchingInvoice
                  ? null
                  : () => _fetchInvoice(recipient),
              icon: _fetchingInvoice
                  ? const _Spinner()
                  : const Icon(Icons.bolt),
              label: const Text('Get an invoice'),
            ),
          ],
          if (_invoiceError != null) _ErrorText(_invoiceError!),
          if (invoice != null) ...[
            const SizedBox(height: 16),
            _InvoiceCard(
              key: ValueKey(invoice.invoice),
              invoice: invoice,
              receipt: _receipts
                  .where((receipt) => receipt.bolt11 == invoice.invoice)
                  .firstOrNull,
            ),
          ],
          if (_receipts.isNotEmpty) ...[
            const SizedBox(height: 24),
            Text('Last zaps', style: theme.textTheme.titleMedium),
            for (final receipt in _receipts.take(_receiptsShown))
              ListTile(
                key: ValueKey(receipt.id),
                contentPadding: EdgeInsets.zero,
                leading: NPicture(
                  dostrFlutter: dostrFlutter,
                  pubkey: receipt.sender,
                ),
                title: NName(
                  dostrFlutter: dostrFlutter,
                  pubkey: receipt.sender,
                ),
                subtitle: (receipt.comment ?? '').isEmpty
                    ? null
                    : Text(receipt.comment!),
                trailing: Text('${receipt.amountSats} sats'),
              ),
          ],
        ],
      ),
    );
  }
}

String _range(int? minMsats, int? maxMsats) => switch ((minMsats, maxMsats)) {
  (null, null) => 'any amount',
  (final min?, null) => 'at least ${(min / 1000).ceil()} sats',
  (null, final max?) => 'at most ${max ~/ 1000} sats',
  (final min?, final max?) =>
    'from ${(min / 1000).ceil()} to ${max ~/ 1000} sats',
};

class _InvoiceCard extends StatefulWidget {
  final InvoiceResponse invoice;

  /// the receipt of [invoice], once it is paid
  final ZapReceipt? receipt;

  const _InvoiceCard({super.key, required this.invoice, required this.receipt});

  @override
  State<_InvoiceCard> createState() => _InvoiceCardState();
}

class _InvoiceCardState extends State<_InvoiceCard> {
  bool _copied = false;

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.invoice.invoice));
    if (mounted) setState(() => _copied = true);
  }

  @override
  Widget build(BuildContext context) {
    final receipt = widget.receipt;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectableText(
              widget.invoice.invoice,
              maxLines: 3,
              style: const TextStyle(fontFamily: 'monospace'),
            ),
            const SizedBox(height: 8),
            TextButton.icon(
              onPressed: _copy,
              icon: Icon(_copied ? Icons.check : Icons.copy),
              label: Text(_copied ? 'Copied' : 'Copy the invoice'),
            ),
            const SizedBox(height: 8),
            if (receipt != null)
              Row(
                children: [
                  const Icon(Icons.bolt, color: Colors.orange),
                  const SizedBox(width: 8),
                  Text('Zapped ${receipt.amountSats} sats'),
                ],
              )
            else if (widget.invoice.isZap)
              const Row(
                children: [
                  _Spinner(),
                  SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      'Pay it with your wallet, the receipt shows up here',
                    ),
                  ),
                ],
              )
            else
              const Text('A plain invoice: paying it publishes no zap receipt'),
          ],
        ),
      ),
    );
  }
}

class _ErrorText extends StatelessWidget {
  final String message;

  const _ErrorText(this.message);

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 16),
    child: Text(
      message,
      style: TextStyle(color: Theme.of(context).colorScheme.error),
    ),
  );
}

class _Spinner extends StatelessWidget {
  const _Spinner();

  @override
  Widget build(BuildContext context) => const SizedBox(
    width: 18,
    height: 18,
    child: CircularProgressIndicator(strokeWidth: 2),
  );
}
