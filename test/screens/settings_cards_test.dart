import 'package:deskconn_mobile_app/providers/session_provider.dart';
import 'package:deskconn_mobile_app/providers/theme_provider.dart';
import 'package:deskconn_mobile_app/screens/settings_screen.dart';
import 'package:deskconn_mobile_app/theme/app_theme.dart';
import 'package:deskconn_mobile_app/widgets/app_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('Settings groups its tiles in AppCards, with Logout in a card of its own', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider(create: (_) => SessionProvider()),
          ChangeNotifierProvider(create: (_) => ThemeProvider()),
        ],
        child: MaterialApp(theme: DeskconnTheme.light(), home: const SettingsScreen()),
      ),
    );
    await tester.pump();

    final cards = find.byType(AppCard);
    expect(cards, findsNWidgets(2));
    // Tests run as Android, which has the setting to stay connected in the background.
    for (final title in ['Account', 'Theme', 'Stay connected in the background']) {
      expect(find.descendant(of: cards.first, matching: find.text(title)), findsOneWidget);
    }
    expect(find.descendant(of: cards.last, matching: find.text('Logout')), findsOneWidget);
    expect(find.descendant(of: cards.first, matching: find.byType(AppCardDivider)), findsNWidgets(2));
  });
}
