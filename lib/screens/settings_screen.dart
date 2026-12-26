import 'package:deskconn_mobile_app/core/responsive.dart';
import 'package:deskconn_mobile_app/providers/session_provider.dart';
import 'package:deskconn_mobile_app/providers/theme_provider.dart';
import 'package:deskconn_mobile_app/screens/account_screen.dart';
import 'package:deskconn_mobile_app/screens/connection_screen.dart';
import 'package:deskconn_mobile_app/screens/sign_in_screen.dart';
import 'package:deskconn_mobile_app/theme/spacing.dart';
import 'package:deskconn_mobile_app/widgets/app_card.dart';
import 'package:deskconn_mobile_app/widgets/app_shell.dart';
import 'package:deskconn_mobile_app/widgets/settings_tile.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String prefKeyDockAutoHide = 'dock_auto_hide';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  bool _dockAutoHide = false;

  @override
  void initState() {
    super.initState();
    _loadPrefs();
  }

  Future<void> _loadPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _dockAutoHide = prefs.getBool(prefKeyDockAutoHide) ?? false;
    });
  }

  Future<void> _setDockAutoHide(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(prefKeyDockAutoHide, value);
    if (!mounted) return;
    setState(() => _dockAutoHide = value);
  }

  Future<void> _chooseTheme(BuildContext context) async {
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final theme = dialogContext.watch<ThemeProvider>();
        return SimpleDialog(
          title: const Text('Choose Theme'),
          children: [
            RadioGroup<ThemeMode>(
              groupValue: theme.mode,
              onChanged: (value) {
                if (value != null) theme.setTheme(value);
              },
              child: const Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  RadioListTile<ThemeMode>(title: Text('System Default'), value: ThemeMode.system),
                  RadioListTile<ThemeMode>(title: Text('Light'), value: ThemeMode.light),
                  RadioListTile<ThemeMode>(title: Text('Dark'), value: ThemeMode.dark),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 16),
              child: Align(
                alignment: Alignment.centerRight,
                child: FilledButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('OK')),
              ),
            ),
          ],
        );
      },
    );
  }

  String _themeLabel(ThemeMode mode) {
    return switch (mode) {
      ThemeMode.system => 'System Default',
      ThemeMode.light => 'Light',
      ThemeMode.dark => 'Dark',
    };
  }

  Future<void> _logout(BuildContext context) async {
    final session = context.read<SessionProvider>();
    await session.logout();
    if (context.mounted) {
      Navigator.pushAndRemoveUntil(context, MaterialPageRoute(builder: (_) => const SignInScreen()), (_) => false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();

    return AppShell(
      title: 'Settings',
      currentSection: AppShellSection.settings,
      body: ListView(
        padding: const EdgeInsets.all(DeskconnSpacing.md),
        children: [
          AppCard(
            child: Column(
              children: [
                SettingsTile(
                  icon: Icons.person_outline,
                  title: 'Account',
                  trailing: const Icon(Icons.chevron_right, size: 20),
                  onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AccountScreen())),
                ),
                // A standalone machine is reached without the cloud.
                if (context.watch<SessionProvider>().standalone == null) ...[
                  const AppCardDivider(),
                  SettingsTile(
                    icon: Icons.settings_ethernet,
                    title: 'Connection',
                    trailing: const Icon(Icons.chevron_right, size: 20),
                    onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const ConnectionScreen())),
                  ),
                ],
                if (isDesktopLayout(context)) ...[
                  const AppCardDivider(),
                  SwitchListTile(
                    secondary: const Icon(Icons.dock_outlined),
                    title: const Text('Auto-hide dock'),
                    subtitle: const Text('Hide the dock until you move the pointer to the bottom edge'),
                    value: _dockAutoHide,
                    onChanged: _setDockAutoHide,
                  ),
                ],
                const AppCardDivider(),
                SettingsTile(
                  icon: Icons.brightness_6_outlined,
                  title: 'Theme',
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _themeLabel(theme.mode),
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.6),
                        ),
                      ),
                      const SizedBox(width: 4),
                      const Icon(Icons.chevron_right, size: 20),
                    ],
                  ),
                  onTap: () => _chooseTheme(context),
                ),
              ],
            ),
          ),
          const SizedBox(height: DeskconnSpacing.lg),
          // On its own, away from the other settings, so it is not tapped by accident.
          AppCard(
            child: SettingsTile(icon: Icons.logout, title: 'Logout', destructive: true, onTap: () => _logout(context)),
          ),
        ],
      ),
    );
  }
}
