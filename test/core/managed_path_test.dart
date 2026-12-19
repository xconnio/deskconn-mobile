import 'dart:async';

import 'package:deskconn_mobile_app/core/app_foreground.dart';
import 'package:deskconn_mobile_app/core/wamp/core_client.dart' show ConnectionPath, Session;
import 'package:deskconn_mobile_app/core/wamp/desktop_connection_manager.dart';
import 'package:flutter/widgets.dart';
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

  testWidgets('the path is not polled while the app is in the background', (tester) async {
    const realm = 'test.managed.path.background';
    final session = _Session([ConnectionPath.routed, ConnectionPath.routed]);
    final connection = DesktopConnection(session: session, isP2P: false, negotiatesDirect: true);
    manager.cacheConnection(realm, connection);
    addTearDown(() => manager.release(realm));

    // A return to the screen renews the manager's wake-up inside this test's fake clock: the
    // manager was made outside it.
    AppForeground.instance.isForeground.value = false;
    AppForeground.instance.isForeground.value = true;
    final following = manager.followDirectPath(realm, connection);
    await tester.pump();
    expect(session.remaining, 1, reason: 'the first poll runs straight away');

    AppForeground.instance.isForeground.value = false;
    addTearDown(() => AppForeground.instance.isForeground.value = true);
    // Shorter than a background heartbeat, which would drop this session that can't answer one.
    await tester.pump(const Duration(seconds: 20));
    expect(session.remaining, 1, reason: 'no polls in the background');

    AppForeground.instance.isForeground.value = true;
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(session.remaining, 0, reason: 'polling resumes on returning to the screen');
    await following;
    // Moves the manager's heartbeat timer back out of this test's fake clock.
    await tester.runAsync(() async {
      AppForeground.instance.isForeground.value = false;
      AppForeground.instance.isForeground.value = true;
    });
  });

  testWidgets('a poll waiting in the background ends once its connection is released', (tester) async {
    const realm = 'test.managed.path.released';
    final session = _Session([ConnectionPath.direct, ConnectionPath.direct]);
    final connection = DesktopConnection(session: session, isP2P: false, negotiatesDirect: true);
    manager.cacheConnection(realm, connection);
    AppForeground.instance.isForeground.value = false;
    AppForeground.instance.isForeground.value = true;

    var ended = false;
    unawaited(manager.followDirectPath(realm, connection).then((_) => ended = true));
    await tester.pump();
    AppForeground.instance.isForeground.value = false;
    await tester.pump(const Duration(seconds: 3));
    expect(ended, isFalse, reason: 'waiting for the screen');

    await manager.release(realm);
    await tester.pump();
    expect(ended, isTrue, reason: 'the released connection stops its poll in the background');
    expect(manager.directRealms.value.contains(realm), isFalse);

    await tester.runAsync(() async {
      AppForeground.instance.isForeground.value = true;
    });
  });

  group('polling pace', () {
    test('the heartbeat slows down in the background', () {
      expect(DesktopConnectionManager.heartbeatInterval(foreground: true), const Duration(seconds: 8));
      expect(DesktopConnectionManager.heartbeatInterval(foreground: false), const Duration(seconds: 30));
    });

    test('the app counts as on screen while resumed or briefly inactive', () {
      expect(AppForeground.isOnScreen(AppLifecycleState.resumed), isTrue);
      expect(AppForeground.isOnScreen(AppLifecycleState.inactive), isTrue);
      expect(AppForeground.isOnScreen(AppLifecycleState.hidden), isFalse);
      expect(AppForeground.isOnScreen(AppLifecycleState.paused), isFalse);
      expect(AppForeground.isOnScreen(AppLifecycleState.detached), isFalse);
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

  int get remaining => _paths.length;

  @override
  bool isConnected() => _paths.isNotEmpty;

  @override
  Future<ConnectionPath> path() async => _paths.removeAt(0);

  @override
  Future<String?> directError() async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
