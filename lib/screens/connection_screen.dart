import 'package:deskconn_mobile_app/core/wamp/cloud_connection_manager.dart';
import 'package:deskconn_mobile_app/core/wamp/cloud_protocol.dart';
import 'package:deskconn_mobile_app/core/wamp/desktop_connection_manager.dart';
import 'package:deskconn_mobile_app/providers/session_provider.dart';
import 'package:deskconn_mobile_app/theme/spacing.dart';
import 'package:deskconn_mobile_app/widgets/app_card.dart';
import 'package:deskconn_mobile_app/widgets/section_header.dart';
import 'package:deskconn_mobile_app/widgets/settings_tile.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

/// Chooses the protocol of the cloud connection, and shows how the cloud and the open machines are
/// connected now.
class ConnectionScreen extends StatefulWidget {
  const ConnectionScreen({super.key});

  @override
  State<ConnectionScreen> createState() => _ConnectionScreenState();
}

class _ConnectionScreenState extends State<ConnectionScreen> {
  CloudProtocol _protocol = CloudConnectionManager().protocol;

  /// The running connection attempts: choosing again while one runs starts another.
  int _connecting = 0;

  @override
  void initState() {
    super.initState();
    // The account session reconnects only when used, so it may be down after a network change.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final session = context.read<SessionProvider>();
      if (session.session?.isConnected() != true) _track(session.loadDesktops());
    });
  }

  Future<void> _track(Future<void> attempt) async {
    setState(() => _connecting++);
    try {
      await attempt;
    } finally {
      if (mounted) setState(() => _connecting--);
    }
  }

  Future<void> _choose(CloudProtocol protocol) async {
    // Machines that are only reconnecting have nothing open to interrupt.
    final manager = DesktopConnectionManager();
    if (manager.activeRealms.value.any((realm) => manager.peek(realm) != null)) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Change protocol?'),
          content: const Text('Your machines will reconnect. Open terminals and file transfers may be interrupted.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Change')),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    setState(() => _protocol = protocol);
    await _track(context.read<SessionProvider>().setCloudProtocol(protocol));
  }

  Widget _cloudTile(SessionProvider provider) {
    final session = provider.session;
    if (session != null && session.isConnected()) {
      final transport = switch (session.transport) {
        'quic' => 'QUIC',
        'yamux' => 'TCP (Yamux)',
        final other => other ?? 'an unknown protocol',
      };
      return SettingsTile(icon: Icons.cloud_done_outlined, title: 'Cloud', subtitle: 'Connected over $transport');
    }
    if (_connecting > 0) {
      return const SettingsTile(icon: Icons.cloud_outlined, title: 'Cloud', subtitle: 'Connecting…');
    }
    return SettingsTile(
      icon: Icons.cloud_off_outlined,
      title: 'Cloud',
      subtitle: 'Could not connect',
      trailing: _protocol == CloudProtocol.automatic
          ? TextButton(onPressed: () => _track(provider.retryCloud()), child: const Text('Try again'))
          : TextButton(onPressed: () => _choose(CloudProtocol.automatic), child: const Text('Switch to Automatic')),
    );
  }

  Widget _machineTile(String realm, String name) {
    final manager = DesktopConnectionManager();
    final connection = manager.peek(realm);
    if (connection == null) {
      return SettingsTile(icon: Icons.computer_outlined, title: name, subtitle: 'Reconnecting…');
    }
    if (manager.directRealms.value.contains(realm)) {
      return SettingsTile(icon: Icons.computer_outlined, title: name, subtitle: 'Direct');
    }
    return FutureBuilder<String?>(
      future: connection.session.directError(),
      builder: (context, snapshot) => SettingsTile(
        icon: Icons.computer_outlined,
        title: name,
        subtitle: snapshot.data == null ? 'Routed' : 'Routed. Direct connection failed: ${snapshot.data}',
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<SessionProvider>();
    final manager = DesktopConnectionManager();

    return Scaffold(
      appBar: AppBar(title: const Text('Connection')),
      body: ListView(
        padding: const EdgeInsets.all(DeskconnSpacing.md),
        children: [
          const SectionHeader(title: 'CLOUD PROTOCOL'),
          AppCard(
            child: RadioGroup<CloudProtocol>(
              groupValue: _protocol,
              onChanged: (value) {
                if (value != null && value != _protocol) _choose(value);
              },
              child: Column(
                children: [
                  for (final protocol in CloudProtocol.values)
                    RadioListTile<CloudProtocol>(
                      title: Text(protocol.label),
                      subtitle: Text(protocol.description),
                      value: protocol,
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: DeskconnSpacing.lg),
          const SectionHeader(title: 'STATUS'),
          ListenableBuilder(
            listenable: Listenable.merge([manager.activeRealms, manager.reconnectingRealms, manager.directRealms]),
            builder: (context, _) => AppCard(
              child: Column(
                children: [
                  _cloudTile(provider),
                  for (final desktop in provider.desktops)
                    if (manager.activeRealms.value.contains(desktop['realm']?.toString())) ...[
                      const AppCardDivider(),
                      _machineTile(desktop['realm'].toString(), desktop['name']?.toString() ?? 'Machine'),
                    ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
