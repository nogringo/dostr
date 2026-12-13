import 'package:dostr_core/dostr_core.dart';

import 'replaceable.dart';

const _deletionKind = 5;
const _giftWrapKind = 1059;

/// The event ids and addresses the NIP-09 deletion request [event] names,
/// none for any other kind.
List<String> deletionTargets(Nip01Event event) => event.kind != _deletionKind
    ? const []
    : [...event.getTags('e'), ...event.getTags('a')];

/// What a deletion request can name to delete [event]: its id, and its
/// address when it is replaceable or addressable.
List<String> deletableAs(Nip01Event event) => [
  event.id,
  ?replaceableAddress(event),
];

/// Whether relays that honor the deletion request [deletion] delete [target]
/// (NIP-09): an event it names by id, signed by the same key or, for a gift
/// wrap, addressed to that key by its `p` tag (NIP-59), or a version of an
/// address it names, by the same key and not newer than the request. A
/// deletion request never deletes another one.
bool deletes(Nip01Event deletion, Nip01Event target) {
  if (deletion.kind != _deletionKind || target.kind == _deletionKind) {
    return false;
  }
  final deletableBySigner =
      target.pubkey == deletion.pubkey ||
      (target.kind == _giftWrapKind && target.pTags.contains(deletion.pubkey));
  if (deletableBySigner && deletion.getTags('e').contains(target.id)) {
    return true;
  }
  final address = replaceableAddress(target);
  return address != null &&
      target.pubkey == deletion.pubkey &&
      target.createdAt <= deletion.createdAt &&
      deletion.getTags('a').contains(address);
}
