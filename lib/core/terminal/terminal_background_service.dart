import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_background_service/flutter_background_service.dart';

import '../wamp/desktop_connection_manager.dart';
import 'terminal_registry.dart';

// flutter_background_service only has an Android/iOS implementation — every
// entry point here is a no-op elsewhere instead of throwing.
bool get _backgroundServiceSupported => Platform.isAndroid || Platform.isIOS;

const _kAppNotificationChannel = 'deskconn/notification';
const _kNotifId = 1107;
const _kNotifChannelId = 'deskconn_session_v2';

class DesktopSessionLaunchConfig {
  final String sessionKey;
  final String desktopName;
  final String realm;
  final String authId;
  final String privateKey;
  final bool webRtcEnabled;

  DesktopSessionLaunchConfig({
    required this.sessionKey,
    required this.desktopName,
    required this.realm,
    required this.authId,
    required this.privateKey,
    required this.webRtcEnabled,
  });
}

Future<void> initializeDesktopSessionBackgroundService() async {
  if (!_backgroundServiceSupported) return;
  await FlutterBackgroundService().configure(
    androidConfiguration: AndroidConfiguration(
      onStart: _onStart,
      autoStart: false,
      autoStartOnBoot: false,
      isForegroundMode: false,
      notificationChannelId: _kNotifChannelId,
      initialNotificationTitle: 'Deskconn',
      initialNotificationContent: 'Connected to your desktop',
      foregroundServiceNotificationId: _kNotifId,
      foregroundServiceTypes: [AndroidForegroundType.connectedDevice],
    ),
    iosConfiguration: IosConfiguration(autoStart: false, onForeground: _onStart, onBackground: (instance) => true),
  );
}

/// Runs the connectedDevice foreground service only while a desktop session
/// is live (see [DesktopConnectionManager.activeRealms]), so the connection to
/// the user's desktop survives the app going to the background, and stops it
/// once the last session closes.
class DesktopSessionForeground {
  DesktopSessionForeground._();
  static final instance = DesktopSessionForeground._();

  /// Grace period before stopping, so a session dropped and restored by a
  /// network switch doesn't stop the service and then fail to restart it from
  /// the background, where Android refuses to start foreground services.
  static const _stopDelay = Duration(seconds: 5);

  /// Resolves a realm to the desktop's name for the notification.
  String? Function(String realm)? desktopName;

  bool _started = false;
  bool _running = false;
  Timer? _stopTimer;
  Future<void> _queue = Future.value();

  void start() {
    if (!_backgroundServiceSupported || _started) return;
    _started = true;
    const MethodChannel(_kAppNotificationChannel).setMethodCallHandler((call) async {
      if (call.method == 'disconnect') await disconnect();
    });
    DesktopConnectionManager().activeRealms.addListener(_onChanged);
    _onChanged();
  }

  /// Refreshes the notification text, e.g. once desktop names have loaded.
  void refresh() {
    if (_running) _enqueue(_show);
  }

  /// Ends every desktop session and stops the service right away.
  Future<void> disconnect() async {
    final manager = DesktopConnectionManager();
    final realms = {...manager.activeRealms.value, ...manager.suspendedRealms};
    // Terminals first, while their sessions can still be ended on the desktops, keeping the
    // connections for disconnectAll to report to the screens showing them.
    // A connection that only looks alive mustn't hold the disconnect up: sessions not ended in
    // time are ended the next time their terminal opens.
    await Future.wait([
      for (final realm in realms) TerminalRegistry().closeTerminal(realm, release: false),
    ]).timeout(const Duration(seconds: 6), onTimeout: () => const []);
    await manager.disconnectAll();
    _stopTimer?.cancel();
    _stopTimer = null;
    _enqueue(_stop);
  }

  void _onChanged() {
    final active = DesktopConnectionManager().activeRealms.value.isNotEmpty;
    if (active) {
      _stopTimer?.cancel();
      _stopTimer = null;
      _enqueue(_running ? _show : _promote);
    } else if (_running && _stopTimer == null) {
      _stopTimer = Timer(_stopDelay, () {
        _stopTimer = null;
        if (DesktopConnectionManager().activeRealms.value.isEmpty) _enqueue(_stop);
      });
    }
  }

  void _enqueue(Future<void> Function() step) {
    _queue = _queue.then((_) => step()).catchError((Object e) => debugPrint('DesktopSessionForeground: $e'));
  }

  Future<void> _promote() async {
    if (DesktopConnectionManager().activeRealms.value.isEmpty) return;
    final service = FlutterBackgroundService();
    if (!await service.isRunning()) await service.startService();
    await _awaitPromoted(service);
    _running = true;
    await _show();
  }

  Future<void> _stop() async {
    if (DesktopConnectionManager().activeRealms.value.isNotEmpty) return;
    _running = false;
    FlutterBackgroundService().invoke('stopService');
    await _invokeNative('hide');
  }

  Future<void> _show() async {
    final realms = DesktopConnectionManager().activeRealms.value;
    if (realms.isEmpty) return;
    await _invokeNative('show', {'text': _describe(realms)});
  }

  String _describe(Set<String> realms) {
    final names = {for (final realm in realms) desktopName?.call(realm) ?? 'your desktop'}.toList()..sort();
    if (names.length == 1) return 'Connected to ${names.single}';
    return 'Connected to ${names.length} desktops';
  }
}

Future<void> _awaitPromoted(FlutterBackgroundService service) async {
  for (var attempt = 0; attempt < 10 && !await service.isRunning(); attempt++) {
    await Future.delayed(const Duration(milliseconds: 300));
  }

  final promoted = service.on('promoted').first.timeout(const Duration(seconds: 5), onTimeout: () => {});
  service.invoke('promote');
  await promoted;
}

Future<void> _invokeNative(String method, [Object? args]) async {
  try {
    await const MethodChannel(_kAppNotificationChannel).invokeMethod(method, args);
  } catch (_) {}
}

@pragma('vm:entry-point')
void _onStart(ServiceInstance service) {
  if (service is AndroidServiceInstance) {
    service.on('promote').listen((_) async {
      await service.setAsForegroundService();
      service.invoke('promoted');
    });
    service.on('demote').listen((_) => service.setAsBackgroundService());
  }
  service.on('stopService').listen((_) => service.stopSelf());
}
