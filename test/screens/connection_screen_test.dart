import 'package:deskconn_mobile_app/core/wamp/cloud_connection_manager.dart';
import 'package:deskconn_mobile_app/core/wamp/cloud_protocol.dart';
import 'package:deskconn_mobile_app/core/wamp/core_client.dart' show Session;
import 'package:deskconn_mobile_app/core/wamp/desktop_connection_manager.dart';
import 'package:deskconn_mobile_app/providers/session_provider.dart';
import 'package:deskconn_mobile_app/providers/theme_provider.dart';
import 'package:deskconn_mobile_app/screens/connection_screen.dart';
import 'package:deskconn_mobile_app/screens/sign_in_screen.dart';
import 'package:deskconn_mobile_app/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _FakeSessionProvider extends SessionProvider {
  final chosen = <CloudProtocol>[];
  int retries = 0;

  @override
  Future<void> retryCloud() async => retries++;

  @override
  Future<void> setCloudProtocol(CloudProtocol protocol) async => chosen.add(protocol);
}

Future<_FakeSessionProvider> _pump(WidgetTester tester, Widget screen) async {
  tester.view.physicalSize = const Size(800, 2000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final provider = _FakeSessionProvider();
  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<SessionProvider>.value(value: provider),
        ChangeNotifierProvider(create: (_) => ThemeProvider()),
      ],
      child: MaterialApp(theme: DeskconnTheme.light(), home: screen),
    ),
  );
  await tester.pumpAndSettle();
  return provider;
}

void main() {
  setUpAll(DesktopConnectionManager.new);
  tearDown(() {
    CloudConnectionManager().protocol = CloudProtocol.automatic;
    DesktopConnectionManager().activeRealms.value = const {};
  });

  testWidgets('a protocol that fails offers the way back to Automatic', (tester) async {
    final provider = await _pump(tester, const ConnectionScreen());
    expect(find.text('Switch to Automatic'), findsNothing);

    await tester.tap(find.text('QUIC (UDP)'));
    await tester.pumpAndSettle();
    expect(find.text('Could not connect'), findsOneWidget);

    await tester.tap(find.text('Switch to Automatic'));
    await tester.pumpAndSettle();
    expect(provider.chosen, [CloudProtocol.quic, CloudProtocol.automatic]);
  });

  testWidgets('when Automatic fails, it can be tried again', (tester) async {
    final provider = await _pump(tester, const ConnectionScreen());
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(provider.retries, 1);
    expect(provider.chosen, isEmpty);
  });

  testWidgets('losing the cloud session updates the status', (tester) async {
    final provider = await _pump(tester, const ConnectionScreen());
    final session = _LiveSession();
    provider.session = session;
    provider.updateAccount({});
    await tester.pump();
    expect(find.text('Connected over QUIC'), findsOneWidget);

    session.drop();
    await tester.pump();
    expect(find.text('Could not connect'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
  });

  testWidgets('with machines only reconnecting, changing the protocol does not ask', (tester) async {
    DesktopConnectionManager().activeRealms.value = const {'realm'};
    final provider = await _pump(tester, const ConnectionScreen());

    await tester.tap(find.text('TCP (Yamux)'));
    await tester.pumpAndSettle();
    expect(find.text('Change protocol?'), findsNothing);
    expect(provider.chosen, [CloudProtocol.tcp]);
  });

  testWidgets('with a machine open, changing the protocol asks first', (tester) async {
    DesktopConnectionManager().cacheConnection('realm', DesktopConnection(session: _LiveSession(), isP2P: false));
    addTearDown(() => DesktopConnectionManager().release('realm'));
    final provider = await _pump(tester, const ConnectionScreen());

    await tester.tap(find.text('TCP (Yamux)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(provider.chosen, isEmpty);

    await tester.tap(find.text('TCP (Yamux)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Change'));
    await tester.pumpAndSettle();
    expect(provider.chosen, [CloudProtocol.tcp]);
  });

  testWidgets('sign-in can undo a chosen protocol', (tester) async {
    CloudConnectionManager().protocol = CloudProtocol.quic;
    final provider = await _pump(tester, const SignInScreen());

    await tester.tap(find.text('Using QUIC (UDP) only. Switch to Automatic'));
    await tester.pumpAndSettle();
    expect(provider.chosen, [CloudProtocol.automatic]);
  });
}

class _LiveSession implements Session {
  bool _connected = true;
  void Function()? _onDisconnect;

  void drop() {
    _connected = false;
    _onDisconnect?.call();
  }

  @override
  bool isConnected() => _connected;

  @override
  String? get transport => 'quic';

  @override
  void onDisconnect(void Function() callback) => _onDisconnect = callback;

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
