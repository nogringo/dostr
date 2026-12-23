import 'package:dostr_nip01/dostr_nip01.dart';

/// A NIP-57 zap request: a [Nip01Event] of kind [kZapRequestKind].
extension type ZapRequest._(Nip01Event _event) implements Nip01Event {
  static const kZapRequestKind = 9734;

  /// [event] as a zap request.
  ///
  /// Throws an [ArgumentError] when [event] is not of kind [kZapRequestKind].
  ZapRequest.nip01Event({required Nip01Event event})
    : _event = event.kind == kZapRequestKind
          ? event
          : throw ArgumentError.value(
              event.kind,
              'event.kind',
              'is not a zap request ($kZapRequestKind)',
            );

  ZapRequest({
    required String pubkey,
    required List<List<String>> tags,
    required String content,
    String? sig,
  }) : _event = Nip01Event(
         pubkey: pubkey,
         kind: kZapRequestKind,
         tags: tags,
         content: content,
         sig: sig,
       );
}
