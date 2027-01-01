import 'package:dostr_core/dostr_core.dart';

import 'attempt.dart';
import 'queued_publish.dart';
import 'replaceable.dart';

/// What the queue keeps in memory of a stored record, whatever its status:
/// what its indexes need, without the event but for a deletion request.
final class RecordSummary {
  final String key;
  final String? account;
  final int createdAt;

  /// When the record was first read or stored, to keep the queue order
  /// between records queued in the same millisecond.
  final int sequence;

  /// [QueuedPublish.settledAt].
  final int? settledAt;

  final int? lastAttemptAt;

  /// The address of a replaceable or addressable event, null for any other.
  final String? address;

  /// The version of a replaceable or addressable event at [address].
  final EventVersion? version;

  /// The relays that accepted a replaceable or addressable event.
  final List<RelayUrl> acked;

  /// The event of a deletion request not cancelled.
  final Nip01Event? deletion;

  /// The relays a pending or failed record cut off as unreachable.
  final List<RelayUrl> unreachableCutOff;

  /// The relays a pending or failed record cut off for asking an identity.
  final List<RelayUrl> identityCutOff;

  RecordSummary._({
    required this.key,
    required this.account,
    required this.createdAt,
    required this.sequence,
    required this.settledAt,
    required this.lastAttemptAt,
    required this.address,
    required this.version,
    required this.acked,
    required this.deletion,
    required this.unreachableCutOff,
    required this.identityCutOff,
  });

  factory RecordSummary.of(QueuedPublish record, {required int sequence}) {
    final status = record.status;
    final address = replaceableAddress(record.event);
    final worked =
        status == QueuedPublishStatus.pending ||
        status == QueuedPublishStatus.failed;
    List<RelayUrl> cutOff(CutOff why) {
      if (!worked) return const [];
      final relays = cutOffRelays(record, why);
      return relays.isEmpty ? const [] : relays;
    }

    return RecordSummary._(
      key: record.key,
      account: record.account,
      createdAt: record.createdAt,
      sequence: sequence,
      settledAt: record.settledAt,
      lastAttemptAt: record.lastAttemptAt,
      address: address,
      version: address == null ? null : versionOf(record.event),
      acked: address == null ? const [] : record.ackedRelays,
      deletion:
          record.event.kind == 5 && status != QueuedPublishStatus.cancelled
          ? record.event
          : null,
      unreachableCutOff: cutOff(CutOff.unreachable),
      identityCutOff: cutOff(CutOff.identity),
    );
  }

  /// By [createdAt], then [sequence]: the order the records were queued in.
  static int inQueueOrder(RecordSummary a, RecordSummary b) {
    final byCreation = a.createdAt.compareTo(b.createdAt);
    return byCreation != 0 ? byCreation : a.sequence.compareTo(b.sequence);
  }
}
