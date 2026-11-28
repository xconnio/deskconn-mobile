import 'dart:async';

import 'package:deskconn_mobile_app/core/terminal/terminal_background_service.dart';
import 'package:deskconn_mobile_app/core/wamp/core_client.dart' show ApplicationError, Result, Session;
import 'package:deskconn_mobile_app/core/wamp/desktop_connection_manager.dart';
import 'package:deskconn_mobile_app/screens/resource_monitor_screen.dart';
import 'package:deskconn_mobile_app/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// A desktop that has not answered yet.
class _SlowSession implements Session {
  final pending = <Completer<Result>>[];

  @override
  Future<Result> call(String uri, {List<dynamic>? args, Map<String, dynamic>? kwargs, Map<String, dynamic>? options}) {
    final reply = Completer<Result>();
    pending.add(reply);
    return reply.future;
  }

  @override
  bool isConnected() => true;

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  const realm = 'resource-monitor-loading';
  late _SlowSession session;

  setUpAll(() {
    session = _SlowSession();
    DesktopConnectionManager().cacheConnection(
      realm,
      DesktopConnection(session: session, isP2P: false)..isAgentOnline = true,
    );
  });

  testWidgets('shows loading, not "none found", before the desktop answers', (tester) async {
    final config = DesktopSessionLaunchConfig(
      sessionKey: realm,
      desktopName: 'office-pc',
      realm: realm,
      authId: 'phone',
      privateKey: 'key',
      webRtcEnabled: false,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: DeskconnTheme.light(),
        home: Scaffold(body: ResourceMonitorView(config: config)),
      ),
    );
    await tester.pump();

    expect(find.text('No apps found.'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await tester.tap(find.text('Processes'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('No processes found.'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await tester.tap(find.text('Memory'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('No data.'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    for (final reply in session.pending) {
      reply.completeError(ApplicationError('wamp.error.canceled'));
    }
    await tester.pump(const Duration(minutes: 1));
  });
}
