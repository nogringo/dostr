/// Thrown by `Bunkers.connectWithBunkerUrl` and
/// `Bunkers.connectWithNostrConnect` when their `cancel` completes before a
/// remote signer accepted.
class BunkerConnectCancelledException implements Exception {
  const BunkerConnectCancelledException();

  @override
  String toString() =>
      'BunkerConnectCancelledException: The connection was cancelled';
}
