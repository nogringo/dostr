import 'dart:async';

import 'package:dostr_core/dostr_core.dart';
import 'package:dostr_publish_queue/dostr_publish_queue.dart';

/// Test double for [PublishFn]. Records every call, one per relay, and lets a
/// test dictate each relay's answer, throw, or park an attempt mid-flight.
class FakePublisher {
  /// What each relay answers. A relay without one is left out of the result,
  /// as one that did not answer.
  final Map<String, RelayPublishOutcome> responders = {};

  final List<({Nip01Event event, List<RelayUrl> relays, String? account})>
  calls = [];

  /// Thrown by every call until cleared.
  Object? error;

  /// When set, every call parks on this gate instead of answering, letting a
  /// test drive an attempt that is mid-flight.
  Completer<Map<RelayUrl, RelayPublishOutcome>>? gate;

  /// The relays that only answer once their completer does.
  final Map<String, Completer<void>> slow = {};

  /// The ids of the events sent to [relay], in order.
  List<String> sentTo(String relay) => [
    for (final call in calls)
      if (call.relays.contains(relay)) call.event.id,
  ];

  /// The relays of [calls], in order.
  List<RelayUrl> get relaysCalled => [for (final call in calls) ...call.relays];

  PublishFn get fn => (event, relays, {account}) async {
    calls.add((event: event, relays: List.of(relays), account: account));
    if (error != null) throw error!;
    if (gate != null) return gate!.future;
    for (final relay in relays) {
      await slow[relay]?.future;
    }
    return {for (final relay in relays) relay: ?responders[relay]};
  };

  void ack(String relay) => ackAll([relay]);

  void ackAll(List<String> relays) {
    for (final relay in relays) {
      responders[relay] = const RelayPublishOutcome.accepted();
    }
  }

  void fail(
    String relay, {
    RelayFailureKind kind = RelayFailureKind.unreachable,
    String detail = 'connection refused',
  }) {
    responders[relay] = RelayPublishOutcome.failed(RelayFailure(kind, detail));
  }

  void refuse(String relay, {required String message}) {
    responders[relay] = RelayPublishOutcome.refused(message);
  }

  void timeOut(String relay) {
    responders[relay] = const RelayPublishOutcome.timedOut();
  }
}
