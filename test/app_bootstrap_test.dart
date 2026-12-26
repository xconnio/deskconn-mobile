import 'dart:async';

import 'package:deskconn_mobile_app/main.dart';
import 'package:deskconn_mobile_app/providers/session_provider.dart';
import 'package:deskconn_mobile_app/screens/sign_in_screen.dart';
import 'package:deskconn_mobile_app/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SlowSession extends SessionProvider {
  final ready = Completer<void>();

  @override
  Future<void> initialize() => ready.future;
}

void main() {
  testWidgets('startup waits for session restoration beyond a single RPC timeout', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/connectivity_status'),
      (_) async => null,
    );
    final session = _SlowSession();
    addTearDown(session.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<SessionProvider>.value(
        value: session,
        child: MaterialApp(theme: DeskconnTheme.light(), home: const AppBootstrap()),
      ),
    );

    await tester.pump(const Duration(seconds: 11));
    await tester.pump();
    expect(find.byType(SignInScreen), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    session.ready.complete();
    await tester.pump();
    await tester.pump();
    expect(find.byType(SignInScreen), findsOneWidget);
  });
}
