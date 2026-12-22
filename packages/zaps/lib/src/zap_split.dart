import 'dart:math';

import 'package:dostr_nip01/dostr_nip01.dart';
import 'package:dostr_relay_url/dostr_relay_url.dart';

/// One of the recipients that the `zap` tags of an event name, to zap instead
/// of its author (NIP-57, appendix G).
final class ZapSplit {
  /// the recipient
  final String pubkey;

  /// where to find the metadata of [pubkey], when the tag gives a valid url
  final RelayUrl? relay;

  /// the part of [pubkey], relative to the weights of the other splits
  final double weight;

  const ZapSplit({required this.pubkey, this.relay, this.weight = 1});

  static final _pubkey = RegExp(r'^[0-9a-f]{64}$');

  /// The splits of [event], or an empty list when it names nobody to zap: zap
  /// its author then.
  ///
  /// The splits weigh the same when no tag has a weight. When some have one,
  /// the tags without a weight, or with a weight of 0, are left out. A weight
  /// that is not a positive number counts as none, and a tag without a hex
  /// pubkey is ignored.
  static List<ZapSplit> fromEvent(Nip01Event event) {
    final tags = [
      for (final tag in event.tags)
        if (tag.length > 1 && tag[0] == 'zap' && _pubkey.hasMatch(tag[1])) tag,
    ];
    final weights = [for (final tag in tags) _weightOf(tag)];
    final unweighted = weights.every((weight) => weight == null);
    return [
      for (final (i, tag) in tags.indexed)
        if (unweighted || (weights[i] ?? 0) > 0)
          ZapSplit(
            pubkey: tag[1],
            relay: tag.length > 2 ? RelayUrl.tryParse(tag[2]) : null,
            weight: weights[i] ?? 1,
          ),
    ];
  }

  /// [amountSats] shared between [splits] by weight, in whole sats that add up
  /// to [amountSats]. A split whose share rounds to 0 is left out.
  ///
  /// Throws an [ArgumentError] when [amountSats] is negative, or when a weight
  /// is not a positive number.
  static List<({ZapSplit split, int amountSats})> share(
    int amountSats,
    List<ZapSplit> splits,
  ) {
    if (amountSats < 0) {
      throw ArgumentError.value(
        amountSats,
        'amountSats',
        'must not be negative',
      );
    }
    if (splits.any((split) => !split.weight.isFinite || split.weight <= 0)) {
      throw ArgumentError.value(splits, 'splits', 'must have positive weights');
    }
    if (splits.isEmpty) return const [];

    // relative to the largest one, so that the sum of huge weights is finite
    final largest = splits.map((split) => split.weight).reduce(max);
    final cumulated = <double>[];
    var total = 0.0;
    for (final split in splits) {
      cumulated.add(total += split.weight / largest);
    }

    final shares = <({ZapSplit split, int amountSats})>[];
    var given = 0;
    for (final (i, split) in splits.indexed) {
      final upTo = (amountSats * (cumulated[i] / total)).round();
      if (upTo > given) shares.add((split: split, amountSats: upTo - given));
      given = upTo;
    }
    return shares;
  }

  static double? _weightOf(List<String> tag) {
    if (tag.length < 4) return null;
    final weight = double.tryParse(tag[3]);
    return weight == null || !weight.isFinite || weight < 0 ? null : weight;
  }

  @override
  String toString() =>
      'ZapSplit(pubkey: $pubkey, relay: $relay, weight: $weight)';
}
