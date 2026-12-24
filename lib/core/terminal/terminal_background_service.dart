import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_background_service/flutter_background_service.dart';

import '../background/background_work.dart';
import '../file_explorer/utils.dart' show formatSize;
import '../background/open_target.dart';
import '../wamp/desktop_connection_manager.dart';
import 'terminal_registry.dart';
import 'terminal_session_store.dart';
import '../port_forward/port_forward_controller.dart';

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
      if (call.method == 'open') _open(call.arguments);
    });
    DesktopConnectionManager().activeRealms.addListener(_onChanged);
    BackgroundWork.instance.items.addListener(_onWorkChanged);
    BackgroundWork.instance.finished.listen(_onWorkFinished);
    _onChanged();
    // A tap that started the app waits on the native side until Dart asks for it.
    unawaited(() async {
      try {
        _open(await const MethodChannel(_kAppNotificationChannel).invokeMethod<Object?>('takeOpenTarget'));
      } catch (_) {}
    }());
  }

  int _doneNotices = 0;

  /// A transfer that ended leaves a notice saying so, as the notification describing it goes,
  /// whether or not the app is on screen.
  void _onWorkFinished(({BackgroundWorkItem item, bool succeeded}) finished) {
    final notice = describeFinished(
      finished.item,
      succeeded: finished.succeeded,
      desktopName: desktopName?.call(finished.item.realm) ?? 'your desktop',
    );
    if (notice == null) return;
    unawaited(_invokeNative('finished', {...notice.toMap(), 'id': _doneNotices++}));
  }

  void _open(Object? arguments) {
    final target = OpenTarget.fromMap(arguments);
    if (target != null) OpenTargets.instance.pending.value = target;
  }

  /// Refreshes the notification, e.g. once desktop names have loaded or as background work
  /// progresses. Updates come at most every [_refreshInterval]: Android drops faster ones.
  void refresh() {
    if (!_running || _refreshTimer != null) return;
    final since = _lastShown == null ? _refreshInterval : DateTime.now().difference(_lastShown!);
    if (since >= _refreshInterval) {
      _enqueue(_show);
    } else {
      _refreshTimer = Timer(_refreshInterval - since, () {
        _refreshTimer = null;
        if (_running) _enqueue(_show);
      });
    }
  }

  Set<String> _shownWork = const {};

  /// Work starting or ending shows at once; only progress waits for [refresh]'s pace.
  void _onWorkChanged() {
    final ids = {for (final item in BackgroundWork.instance.items.value) item.id};
    if (setEquals(ids, _shownWork)) {
      refresh();
      return;
    }
    _shownWork = ids;
    if (!_running) return;
    _refreshTimer?.cancel();
    _refreshTimer = null;
    _enqueue(_show);
  }

  static const _refreshInterval = Duration(milliseconds: 700);
  DateTime? _lastShown;
  Timer? _refreshTimer;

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
    for (final realm in realms) {
      unawaited(PortForwardController.forRealm(realm).stopAll());
      // Sessions whose tab isn't open are ended too, the next time their terminal opens.
      for (final session in await TerminalSessionStore.instance.sessions(realm)) {
        await TerminalSessionStore.instance.save(
          realm,
          StoredTerminalSession(id: session.id, token: session.token, closing: true),
        );
      }
    }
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
    _lastShown = DateTime.now();
    final content = describeBackground(
      realms: realms,
      work: BackgroundWork.instance.items.value,
      desktopName: (realm) => desktopName?.call(realm) ?? 'your desktop',
    );
    await _invokeNative('show', content.toMap());
  }
}

/// What the notification shows.
@immutable
class BackgroundNotificationContent {
  const BackgroundNotificationContent({
    required this.title,
    required this.text,
    this.lines = const [],
    this.progress,
    required this.target,
    this.opensDownloads = false,
    this.openFileUri,
    this.openFileName,
  });

  final String title;
  final String text;

  /// One per piece of work, shown when the notification is expanded.
  final List<String> lines;

  /// 0 to 100, for a single transfer.
  final int? progress;

  /// Where a tap takes the user.
  final OpenTarget target;

  /// A tap opens the phone's Downloads instead, where a download was saved.
  final bool opensDownloads;

  /// A button opens the saved file itself, by this URI.
  final String? openFileUri;
  final String? openFileName;

  Map<String, Object?> toMap() => {
    'title': title,
    'text': text,
    'lines': lines,
    'progress': progress,
    'target': target.toMap(),
    'opensDownloads': opensDownloads,
    'openFileUri': openFileUri,
    'openFileName': openFileName,
  };
}

