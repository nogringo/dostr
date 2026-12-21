import 'package:dostr_core/dostr_core.dart' show RelayUrl;

/// The relays one attempt is sending a record to. Attempts at the same record
/// overlap as long as they share none.
class Sending {
  final Set<RelayUrl> relays;

  /// The push of `PublishQueue.republish` the attempt took, see
  /// `Attempt.push`.
  final int? push;

  /// Whether a call asked for one of [relays] again meanwhile.
  bool askedAgain = false;

  Sending(this.relays, {required this.push});
}
