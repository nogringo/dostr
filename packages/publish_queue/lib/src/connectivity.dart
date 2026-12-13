/// What a queue knows of the network: the latest value of its online signal,
/// and when a relay last answered.
class Connectivity {
  /// The latest value of the online signal, null until it emits.
  bool? signal;

  int? _lastAnswerAt;

  /// Whether the signal says the device is offline.
  bool get knownOffline => signal == false;

  /// Records that a relay answered an attempt that ended at [at].
  void answered(int at) => _lastAnswerAt = at;

  /// How an attempt that started at [startedAt], while the signal was
  /// [startedOnline], and ends now ran. Online when a relay answered
  /// meanwhile, or the signal said so at both ends. Offline when not online
  /// and the signal said so at either end. Neither when nothing tells.
  ({bool online, bool offline}) during({
    required int startedAt,
    required bool? startedOnline,
  }) {
    final online =
        (_lastAnswerAt ?? -1) >= startedAt ||
        (startedOnline == true && signal == true);
    return (
      online: online,
      offline: !online && (startedOnline == false || signal == false),
    );
  }
}
