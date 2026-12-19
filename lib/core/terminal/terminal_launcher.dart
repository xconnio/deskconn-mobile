import 'dart:async';

import 'package:deskconn_mobile_app/core/device/device_identity.dart';
import 'package:deskconn_mobile_app/core/wamp/desktop_connection_manager.dart';
import 'package:flutter/foundation.dart';

import 'terminal_background_service.dart';
import 'terminal_controller.dart';
import 'terminal_session_store.dart';
import 'terminal_stream.dart';

Future<DesktopSessionLaunchConfig> _launchConfig(String realm, String desktopName, bool webRtcEnabled) async {
  final authId = await DeviceIdentity.desktopAuthId();
  final privateKey = await DeviceIdentity.desktopPrivateKey();
  if (authId == null || privateKey == null) {
    throw Exception('Missing terminal credentials.');
  }
  return DesktopSessionLaunchConfig(
    sessionKey: 'terminal:$realm',
    desktopName: desktopName,
    realm: realm,
    authId: authId,
    privateKey: privateKey,
    webRtcEnabled: webRtcEnabled,
  );
}

/// Opens a terminal tab: a new session, or [resume], one the app had open.
Future<TerminalController> startNewTerminalTab({
  required String realm,
  required String desktopName,
  required bool webRtcEnabled,
  StoredTerminalSession? resume,
}) async {
  final config = await _launchConfig(realm, desktopName, webRtcEnabled);
  final controller = TerminalController(config: config, resume: resume);
  unawaited(controller.start());
  return controller;
}

/// The sessions the app had open on [realm] that still run there, to open again. Sessions that
/// ended meanwhile are forgotten and ones whose tab was closed while offline are ended now. One
/// still shown as attached may be this phone's own from before the app stopped: attaching with its
/// token replaces that, and another device's is refused. Empty when the desktop can't be asked.
Future<List<StoredTerminalSession>> restorableTerminalSessions({
  required String realm,
  required String desktopName,
  required bool webRtcEnabled,
}) async {
  final stored = await TerminalSessionStore.instance.sessions(realm);
  if (stored.isEmpty) return const [];
  try {
    final config = await _launchConfig(realm, desktopName, webRtcEnabled);
    final connection =
        DesktopConnectionManager().get(realm) ??
        await DesktopConnectionManager().connect(
          realm: realm,
          authId: config.authId,
          privateKey: config.privateKey,
          webRtcEnabled: webRtcEnabled,
        );
    final running = {for (final s in await listTerminalSessions(connection.session)) s.id: s};
    final restorable = <StoredTerminalSession>[];
    for (final session in stored) {
      final info = running[session.id];
      if (info == null) {
        await TerminalSessionStore.instance.remove(realm, session.id);
      } else if (session.closing) {
        try {
          await terminateTerminalSession(connection.session, session.id);
          await TerminalSessionStore.instance.remove(realm, session.id);
        } catch (e) {
          debugPrint('[Terminal $realm] could not end closed session: $e');
        }
      } else {
        restorable.add(session);
      }
    }
    return restorable;
  } catch (e) {
    debugPrint('[Terminal $realm] could not list sessions: $e');
    return const [];
  }
}
