import 'package:flutter/widgets.dart';

/// Whether the app is on screen, for work that only matters while the user can see it: polling
/// pauses or slows down while the app is in the background, to save battery.
class AppForeground {
  AppForeground._();
  static final instance = AppForeground._();

  /// True while the app is on screen, including the moment the notification shade covers it.
  final ValueNotifier<bool> isForeground = ValueNotifier(true);

  AppLifecycleListener? _listener;

  /// Starts following the app's lifecycle. Call once the widgets binding is up.
  void start() {
    // The app may start without being shown, such as for a background service.
    final state = WidgetsBinding.instance.lifecycleState;
    if (state != null) isForeground.value = isOnScreen(state);
    _listener ??= AppLifecycleListener(onStateChange: (state) => isForeground.value = isOnScreen(state));
  }

  @visibleForTesting
  static bool isOnScreen(AppLifecycleState state) =>
      state == AppLifecycleState.resumed || state == AppLifecycleState.inactive;
}
