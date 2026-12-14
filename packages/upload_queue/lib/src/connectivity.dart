/// What a queue knows of the network: the latest value of its online signal,
/// and how many attempts a server answered.
class Connectivity {
  /// The latest value of the online signal, null until it emits.
  bool? signal;

  /// Counted rather than timed, so that a clock set back does not make an
  /// old answer look recent.
  int _answers = 0;

  /// Whether the signal says the device is offline.
  bool get knownOffline => signal == false;

  /// The attempts a server answered so far.
  int get answers => _answers;

  /// Records that a server answered an attempt.
  void answered() => _answers++;

  /// How an attempt that started when [answers] was [answersBefore], while
  /// the signal was [startedOnline], and ends now ran. Online when a server
  /// answered meanwhile, or the signal said so at both ends. Offline when not
  /// online and the signal said so at either end. Neither when nothing tells.
  ({bool online, bool offline}) during({
    required int answersBefore,
    required bool? startedOnline,
  }) {
    final online =
        _answers > answersBefore || (startedOnline == true && signal == true);
    return (
      online: online,
      offline: !online && (startedOnline == false || signal == false),
    );
  }
}
