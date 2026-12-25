import 'package:deskconn_mobile_app/providers/session_provider.dart';
import 'package:deskconn_mobile_app/providers/theme_provider.dart';
import 'package:deskconn_mobile_app/screens/settings_screen.dart';
import 'package:deskconn_mobile_app/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('tapping a theme applies it at once and keeps the picker open until OK', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final theme = ThemeProvider();
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider(create: (_) => SessionProvider()),
          ChangeNotifierProvider.value(value: theme),
        ],
        child: MaterialApp(theme: DeskconnTheme.light(), home: const SettingsScreen()),
      ),
    );
    await tester.pump();

    await tester.tap(find.text('Theme'));
    await tester.pumpAndSettle();
    expect(find.text('Choose Theme'), findsOneWidget);

    await tester.tap(find.text('Dark'));
    await tester.pumpAndSettle();

    expect(theme.mode, ThemeMode.dark);
    expect(find.text('Choose Theme'), findsOneWidget);
    final dark = tester.widget<RadioListTile<ThemeMode>>(find.widgetWithText(RadioListTile<ThemeMode>, 'Dark'));
    expect(tester.widget<RadioGroup<ThemeMode>>(find.byType(RadioGroup<ThemeMode>)).groupValue, dark.value);

    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(find.text('Choose Theme'), findsNothing);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('theme_mode'), 'dark');
  });
}
