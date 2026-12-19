import 'package:deskconn_mobile_app/core/window_manager/desktop_window.dart';
import 'package:flutter/foundation.dart';

import 'background_work.dart';

/// Where tapping the notification takes the user: a desktop, and an app on it.
@immutable
class OpenTarget {
  const OpenTarget({required this.realm, this.app});

  final String realm;
  final DesktopAppKind? app;

  /// The app that shows [kind] of work.
  static DesktopAppKind appFor(BackgroundWorkKind kind) => switch (kind) {
    BackgroundWorkKind.terminal => DesktopAppKind.terminal,
    BackgroundWorkKind.portForward => DesktopAppKind.portForward,
    BackgroundWorkKind.upload || BackgroundWorkKind.download => DesktopAppKind.fileExplorer,
  };

  /// Parses what the notification carries, as [toMap] wrote it.
  static OpenTarget? fromMap(Object? map) {
    if (map is! Map) return null;
    final realm = map['realm'];
    if (realm is! String || realm.isEmpty) return null;
    final app = DesktopAppKind.values.where((kind) => kind.name == map['app']).firstOrNull;
    return OpenTarget(realm: realm, app: app);
  }

  Map<String, String> toMap() => {'realm': realm, 'app': ?app?.name};

  @override
  bool operator ==(Object other) => other is OpenTarget && other.realm == realm && other.app == app;

  @override
  int get hashCode => Object.hash(realm, app);
}

/// The target of a tapped notification, until the desktop's screen opens it.
class OpenTargets {
  OpenTargets._();
  static final instance = OpenTargets._();

  final ValueNotifier<OpenTarget?> pending = ValueNotifier(null);

  /// Takes the pending target if it is for [realm].
  OpenTarget? takeFor(String realm) {
    final target = pending.value;
    if (target == null || target.realm != realm) return null;
    pending.value = null;
    return target;
  }
}
