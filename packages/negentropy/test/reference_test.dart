import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dostr_negentropy/dostr_negentropy.dart';
import 'package:test/test.dart';

import 'reference_transcripts.dart';

String _digest(Uint8List message) =>
    NegentropyEncoder.bytesToHex(sha256.convert(message).bytes.sublist(0, 8));

Set<String> _ids(List<NegentropyItem> items) => {
  for (final item in items) NegentropyEncoder.bytesToHex(item.id),
};

void main() {
  group('exchanges the messages of the reference implementation', () {
    for (final transcript in referenceTranscripts) {
      test(transcript.name, () {
        final mine = <NegentropyItem>[];
        final theirs = <NegentropyItem>[];
        for (var i = 0; i < transcript.count; i++) {
          final item = NegentropyItem(
            timestamp: 1700000000 + i * 7919 % transcript.spread,
            id: Uint8List.fromList(
              sha256.convert(utf8.encode('${transcript.name}-$i')).bytes,
            ),
          );
          final dropMine = transcript.dropMine;
          final dropTheirs = transcript.dropTheirs;
          if (dropMine == 0 || i % dropMine != 0) mine.add(item);
          if (dropTheirs == 0 || i % dropTheirs != 0) theirs.add(item);
        }

        final messages = <String>[];
        final needIds = <String>{};
        final haveIds = <String>{};
        var message = NegentropyEncoder.createInitialMessage(mine);
        while (messages.length < transcript.messages.length) {
          messages.add(_digest(message));
          final answer = NegentropyEncoder.respond(message, theirs);
          messages.add(_digest(answer));
          final result = NegentropyEncoder.reconcile(answer, mine);
          needIds.addAll(result.needIds);
          haveIds.addAll(result.haveIds);
          message = result.response;
        }

        expect(messages, transcript.messages);
        expect(message, [NegentropyEncoder.protocolVersion], reason: 'done');
        expect(needIds, _ids(theirs).difference(_ids(mine)));
        expect(haveIds, _ids(mine).difference(_ids(theirs)));
      });
    }
  });
}
