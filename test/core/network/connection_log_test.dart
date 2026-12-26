import 'package:deskconn_mobile_app/core/network/connection_log.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xconn/xconn.dart';

void main() {
  test('connection diagnostics preserve failures without logging RPC payloads', () async {
    final messages = <String>[];
    final previous = debugPrint;
    addTearDown(() => debugPrint = previous);
    debugPrint = (message, {wrapWidth}) => messages.add(message!);

    final error = ApplicationError('wamp.error.failed', args: ['private data'], kwargs: {'key': 'secret'});
    await expectLater(traceConnection('account.get', () async => throw error), throwsA(same(error)));

    expect(messages.first, contains('account.get started'));
    expect(messages.last, matches(r'account.get failed in \d+ ms \(wamp.error.failed\)'));
    expect(messages.join(), isNot(contains('private data')));
    expect(messages.join(), isNot(contains('secret')));
  });
}
