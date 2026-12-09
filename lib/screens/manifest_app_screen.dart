import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:app_engine/app_engine.dart';
import 'package:flutter/material.dart';

import 'package:deskconn_mobile_app/core/constants.dart';
import 'package:deskconn_mobile_app/core/errors/deskconn_error_mapper.dart';
import 'package:deskconn_mobile_app/core/terminal/terminal_background_service.dart';
import 'package:deskconn_mobile_app/core/wamp/core_client.dart';
import 'package:deskconn_mobile_app/core/wamp/desktop_connection_manager.dart';
import 'package:deskconn_mobile_app/core/wamp/session_encryption.dart';

/// A manifest app the desktop lists in capabilities.list, enabled and with a manifest.
class ManifestAppEntry {
  const ManifestAppEntry({required this.id, required this.name, this.icon});

  final String id;
  final String name;

  /// Its manifest's icon: an icon name, one of the app's PNG files by its path, which
  /// [manifestFileLoader] loads, or an https URL. See [ManifestIcon].
  final String? icon;
}

/// Converts a WAMP result to plain JSON types, so maps are `Map<String, dynamic>`.
dynamic _plain(dynamic value) => jsonDecode(jsonEncode(value));

typedef DesktopApps = ({Map<String, bool> capabilities, List<ManifestAppEntry> manifestApps});

/// Reads capabilities.list's result: each app id with whether it's enabled, and the enabled
/// manifest apps.
@visibleForTesting
DesktopApps parseDesktopApps(dynamic list) {
  final apps = (_plain(list) as List).whereType<Map<String, dynamic>>();
  return (
    capabilities: {for (final app in apps) app['id'].toString(): app['enabled'] == true},
    manifestApps: [
      for (final app in apps)
        if (app['manifest'] == true && app['enabled'] == true)
          ManifestAppEntry(
            id: app['id'].toString(),
            name: app['name']?.toString() ?? app['id'].toString(),
            icon: app['icon'] is String ? app['icon'] as String : null,
          ),
    ],
  );
}

/// Loads [appId]'s own files, such as its icons, from the desktop at [realm] over [session].
/// Each file loads once: later loads get it from [manifestFileCache].
ManifestFileLoader manifestFileLoader(Session session, {required String realm, required String appId}) =>
    manifestFileCache.loader('$realm/$appId', (path) async {
      final result = await session
          .call(DeskconnProcedures.deskconndManifestFile, args: [appId, path])
          .timeout(DeskconnConfig.callTimeout);
      final data = result.args.first;
      return data is Uint8List ? data : Uint8List.fromList((data as List).cast<int>());
    });

/// The manifest app files loaded so far, kept while the app runs.
final manifestFileCache = ManifestFileCache();

/// Keeps loaded files in memory, so each one loads only once. A failed load isn't kept, so
/// it's tried again the next time.
class ManifestFileCache {
  final Map<String, Future<Uint8List>> _files = {};

  /// Loads files with [load], keeping them under [scope], e.g. a machine and app.
  ManifestFileLoader loader(String scope, ManifestFileLoader load) => (path) {
    final key = '$scope/$path';
    final cached = _files[key];
    if (cached != null) return cached;
    final loading = _files[key] = load(path);
    loading.then(
      (_) {},
      onError: (Object _) {
        if (identical(_files[key], loading)) _files.remove(key);
      },
    );
    return loading;
  };
}

/// Lists the desktop's apps once. The list is end-to-end encrypted.
Future<DesktopApps> listDesktopApps(Session session) async =>
    parseDesktopApps(await SessionEncryption.deskconnd(session).call(DeskconnProcedures.deskconndCapabilitiesList));

/// Calls [onChange] with the desktop's apps now and whenever they change, until the desktop
/// ends the watch (it does after a while, or when [session] goes away). Each update is
/// encrypted with the keys deskconnd had for [session] when the watch started.
Future<void> watchDesktopApps(Session session, void Function(DesktopApps apps) onChange) async {
  final sessionEncryption = SessionEncryption.deskconnd(session);
  for (var attempt = 0; ; attempt++) {
    final encryption = await sessionEncryption.keys();
    try {
      await session.callProgress(DeskconnProcedures.deskconndCapabilitiesWatch, (result) {
        if (result.args.isEmpty) return;
        onChange(parseDesktopApps(jsonDecode(utf8.decode(encryption.decrypt(coerceBytes(result.args.first))))));
      });
      return;
    } catch (e) {
      // The desktop no longer has these keys: exchange again and retry once.
      if (attempt == 0 && isKeysRejectedError(e)) {
        sessionEncryption.invalidate(encryption);
        continue;
      }
      rethrow;
    }
  }
}

class ManifestAppScreen extends StatelessWidget {
  const ManifestAppScreen({super.key, required this.config, required this.app, required this.capabilities});

  final DesktopSessionLaunchConfig config;
  final ManifestAppEntry app;
  final Map<String, bool> capabilities;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(app.name)),
      body: ManifestAppView(config: config, appId: app.id, capabilities: capabilities),
    );
  }
}

/// Fetches manifest app [appId] from the desktop and renders its entry screen.
class ManifestAppView extends StatefulWidget {
  const ManifestAppView({super.key, required this.config, required this.appId, required this.capabilities});

  final DesktopSessionLaunchConfig config;
  final String appId;
  final Map<String, bool> capabilities;

  @override
  State<ManifestAppView> createState() => _ManifestAppViewState();
}

class _ManifestAppViewState extends State<ManifestAppView> {
  ManifestApp? _app;
  Map<String, dynamic> _context = const {};
  ManifestCaller? _caller;
  ManifestFileLoader? _loadFile;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() => _error = null);
    try {
      final connection =
          DesktopConnectionManager().get(widget.config.realm) ??
          await DesktopConnectionManager().acquire(
            realm: widget.config.realm,
            authId: widget.config.authId,
            privateKey: widget.config.privateKey,
            webRtcEnabled: widget.config.webRtcEnabled,
          );
      final session = connection.session;
      final result = await session
          .call(DeskconnProcedures.deskconndManifestGet, args: [widget.appId])
          .timeout(DeskconnConfig.callTimeout);
      final app = ManifestApp(_plain(result.args.first) as Map<String, dynamic>);
      final encryption = SessionEncryption.forKeyExchange(session, app.keyExchange);
      if (!mounted) return;
      setState(() {
        _app = app;
        _context = {'capabilities': widget.capabilities};
        _caller = (procedure, arg) => encryption.call(procedure, arg: arg);
        _loadFile = manifestFileLoader(session, realm: widget.config.realm, appId: widget.appId);
      });
    } catch (e) {
      if (mounted) setState(() => _error = DeskconnErrorMapper.messageFor(e, fallback: 'Could not load this app.'));
    }
  }

  @override
  Widget build(BuildContext context) {
    final error = _error;
    if (error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(error, textAlign: TextAlign.center),
              const SizedBox(height: 12),
              FilledButton(onPressed: _load, child: const Text('Retry')),
            ],
          ),
        ),
      );
    }

    final app = _app;
    final caller = _caller;
    if (app == null || caller == null) return const Center(child: CircularProgressIndicator());

    final screen = app.entryScreen;
    if (screen == null) return const Center(child: Text('The app has no entry screen'));
    return ManifestScreenView(
      app: app,
      screen: screen,
      context: _context,
      caller: caller,
      errorUri: (e) => e is ApplicationError ? e.message : e.toString(),
      loadFile: _loadFile,
    );
  }
}