/// Describes what keeps the app running in the background: each piece of [work], or else the
/// desktops it's connected to. A tap opens the most recent work, or the desktop.
BackgroundNotificationContent describeBackground({
  required Set<String> realms,
  required List<BackgroundWorkItem> work,
  required String Function(String realm) desktopName,
}) {
  if (work.isEmpty) {
    final names = {for (final realm in realms) desktopName(realm)}.toList()..sort();
    final realm = (realms.toList()..sort()).first;
    return BackgroundNotificationContent(
      title: 'Deskconn',
      text: names.length == 1 ? 'Connected to ${names.single}' : 'Connected to ${names.length} desktops',
      target: OpenTarget(realm: realm),
    );
  }
  final latest = work.last;
  final target = OpenTarget(realm: latest.realm, app: OpenTarget.appFor(latest.kind));
  if (work.length == 1) {
    final progress = latest.progress;
    return BackgroundNotificationContent(
      title: _workTitle(latest, desktopName(latest.realm)),
      text: _transferProgress(latest) ?? 'Tap to open',
      progress: progress == null ? null : (progress * 100).round(),
      target: target,
    );
  }
  final desktops = {for (final item in work) item.realm};
  final recentFirst = work.reversed.toList();
  return BackgroundNotificationContent(
    title: desktops.length == 1
        ? '${work.length} tasks running on ${desktopName(desktops.single)}'
        : '${work.length} tasks running',
    text: [for (final item in recentFirst) _workPhrase(item)].join(' · '),
    lines: [
      for (final item in recentFirst)
        desktops.length == 1 ? _sentence(_workPhrase(item)) : _workTitle(item, desktopName(item.realm)),
    ],
    target: target,
  );
}

/// The notice left once [item] ended, for a transfer only: other work has nothing to report.
BackgroundNotificationContent? describeFinished(
  BackgroundWorkItem item, {
  required bool succeeded,
  required String desktopName,
}) {
  if (!item.notifyWhenDone) return null;
  final title = switch (item.kind) {
    BackgroundWorkKind.upload =>
      succeeded ? 'Uploaded ${item.file} to $desktopName' : "Couldn't upload ${item.file} to $desktopName",
    BackgroundWorkKind.download =>
      succeeded ? 'Downloaded ${item.file} from $desktopName' : "Couldn't download ${item.file} from $desktopName",
    _ => null,
  };
  if (title == null) return null;
  // A download saved in the phone's Downloads opens there; one the app had to keep in its own
  // folder opens the desktop's files instead.
  final savedDownload = succeeded && item.savedToDownloads;
  return BackgroundNotificationContent(
    title: title,
    text: savedDownload ? 'Saved to Downloads · Tap to open' : 'Tap to open',
    target: OpenTarget(realm: item.realm, app: OpenTarget.appFor(item.kind)),
    opensDownloads: savedDownload,
    openFileUri: savedDownload ? item.savedUri : null,
    openFileName: savedDownload ? item.file : null,
  );
}

/// The notification's title for [item] alone, on [desktop].
String _workTitle(BackgroundWorkItem item, String desktop) => switch (item.kind) {
  BackgroundWorkKind.terminal =>
    item.count == 1 ? 'Terminal session running on $desktop' : '${item.count} terminal sessions running on $desktop',
  BackgroundWorkKind.upload => 'Uploading ${item.file} to $desktop',
  BackgroundWorkKind.download => 'Downloading ${item.file} from $desktop',
  BackgroundWorkKind.portForward =>
    item.localPort != null && item.remotePort != null
        ? 'Forwarding localhost:${item.localPort} → $desktop:${item.remotePort}'
        : 'Forwarding ${item.count} ports to $desktop',
};

/// [item] in a list of tasks on one desktop, such as "2 terminal sessions".
String _workPhrase(BackgroundWorkItem item) => switch (item.kind) {
  BackgroundWorkKind.terminal => item.count == 1 ? 'terminal session' : '${item.count} terminal sessions',
  BackgroundWorkKind.upload => 'uploading ${item.file}',
  BackgroundWorkKind.download => 'downloading ${item.file}',
  BackgroundWorkKind.portForward =>
    item.localPort != null ? 'forwarding port ${item.localPort}' : 'forwarding ${item.count} ports',
};

String _sentence(String phrase) => phrase.isEmpty ? phrase : phrase[0].toUpperCase() + phrase.substring(1);

/// How far a transfer has got, such as "42% · 3.1 MB of 7.4 MB".
String? _transferProgress(BackgroundWorkItem item) {
  final progress = item.progress;
  if (progress == null) return null;
  return '${(progress * 100).round()}% · ${formatSize(item.done!)} of ${formatSize(item.total!)}';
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
