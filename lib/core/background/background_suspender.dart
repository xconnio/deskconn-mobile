import 'dart:async';

import 'package:deskconn_mobile_app/core/app_foreground.dart';
import 'package:deskconn_mobile_app/core/network/connectivity_service.dart';
import 'package:deskconn_mobile_app/core/terminal/terminal_registry.dart';
import 'package:deskconn_mobile_app/core/wamp/desktop_connection_manager.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'background_work.dart';

/// Lets the phone sleep while the app is in the background: after [grace] away, each desktop
/// with no [BackgroundWork] needing it is disconnected, its persistent terminals let go of and
/// left running there, and the background service then stops for want of a session. Coming
/// back reconnects them and attaches the terminals again, with what they missed.
class BackgroundSuspender {
  BackgroundSuspender._();
  static final instance = BackgroundSuspender._();

  static const grace = Duration(minutes: 1);
  static const _keepConnectedKey = 'keep_connected_in_background';

  /// The setting to keep every desktop connected in the background instead, which uses more
  /// battery.
  final ValueNotifier<bool> keepConnected = ValueNotifier(false);

  Timer? _timer;
  bool _started = false;

  Future<void> start() async {
    if (_started) return;
    _started = true;
    final prefs = await SharedPreferences.getInstance();
    keepConnected.value = prefs.getBool(_keepConnectedKey) ?? false;
    AppForeground.instance.isForeground.addListener(_onForegroundChanged);
    BackgroundWork.instance.items.addListener(_onWorkChanged);
    DesktopConnectionManager().activeRealms.addListener(_onWorkChanged);
    // Back on screen without a network, suspended desktops wait for it.
    ConnectivityService().addListener(() {
      if (AppForeground.instance.isForeground.value) unawaited(resumeAll());
    });
    _onForegroundChanged();
  }

  Future<void> setKeepConnected(bool value) async {
    keepConnected.value = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_keepConnectedKey, value);
  }

  bool _graceOver = false;

  void _onForegroundChanged() {
    _timer?.cancel();
    _timer = null;
    _graceOver = false;
    if (AppForeground.instance.isForeground.value) {
      unawaited(resumeAll());
    } else {
      _timer = Timer(grace, () {
        _timer = null;
        _graceOver = true;
        unawaited(suspendIdle());
      });
    }
  }

  // Past the grace period, work ending (such as a finished upload) or a desktop connecting again
  // (such as a screen probing it after a network change) has it suspended again.
  void _onWorkChanged() {
    if (_graceOver && !AppForeground.instance.isForeground.value) unawaited(suspendIdle());
  }

  bool _suspending = false;
  bool _suspendAgain = false;

  /// Disconnects every desktop no background work needs.
  @visibleForTesting
  Future<void> suspendIdle() async {
    // One pass at a time; a change meanwhile has another pass run after it.
    if (_suspending) {
      _suspendAgain = true;
      return;
    }
    _suspending = true;
    try {
      do {
        _suspendAgain = false;
        await _suspendPass();
      } while (_suspendAgain);
    } finally {
      _suspending = false;
    }
  }

  Future<void> _suspendPass() async {
    final manager = DesktopConnectionManager();
    for (final realm in Set.of(manager.activeRealms.value)) {
      if (keepConnected.value || AppForeground.instance.isForeground.value) return;
      if (BackgroundWork.instance.keeps(realm)) continue;
      await TerminalRegistry().suspend(realm);
      // Back on screen, or work started, meanwhile: leave it connected, and attach its terminals
      // again.
      if (AppForeground.instance.isForeground.value || BackgroundWork.instance.keeps(realm)) {
        TerminalRegistry().resume(realm);
        continue;
      }
      await manager.suspend(realm);
    }
  }

  /// Reconnects what [suspendIdle] disconnected.
  @visibleForTesting
  Future<void> resumeAll() async {
    DesktopConnectionManager().resumeSuspended();
    // Every suspended terminal, including those of a desktop that was reconnecting, so had no
    // connection to suspend.
    TerminalRegistry().resumeAll();
  }
}
