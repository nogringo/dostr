import 'package:dostr_negentropy/dostr_negentropy.dart';

void main() {
  final shared = NegentropyItem.fromHex(
    timestamp: 1700000000,
    idHex: 'aa' * 32,
  );
  final initiator = Negentropy([
    shared,
    NegentropyItem.fromHex(timestamp: 1700000001, idHex: 'bb' * 32),
  ]);
  final responder = Negentropy([
    shared,
    NegentropyItem.fromHex(timestamp: 1700000002, idHex: 'cc' * 32),
  ]);

  var message = initiator.initiate();
  // no response is left once both sides agree
  while (true) {
    final answer = responder.respond(message);
    final result = initiator.reconcile(answer);
    print('need ${result.needIds}, have ${result.haveIds}');
    final response = result.response;
    if (response == null) break;
    message = response;
  }
}
