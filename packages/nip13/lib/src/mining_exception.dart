/// What `Nip13.mineEvent` throws when it stops without a mined event.
sealed class MiningException implements Exception {
  const MiningException();
}

/// Thrown when the `cancel` of `Nip13.mineEvent` completes before a nonce
/// meets the target.
final class MiningCancelledException extends MiningException {
  const MiningCancelledException();

  @override
  String toString() => 'MiningCancelledException: mining was cancelled';
}

/// Thrown when `Nip13.mineEvent` tried [maxIterations] nonces and none gave an
/// id of [targetDifficulty].
final class MiningLimitReachedException extends MiningException {
  final int targetDifficulty;
  final int maxIterations;

  const MiningLimitReachedException(this.targetDifficulty, this.maxIterations);

  @override
  String toString() =>
      'MiningLimitReachedException: no id of difficulty $targetDifficulty '
      'in $maxIterations tries';
}
