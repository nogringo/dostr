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
import 'package:dostr_negentropy/dostr_negentropy.dart';

final mine = prepareNegentropyItems([
  for (final event in localEvents)
    NegentropyItem.fromHex(timestamp: event.createdAt, idHex: event.id),
]);

// the initiator opens, the payload of a NEG-OPEN
var message = NegentropyEncoder.createInitialMessage(mine);

while (message.length > 1) {
  // the other side answers, the payload of a NEG-MSG
  final answer = NegentropyEncoder.respond(message, theirs);

  final result = NegentropyEncoder.reconcile(answer, mine);
  // result.needIds: only the other side holds them, haveIds: only this side
  message = result.response;
}
```

An item is the `created_at` and the id of an event.
`prepareNegentropyItems` sorts them and drops the duplicates once, so `reconcile` and `respond` do not sort them again every round.
Keep the `PreparedNegentropyItems` it returns as it is: a copy, as `toList` makes, is a plain list they sort again.

A message of the version byte alone means every range matched: the initiator has nothing more to send, and the reconciliation is over.
The responder still sends it, since it is what tells the initiator so.

`NegentropyEncoder.hexToBytes` and `bytesToHex` convert a message to and from the hex NIP-77 puts on the wire.

## Frame size limit

`reconcile` and `respond` take a `frameSizeLimit`, in bytes before hex encoding, to stay under the message length a relay accepts.
A message cut short ends on one fingerprint for the rest of the set, which the next rounds split again.
Pass 0 for no limit, or at least 4096 (`NegentropyEncoder.minFrameSizeLimit`), the room the first range of a message needs.
`checkFrameSizeLimit` throws the same `ArgumentError` they do for a limit in between, for a caller that wants it before the first round.

## Errors

`reconcile` and `respond` throw a `FormatException` for a message they cannot read: an unknown mode, a truncated range, a first byte that is no version.
For a message of another protocol version, `reconcile` throws one too, and `respond` returns the version byte alone, which the spec has a responder send for the initiator to retry with that version.
`NegentropyItem` throws an `ArgumentError` for an id that is not 32 bytes or a timestamp out of range.
