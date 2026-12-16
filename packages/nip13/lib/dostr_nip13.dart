/// NIP-13 proof of work: mine, measure and validate event id difficulty.
///
/// ```dart
/// final mined = await Nip13.mineEvent(event, 16);
/// Nip13.meetsMinimum(mined, 16); // true
/// ```
library;

export 'src/mining_exception.dart';
export 'src/nip13.dart';
