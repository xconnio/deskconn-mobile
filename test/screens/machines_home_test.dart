import 'package:deskconn_mobile_app/core/wamp/desktop_connection_manager.dart';
import 'package:deskconn_mobile_app/core/wamp/machine_switcher.dart';
import 'package:deskconn_mobile_app/providers/session_provider.dart';
import 'package:deskconn_mobile_app/providers/theme_provider.dart';
import 'package:deskconn_mobile_app/screens/desktop_list_screen.dart';
import 'package:deskconn_mobile_app/screens/settings_screen.dart';
import 'package:deskconn_mobile_app/theme/app_theme.dart';
import 'package:deskconn_mobile_app/theme/colors.dart';
import 'package:deskconn_mobile_app/widgets/desktop_nav_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> pumpHome(WidgetTester tester, {List<Map<String, dynamic>> desktops = const [], ThemeData? theme}) async {
  SharedPreferences.setMockInitialValues({});
  final session = SessionProvider()..desktops = List.of(desktops);
  await tester.pumpWidget(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<SessionProvider>.value(value: session),
        ChangeNotifierProvider(create: (_) => ThemeProvider()),
      ],
      child: MaterialApp(theme: theme ?? DeskconnTheme.light(), home: const DesktopListScreen()),
    ),
  );
  await tester.pump();
}

void main() {
  // The app-wide connection manager starts a periodic timer when first created; create it outside
  // any one test so that timer isn't reported as left behind by the test that happened to go first.
  setUpAll(DesktopConnectionManager.new);

  testWidgets('the home screen is the machines tab, without a drawer', (tester) async {
    await pumpHome(tester);

    expect(find.descendant(of: find.byType(AppBar), matching: find.text('Machines')), findsOneWidget);
    expect(find.byType(Drawer), findsNothing);
    expect(tester.widget<Scaffold>(find.byType(Scaffold).first).drawer, isNull);
    expect(find.byIcon(Icons.menu), findsNothing);
  });

  testWidgets('with no machines it says so in the middle of the screen', (tester) async {
    await pumpHome(tester);

    expect(find.text('No desktop attached yet'), findsOneWidget);
    expect(find.text('Connected desktops will appear here'), findsOneWidget);
  });

  testWidgets('the home screen has the Machines, Apps and Settings tabs', (tester) async {
    await pumpHome(tester);

    expect(find.byType(DesktopNavBar), findsOneWidget);
    for (final tab in ['Apps', 'Settings']) {
      expect(find.descendant(of: find.byType(DesktopNavBar), matching: find.text(tab)), findsOneWidget);
    }
  });

  testWidgets('the Settings tab opens Settings inside the tabs, keeping the bar', (tester) async {
    await pumpHome(tester);
    expect(find.byType(SettingsScreen), findsNothing);

    await tester.tap(find.descendant(of: find.byType(DesktopNavBar), matching: find.text('Settings')));
    await tester.pumpAndSettle();

    expect(find.byType(SettingsScreen), findsOneWidget);
    final bar = tester.widget<DesktopNavBar>(find.byType(DesktopNavBar));
    expect(bar.settingsSelected, isTrue);
    expect(bar.machinesSelected, isFalse);
  });

  testWidgets('back from Settings returns to the machines', (tester) async {
    await pumpHome(tester);
    await tester.tap(find.descendant(of: find.byType(DesktopNavBar), matching: find.text('Settings')));
    await tester.pumpAndSettle();

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(find.byType(SettingsScreen), findsNothing);
    expect(tester.widget<DesktopNavBar>(find.byType(DesktopNavBar)).machinesSelected, isTrue);
  });

  for (final theme in [DeskconnTheme.light(), DeskconnTheme.dark()]) {
    testWidgets('the bar looks the same on every tab, ${theme.brightness.name}', (tester) async {
      Color barColor() =>
          (tester
                      .widget<DecoratedBox>(
                        find.descendant(of: find.byType(DesktopNavBar), matching: find.byType(DecoratedBox)).first,
                      )
                      .decoration
                  as BoxDecoration)
              .color!;

      await pumpHome(tester, theme: theme);
      final onMachines = barColor();
      await tester.tap(find.descendant(of: find.byType(DesktopNavBar), matching: find.text('Settings')));
      await tester.pumpAndSettle();

      expect(barColor(), onMachines);
      expect(onMachines, DeskconnPalette.of(tester.element(find.byType(DesktopNavBar))).surface);
    });
  }

  testWidgets('a tab shows its selection once, with the pill and no ripple', (tester) async {
    await pumpHome(tester);

    final items = tester.widgetList<InkWell>(
      find.descendant(of: find.byType(DesktopNavBar), matching: find.byType(InkWell)),
    );
    expect(items, hasLength(3));
    for (final item in items) {
      expect(item.splashFactory, NoSplash.splashFactory);
      expect(item.highlightColor, Colors.transparent);
    }
  });

  testWidgets('the Apps tab asks for a machine first, since none is open', (tester) async {
    await pumpHome(tester);

    await tester.tap(find.descendant(of: find.byType(DesktopNavBar), matching: find.text('Apps')));
    await tester.pump();

    expect(find.text('Open a machine to see its apps'), findsOneWidget);

    // The message must not cover the tabs: it ends above the top of the bar.
    await tester.pump(const Duration(milliseconds: 500));
    final message = tester.getRect(find.descendant(of: find.byType(SnackBar), matching: find.byType(Material)).first);
    final tabs = tester.getRect(find.byType(DesktopNavBar));
    expect(message.bottom, lessThanOrEqualTo(tabs.top));
  });

  testWidgets('the home screen is the same MachinesTab a desktop opens', (tester) async {
    await pumpHome(tester);

    expect(find.byType(MachinesTab), findsOneWidget);
    expect(tester.widget<MachinesTab>(find.byType(MachinesTab)).home, isTrue);
  });

  testWidgets('MachinesTab hands each tab to the place that shows it', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final taps = <String>[];
    await tester.pumpWidget(
      MultiProvider(
        providers: [ChangeNotifierProvider(create: (_) => SessionProvider())],
        child: MaterialApp(
          theme: DeskconnTheme.light(),
          home: Scaffold(
            body: MachinesTab(
              blurBackground: true,
              animation: const AlwaysStoppedAnimation(1),
              onMachines: () => taps.add('machines'),
              onApps: () => taps.add('apps'),
              onSettings: () => taps.add('settings'),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    for (final tab in ['Machines', 'Apps', 'Settings']) {
      await tester.tap(find.descendant(of: find.byType(DesktopNavBar), matching: find.text(tab)));
    }
    expect(taps, ['machines', 'apps', 'settings']);
  });
}
