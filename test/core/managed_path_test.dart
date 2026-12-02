import 'package:deskconn_mobile_app/core/wamp/core_client.dart' show ConnectionPath, Session;
import 'package:deskconn_mobile_app/core/wamp/desktop_connection_manager.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('following the managed direct path', () {
    test('a routed path keeps new calls on the hub and keeps polling', () {
      final next = DesktopConnectionManager.nextDirectState(path: ConnectionPath.routed, wasDirect: false);
      expect(next.direct, isFalse);
      expect(next.stop, isFalse);
    });

    test('a direct path switches new calls to WebRTC', () {
      final next = DesktopConnectionManager.nextDirectState(path: ConnectionPath.direct, wasDirect: false);
      expect(next.direct, isTrue);
      expect(next.stop, isFalse);
    });

    test('a dropped direct path falls back to the hub without stopping', () {
      final next = DesktopConnectionManager.nextDirectState(path: ConnectionPath.routed, wasDirect: true);
      expect(next.direct, isFalse);
      expect(next.stop, isFalse);
    });

    test('a closed path ends the negotiation task', () {
      final next = DesktopConnectionManager.nextDirectState(path: ConnectionPath.closed, wasDirect: true);
      expect(next.direct, isFalse);
      expect(next.stop, isTrue);
    });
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

  group('connection state', () {
    test('P2P can be updated as the path changes', () {
      final connection = DesktopConnection(session: _Session(), isP2P: false);
      expect(connection.isP2P, isFalse);
      connection.isP2P = true;
      expect(connection.isP2P, isTrue);
      connection.isP2P = false;
      expect(connection.isP2P, isFalse);
    });
  });
}

class _Session implements Session {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
