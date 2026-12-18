import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:dostr_nip07/src/nip07_extension.dart';

/// Puts [extension] in `window.nostr`, as a browser extension does.
void installWindowNostr(Nip07Extension extension) {
  final nostr = JSObject()
    ..['getPublicKey'] = (() => _promise(extension.getPublicKey())).toJS
    ..['signEvent'] = ((JSAny? event) => _promise(
      extension.signEvent(
        jsonDecode(_stringify(event)) as Map<String, Object?>,
      ),
    )).toJS;
  if (extension.nip04 case final nip04?) nostr['nip04'] = _jsCipher(nip04);
  if (extension.nip44 case final nip44?) nostr['nip44'] = _jsCipher(nip44);
  globalContext['nostr'] = nostr;
}

void removeWindowNostr() => globalContext.delete('nostr'.toJS);

JSObject _jsCipher(Nip07Cipher cipher) => JSObject()
  ..['encrypt'] =
      ((JSString pubkey, JSString plaintext, JSString currentUser) => _promise(
        cipher.encrypt(pubkey.toDart, plaintext.toDart, currentUser.toDart),
      )).toJS
  ..['decrypt'] =
      ((JSString pubkey, JSString ciphertext, JSString currentUser) => _promise(
        cipher.decrypt(pubkey.toDart, ciphertext.toDart, currentUser.toDart),
      )).toJS;

/// Rejects with a JS `Error`, as an extension does.
JSPromise<JSAny?> _promise(Future<Object?> answer) => JSPromise(
  ((JSFunction resolve, JSFunction reject) {
    answer.then(
      (value) => resolve.callAsFunction(null, value.jsify()),
      onError: (Object error) => reject.callAsFunction(
        null,
        _JSError('$error'.replaceFirst('Exception: ', '')),
      ),
    );
  }).toJS,
);

@JS('Error')
extension type _JSError._(JSObject _) implements JSObject {
  external _JSError(String message);
}

// JSON keeps ints as ints, where dartify gives doubles on dart2wasm
@JS('JSON.stringify')
external String _stringify(JSAny? value);
