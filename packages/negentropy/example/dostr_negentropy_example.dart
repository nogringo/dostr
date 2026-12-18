import 'package:dostr_negentropy/dostr_negentropy.dart';

void main() {
  final shared = NegentropyItem.fromHex(
    timestamp: 1700000000,
    idHex: 'aa' * 32,
  );
  final mine = prepareNegentropyItems([
    shared,
    NegentropyItem.fromHex(timestamp: 1700000001, idHex: 'bb' * 32),
  ]);
  final theirs = prepareNegentropyItems([
    shared,
    NegentropyItem.fromHex(timestamp: 1700000002, idHex: 'cc' * 32),
  ]);

  var message = NegentropyEncoder.createInitialMessage(mine);
  // a message of the version byte alone ends the reconciliation
  while (message.length > 1) {
    final answer = NegentropyEncoder.respond(message, theirs);
    final result = NegentropyEncoder.reconcile(answer, mine);
    print('need ${result.needIds}, have ${result.haveIds}');
    message = result.response;
  }
}
