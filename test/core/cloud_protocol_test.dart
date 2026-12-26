import 'dart:async';

import 'package:deskconn_mobile_app/core/wamp/cloud_protocol.dart';
import 'package:deskconn_mobile_app/core/wamp/core_client.dart' show Session;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xconn/xconn.dart' as core;

void main() {
  test('a protocol replaces the scheme and always gives a port', () {
    const url = 'xconn://api.deskconn.com';
    expect(CloudProtocol.automatic.apply(url), url);
    expect(CloudProtocol.quic.apply(url), 'quic://api.deskconn.com:443');
    expect(CloudProtocol.tcp.apply(url), 'yamuxs://api.deskconn.com:443');
    expect(CloudProtocol.tcp.apply('xconn://staging:8443'), 'yamuxs://staging:8443');
    expect(CloudProtocol.tcp.apply('10.0.0.1:8081'), 'yamuxs://10.0.0.1:8081');
    expect(CloudProtocol.quic.apply('staging.example.com:8081'), 'quic://staging.example.com:8081');
  });

  test('a session waiting for its close is not connected, so nothing reuses it', () {
    final session = Session(_HangingSession());
    expect(session.isConnected(), isTrue);
    unawaited(session.close());
    expect(session.isConnected(), isFalse);
  });

  test('the saved protocol is restored, and an unknown one means Automatic', () async {
    SharedPreferences.setMockInitialValues({});
    expect(await CloudProtocol.loadSaved(), CloudProtocol.automatic);
    await CloudProtocol.tcp.save();
    expect(await CloudProtocol.loadSaved(), CloudProtocol.tcp);

    SharedPreferences.setMockInitialValues({'cloud_protocol': 'gone'});
    expect(await CloudProtocol.loadSaved(), CloudProtocol.automatic);
  });
}

class _HangingSession implements core.Session {
  @override
  bool get isConnected => true;

  @override
  Future<void> close() => Completer<void>().future;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
