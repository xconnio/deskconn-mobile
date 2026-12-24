import 'dart:async';

import 'package:deskconn_mobile_app/core/app_foreground.dart';
import 'package:deskconn_mobile_app/core/network/connectivity_service.dart';
import 'package:deskconn_mobile_app/core/terminal/terminal_registry.dart';
import 'package:deskconn_mobile_app/core/wamp/desktop_connection_manager.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'background_work.dart';

/// Lets the phone sleep while the app is in the background: after [grace] away, each desktop
/// with no [BackgroundWork] needing it, such as an open terminal, a port forward or a transfer,
/// is disconnected, and the background service then stops for want of a session. A terminal
/// still attaching then is let go of, left running on the desktop. Coming back reconnects them
/// and attaches the terminals again, with what they missed.
class BackgroundSuspender {
  BackgroundSuspender._();
  static final instance = BackgroundSuspender._();

  static const grace = Duration(minutes: 1);

  Timer? _timer;
  bool _started = false;

  Future<void> start() async {
    if (_started) return;
    _started = true;
    // An earlier version's setting to stay connected regardless, gone now that whatever runs keeps
    // its desktop connected.
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('keep_connected_in_background');
    AppForeground.instance.isForeground.addListener(_onForegroundChanged);
    BackgroundWork.instance.items.addListener(_onWorkChanged);
    DesktopConnectionManager().activeRealms.addListener(_onWorkChanged);
    // Back on screen without a network, suspended desktops wait for it.
    ConnectivityService().addListener(() {
      if (AppForeground.instance.isForeground.value) unawaited(resumeAll());
    });
    _onForegroundChanged();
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
      if (AppForeground.instance.isForeground.value) return;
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
    final manager = DesktopConnectionManager()..resumeSuspended();
    // Every suspended terminal, including those of a desktop that was reconnecting, so had no
    // connection to suspend; those still suspended, without a network, wait for it.
    TerminalRegistry().resumeAll(waiting: manager.suspendedRealms);
  }
}
