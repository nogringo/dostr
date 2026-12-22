import 'dart:typed_data';

import 'cashu_keypair.dart';
import 'cashu_seed.dart';

/// Derives NUT-13 secrets and NUT-20 quote keys from a seed.
abstract class CashuKeyDerivation {
  /// [keysetId] must be the full id.
  Future<CashuSeedDeriveSecretResult> deriveSecret({
    required Uint8List seedBytes,
    required int counter,
    required String keysetId,
  });

  /// Deterministically derives the NUT-20 mint quote lock key from the seed.
  ///
  /// The key only depends on [counter] (not on a keyset id, because no keyset is
  /// chosen yet when a quote is created), so any wallet that owns the seed can
  /// re-derive the private key for a quote it created. The
  /// public key is sent to the mint as the quote `pubkey` lock when the quote
  /// is created.
  Future<CashuKeypair> deriveQuoteKey({
    required Uint8List seedBytes,
    required int counter,
  });
}
