import 'package:dostr_core/dostr_core.dart' show RelayUrl;

/// The relays one attempt is sending a record to. Attempts at the same record
/// overlap as long as they share none.
class Sending {
  final Set<RelayUrl> relays;

  /// The pushes of `PublishQueue.republish` the attempt took, see
  /// `Attempt.pushes`.
  final Map<RelayUrl, int> pushes;

  /// Whether this is a try of relays the record cut off.
  final bool isProbe;

  /// Whether a call asked for one of [relays] again meanwhile.
  bool askedAgain = false;

  Sending(this.relays, {required this.pushes, required this.isProbe});
}
