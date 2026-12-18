# dostr_negentropy

The [Negentropy V1](https://github.com/hoytech/negentropy/blob/master/docs/negentropy-protocol-v1.md) set reconciliation codec, in pure Dart: two sides that each hold a set of event ids find which ones the other is missing, without sending either set.
[NIP-77](https://github.com/nostr-protocol/nips/blob/master/77.md) carries its messages in NEG-OPEN and NEG-MSG.

This package only builds and reads those messages.
To sync with a relay, use [`dostr_nip77`](https://pub.dev/packages/dostr_nip77), which runs it on the connections of `dostr_core` and exports this package's classes.
Depend on this one directly for the other side, such as a relay that answers NEG-OPEN.

## Install

```yaml
dependencies:
  dostr_negentropy: ^0.1.0
```

## Usage

```dart
import 'dart:typed_data';

import 'package:dostr_negentropy/dostr_negentropy.dart';

final initiator = Negentropy([
  for (final event in localEvents)
    NegentropyItem.fromHex(timestamp: event.createdAt, idHex: event.id),
]);

// the initiator opens, the payload of a NEG-OPEN
Uint8List? message = initiator.initiate();

while (message != null) {
  // the other side answers from a Negentropy of its own, the payload of a
  // NEG-MSG
  final answer = responder.respond(message);

  final result = initiator.reconcile(answer);
  // result.needIds: only the other side holds them, haveIds: only this side
  message = result.response;
}
```

A `Negentropy` is one side of a reconciliation.
An item is the `created_at` and the id of an event: it takes them in any order, and sorts them once for every round.

`reconcile` returns no `response` once both sides agree: the reconciliation is over.
The last answer of the responder is then the version byte alone, which it still sends, since it is what tells the initiator that every range matched.

`Negentropy.hexToBytes` and `bytesToHex` convert a message to and from the hex NIP-77 puts on the wire.

## Frame size limit

A `Negentropy` takes a `frameSizeLimit`, in bytes before hex encoding, to keep what `reconcile` and `respond` return under the message length a relay accepts.
A message cut short ends on one fingerprint for the rest of the set, which the next rounds split again.
Pass 0 for no limit, or at least 4096 (`Negentropy.minFrameSizeLimit`), the room the first range of a message needs.
The constructor throws an `ArgumentError` for a limit in between, and so does `Negentropy.checkFrameSizeLimit`, for a caller that has no items yet.

## Errors

`reconcile` and `respond` throw a `FormatException` for a message they cannot read: an unknown mode, a truncated range, a first byte that is no version.
For a message of another protocol version, `reconcile` throws one too, and `respond` returns the version byte alone, which the spec has a responder send for the initiator to retry with that version.
`NegentropyItem` throws an `ArgumentError` for an id that is not 32 bytes or a timestamp out of range.
