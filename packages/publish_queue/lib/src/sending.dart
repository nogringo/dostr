import 'package:dostr_core/dostr_core.dart' show RelayUrl;

import 'queued_publish.dart';
import 'unreachable_relays.dart';

/// One attempt in flight at a record. Attempts at the same record overlap as
/// long as they share no relay.
class Sending {
  /// The record as it was when the attempt started.
  final QueuedPublish record;

  /// The relays it sends the event to, with what gives back the publish slot
  /// it holds of each.
  final Map<RelayUrl, void Function()> slots;

  /// The relays left out while they wait out their backoff.
  final Map<RelayUrl, UnreachableRelay> waiting;

  /// Whether this is a try of relays the record cut off.
  final bool isProbe;

  /// Whether a call asked for one of [relays] again meanwhile.
  bool askedAgain = false;

  Sending(
    this.record, {
    required this.slots,
    required this.waiting,
    required this.isProbe,
  });

  Iterable<RelayUrl> get relays => slots.keys;

  /// Whether [current], the record as it is now, asks for one of [relays]
  /// beyond this attempt: it is still owed, or `republish` pushes to it anew.
  bool isAskedBy(QueuedPublish current) =>
      (current.status == QueuedPublishStatus.pending &&
          current.remainingRelays.any(slots.containsKey)) ||
      (current.forcedRelays ?? const <RelayUrl>[]).any(
        (relay) =>
            slots.containsKey(relay) &&
            record.pushes[relay] != current.pushes[relay],
      );
}
