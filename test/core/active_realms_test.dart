import 'package:deskconn_mobile_app/core/wamp/core_client.dart' show Session;
import 'package:deskconn_mobile_app/core/wamp/desktop_connection_manager.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final manager = DesktopConnectionManager();

  test('a realm is active from its connection until it is released', () async {
    const realm = 'test.active.realm';
    expect(manager.activeRealms.value, isNot(contains(realm)));

    manager.cacheConnection(realm, DesktopConnection(session: _Session(), isP2P: false));
    expect(manager.activeRealms.value, contains(realm));

    await manager.release(realm);
    expect(manager.activeRealms.value, isNot(contains(realm)));
  });

  test('disconnecting all closes every session and reports each as a user disconnect', () async {
    const realms = {'test.disconnect.a', 'test.disconnect.b'};
    for (final realm in realms) {
      manager.cacheConnection(realm, DesktopConnection(session: _Session(), isP2P: false));
    }
    final reported = <String>[];
    final sub = manager.userDisconnects.listen(reported.add);

    await manager.disconnectAll();
    await Future<void>.delayed(Duration.zero);
    await sub.cancel();

    expect(manager.activeRealms.value, isEmpty);
    expect(reported.toSet(), realms);
  });

  test('a protocol change drops the sessions of the old protocol and reports it', () async {
    const realm = 'test.protocol.change';
    manager.cacheConnection(realm, DesktopConnection(session: _Session(), isP2P: false));
    final dropped = manager.disconnects.first;

    await manager.reconnectAll();

    expect(await dropped, realm);
    expect(manager.peek(realm), isNull);
  });
}

class _Session implements Session {
  @override
  bool isConnected() => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
