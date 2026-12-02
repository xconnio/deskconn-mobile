import 'package:deskconn_mobile_app/core/wamp/core_client.dart' show ConnectionPath, Session;
import 'package:deskconn_mobile_app/core/wamp/desktop_connection_manager.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Made outside the fake clock, so its heartbeat timer is not one the test leaves pending.
  final manager = DesktopConnectionManager();

  testWidgets('a cached connection follows the path new calls take until its session ends', (tester) async {
    const realm = 'test.managed.path';
    // A closed path on a live session is a failed poll, not the end: polling goes on.
    final session = _Session([
      ConnectionPath.routed,
      ConnectionPath.direct,
      ConnectionPath.closed,
      ConnectionPath.direct,
    ]);
    final connection = DesktopConnection(session: session, isP2P: false, negotiatesDirect: true);
    manager.cacheConnection(realm, connection);
    addTearDown(() => manager.release(realm));
    final seen = <bool>[];
    void record() => seen.add(manager.directRealms.value.contains(realm));
    manager.directRealms.addListener(record);

    final following = manager.followDirectPath(realm, connection);
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(seconds: 2));
    }
    await following;
    manager.directRealms.removeListener(record);

    expect(seen, [true, false, true, false]);
    expect(connection.isP2P, isFalse);
  });

  group('direct support detection', () {
    test('a desktop without the procedure is recorded as unsupported', () {
      expect(DesktopConnectionManager.isDirectUnsupported('wamp.error.no_such_procedure'), isTrue);
    });

    test('an ordinary negotiation failure keeps retrying', () {
      expect(DesktopConnectionManager.isDirectUnsupported('timeout'), isFalse);
      expect(DesktopConnectionManager.isDirectUnsupported(null), isFalse);
    });
  });

  test('only a connection that asked for a direct path negotiates one', () {
    expect(DesktopConnection(session: _Session(const []), isP2P: false).negotiatesDirect, isFalse);
    expect(
      DesktopConnection(session: _Session(const []), isP2P: false, negotiatesDirect: true).negotiatesDirect,
      isTrue,
    );
  });
}

/// A session that reports [paths] in turn, and disconnects once they run out.
class _Session implements Session {
  _Session(List<ConnectionPath> paths) : _paths = [...paths];

  final List<ConnectionPath> _paths;

  @override
  bool isConnected() => _paths.isNotEmpty;

  @override
  Future<ConnectionPath> path() async => _paths.removeAt(0);

  @override
  Future<String?> directError() async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
