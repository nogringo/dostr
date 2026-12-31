import 'package:dostr_core/dostr_core.dart' show RelayUrl;

import 'backoff.dart';

/// When a queue tries again the relays it cut off, every [interval].
///
/// A relay cut off for staying unreachable is tried on one of the records
/// that cut it off, since its answer reopens them all. The relays a record
/// cut off for asking an identity are tried on that record, since the
/// identity depends on its event and account.
class CutOffProbes {
  final Duration interval;
  final Map<RelayUrl, int> _relayAt = {};
  final Map<String, int> _recordAt = {};

  /// The relays being tried on each record.
  final Map<String, List<RelayUrl>> _tries = {};

  CutOffProbes(this.interval);

  /// Whether [relay], cut off as unreachable, is due for a try at [now]: not
  /// being tried, and not found silent less than [interval] ago.
  bool relayDue(RelayUrl relay, int now) =>
      !_tries.values.any((relays) => relays.contains(relay)) &&
      waitOver(_relayAt[relay] ?? now, now, interval);

  /// Whether relays are being tried on the record at [key].
  bool trying(String key) => _tries.containsKey(key);

  /// Runs [probe], a try of [relays] on the record at [key]. Neither they nor
  /// the record are due again meanwhile.
  Future<void> run(
    String key,
    List<RelayUrl> relays,
    Future<void> Function() probe,
  ) async {
    _tries[key] = relays;
    try {
      await probe();
    } finally {
      _tries.remove(key);
    }
  }

  /// [relay] stayed silent when tried at [at].
  void relaySilent(RelayUrl relay, int at) =>
      _relayAt[relay] = at + interval.inMilliseconds;

  /// [relay] answered, or got a fresh start: due as soon as it is cut off.
  void forgetRelay(RelayUrl relay) => _relayAt.remove(relay);

  /// Every relay cut off as unreachable is due, as when the device comes back
  /// online.
  void forgetRelays() => _relayAt.clear();

  /// Whether the relays the record at [key], last attempted at
  /// [lastAttemptAt], cut off for asking an identity are due at [now]:
  /// [interval] after its last attempt, then after each try. Marks them
  /// tried when they are.
  bool takeRecord(String key, int? lastAttemptAt, int now) {
    if (trying(key)) return false;
    final at = _recordAt[key] ??=
        (lastAttemptAt ?? now) + interval.inMilliseconds;
    if (!waitOver(at, now, interval)) return false;
    _recordAt[key] = now + interval.inMilliseconds;
    return true;
  }

  /// The record at [key] got a fresh start.
  void forgetRecord(String key) => _recordAt.remove(key);

  /// Forgets the relays and records no longer cut off.
  void retain(Iterable<RelayUrl> relays, Iterable<String> keys) {
    final relaySet = relays.toSet();
    final keySet = keys.toSet();
    _relayAt.removeWhere((relay, _) => !relaySet.contains(relay));
    _recordAt.removeWhere((key, _) => !keySet.contains(key));
  }
}
