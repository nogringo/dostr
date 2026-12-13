import 'package:dostr_core/dostr_core.dart';

/// NIP-01 address shared by every version of a replaceable or addressable
/// [event], or `null` for any other kind.
String? replaceableAddress(Nip01Event event) {
  final kind = event.kind;
  if (!EventKindClassification.isReplaceableKind(kind)) return null;
  final dTag = EventKindClassification.isAddressableKind(kind)
      ? event.dTag ?? ''
      : '';
  return '$kind:${event.pubkey}:$dTag';
}

/// What tells two versions of an address apart.
typedef EventVersion = ({int createdAt, String id});

EventVersion versionOf(Nip01Event event) =>
    (createdAt: event.createdAt, id: event.id);

/// Whether relays keep [a] over [b], two versions sharing an address: the
/// latest `created_at` wins, then the lowest id (NIP-01).
bool replaces(EventVersion a, EventVersion b) => a.createdAt != b.createdAt
    ? a.createdAt > b.createdAt
    : a.id.compareTo(b.id) < 0;
