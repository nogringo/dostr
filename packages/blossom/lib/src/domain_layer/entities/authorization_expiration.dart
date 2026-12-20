import 'package:dostr_nip01/dostr_nip01.dart';

/// leeway for a server whose clock runs ahead of ours
const _expiryMargin = Duration(seconds: 30);

/// whether [event]'s NIP-40 `expiration` passed, or is about to [BUD-11]
bool authorizationExpired(Nip01Event event) {
  final expiration = int.tryParse(event.getFirstTag('expiration') ?? '');
  if (expiration == null) return false;
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  return expiration <= now + _expiryMargin.inSeconds;
}
