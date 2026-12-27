/// Thrown by `Bunkers.connectWithBunkerUrl` and
/// `Bunkers.connectWithNostrConnect` when their `cancel` completes before a
/// remote signer accepted, and by `Bunkers.createSigner` and
/// `Nip46Signer.connect` when it completes before the user's pubkey came.
class BunkerConnectCancelledException implements Exception {
  const BunkerConnectCancelledException();

  @override
  String toString() =>
      'BunkerConnectCancelledException: The connection was cancelled';
}
