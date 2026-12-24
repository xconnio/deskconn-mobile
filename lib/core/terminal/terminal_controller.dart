import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:xterm/core.dart';
import 'package:deskconn_mobile_app/core/wamp/desktop_connection_manager.dart';
import 'package:deskconn_mobile_app/core/network/connectivity_service.dart';

import 'shell_stream.dart';
import 'terminal_background_service.dart';
import 'terminal_session_store.dart';
import 'terminal_stream.dart';

/// One terminal tab. On desktops that have them it runs a persistent session, which goes on on
/// the desktop across dropped connections and is attached to again with what was missed; on
/// older desktops it runs the shell that ends with its stream.
class TerminalController {
  /// [resume] attaches to a running session instead of starting one; [takeover] takes it over from
  /// another device that has it open.
  TerminalController({required this.config, Terminal? terminal, StoredTerminalSession? resume, bool takeover = false})
    : terminal = terminal ?? Terminal(),
      _sessionId = resume?.id,
      _token = resume?.token,
      _restoring = resume != null,
      _takeover = takeover;

  /// Take the session over on the first attach only: later ones reattach this tab's own.
  bool _takeover;

  final Terminal terminal;
  final DesktopSessionLaunchConfig config;
  void Function()? onStarted;
  void Function()? onExit;
  void Function()? onClosed;
  void Function()? onModifierChanged;
  void Function(Object error)? onError;
  void Function()? onReconnecting;
  void Function()? onReconnected;
  bool ctrl = false;
  bool alt = false;
  bool _runningValue = false;

  bool get _running => _runningValue;
  set _running(bool value) {
    if (_runningValue == value) return;
    _runningValue = value;
    activity.value = value;
  }

  /// Whether the tab runs, for those that follow it while no screen shows it (see TerminalGroup).
  final ValueNotifier<bool> activity = ValueNotifier(false);

  final List<VoidCallback> _exitListeners = [];

  /// Called once the tab is done, as [onExit] is, whether or not a screen shows it.
  void addExitListener(VoidCallback listener) => _exitListeners.add(listener);
  bool _disposed = false;
  bool _reconnecting = false;
  bool _exitFired = false;
  Timer? _resizeTimer;
  ShellHandle? _shellHandle;
  TerminalAttachment? _attachment;
  String _preview = '';
  static const _reconnectDelay = Duration(seconds: 2);

  /// Whether the desktop has persistent sessions: unknown until the first one is asked for.
  bool? _persistent;
  String? _sessionId;
  String? _token;
  int? _seen;

  /// Attaching to a session the app had open: its whole screen is restored.
  bool _restoring;

  bool get isActive => _running;

  bool get isReady => _shellHandle != null || _attachment != null;

  /// The persistent session this tab runs, if any.
  String? get sessionId => _sessionId;

  String get preview => _preview;

  @visibleForTesting
  void writeOutput(String text) => _write(text);

  void _write(String text) {
    if (_disposed) return;
    try {
      terminal.write(text);
    } catch (e) {
      _log('terminal write failed error=$e');
    }
    final clean = text
        .replaceAll(RegExp(r'\x1B\][^\x07]*\x07'), '')
        .replaceAll(RegExp(r'\x1B\[[0-9;?]*[a-zA-Z]'), '')
        .replaceAll('\r', '');
    if (clean.isEmpty) return;
    _preview = _preview.length + clean.length > 800
        ? (_preview + clean).substring(_preview.length + clean.length - 800)
        : _preview + clean;
  }

  void _log(String message) => debugPrint('[Terminal ${config.realm}] $message');

  void _fireExit() {
    if (_exitFired) return;
    _exitFired = true;
    final callback = onExit;
    onExit = null;
    callback?.call();
    for (final listener in List.of(_exitListeners)) {
      listener();
    }
    _exitListeners.clear();
  }

  Future<void> start() async {
    if (_running || _disposed) return;
    await _connectAndRun();
  }

  bool _connecting = false;

  Future<void> _connectAndRun() async {
    if (_suspended || _connecting) return;
    _connecting = true;
    _running = true;
    try {
      final connection =
          DesktopConnectionManager().get(config.realm) ??
          await DesktopConnectionManager().connect(
            realm: config.realm,
            authId: config.authId,
            privateKey: config.privateKey,
            webRtcEnabled: config.webRtcEnabled,
          );
      if (_disposed) return;
      if (_persistent != false) {
        try {
          await _runPersistent(connection);
          return;
        } catch (error) {
          if (!isTerminalStreamUnsupported(error)) rethrow;
          _log('desktop has no persistent terminals, using a shell');
          _persistent = false;
        }
      }
      await _runShell(connection);
    } on TerminalRefused catch (refused) {
      // Only a desktop with persistent terminals refuses like this.
      _persistent = true;
      _running = false;
      if (_disposed) return;
      _onRefused(refused);
    } catch (error) {
      _running = false;
      if (_disposed) return;
      if (_persistent == true && _sessionId != null && !_restoring) {
        // Reattaching failed on the way, but the session runs on: keep trying.
        _log('reattach failed error=$error');
        _retryReattach(error);
      } else {
        onError?.call(error);
      }
    } finally {
      _connecting = false;
    }
  }

  static const _maxReattachRetries = 8;
  int _reattachRetries = 0;

  /// An attachment that held this long counts as working again, for the retries after it.
  static const _stableAttachment = Duration(seconds: 30);
  DateTime? _attachedAt;

  /// Tries to attach again after a growing pause, up to [_maxReattachRetries] times.
  void _retryReattach(Object error) {
    if (_reattachRetries >= _maxReattachRetries) {
      _reattachRetries = 0;
      _running = false;
      onError?.call(error);
      return;
    }
    final pause = _reconnectDelay * (1 << _reattachRetries.clamp(0, 4));
    _reattachRetries++;
    _running = true;
    Future<void>.delayed(pause, () {
      if (!_disposed && !_suspended) unawaited(_attemptReconnect());
    });
  }

  /// Creates a persistent session, or attaches to this tab's again from the output it has seen.
  Future<void> _runPersistent(DesktopConnection connection) async {
    final reattach = _sessionId != null;
    final attachment = await openTerminalSession(
      connection.session,
      attach: _sessionId,
      token: _token,
      since: _restoring ? null : _seen,
      takeover: _takeover,
      cols: terminal.viewWidth,
      rows: terminal.viewHeight,
      onOutput: (bytes) {
        if (!_disposed) _write(utf8.decode(bytes, allowMalformed: true));
      },
      onEnd: (end) => _onPersistentEnd(connection, end),
    );
    _persistent = true;
    if (_disposed || !_running) {
      await attachment.detach();
      // A session made for a tab closed meanwhile would run on with nobody knowing of it.
      if (!reattach) await _terminate(attachment.session);
      return;
    }
    _attachedAt = DateTime.now();
    _takeover = false;
    _sessionId = attachment.session;
    _token = attachment.token;
    unawaited(_remember());
    final firstStart = !reattach || _restoring;
    if (_suspended) {
      // The app went to the background while this was attaching: let go of it again, to attach
      // to on [resume].
      _seen = attachment.seen;
      await attachment.detach();
      _restoring = false;
      if (firstStart) onStarted?.call();
      return;
    }
    _attachment = attachment;
    if (reattach && attachment.historyGap) {
      // The snapshot clears the screen: what's on it goes to the scrollback first.
      _write('\r\n[Some output while disconnected is no longer kept]\r\n${'\r\n' * terminal.viewHeight}');
    }
    _listenForInput();
    _restoring = false;
    if (firstStart) onStarted?.call();
  }

  void _onPersistentEnd(DesktopConnection connection, TerminalEnd end) {
    final attachment = _attachment;
    if (attachment != null) _seen = attachment.seen;
    _attachment = null;
    _resizeTimer?.cancel();
    if (_disposed) return;
    switch (end) {
      case TerminalEnd.exited:
      case TerminalEnd.denied:
        _running = false;
        _letGo();
        onClosed?.call();
        _fireExit();
      case TerminalEnd.displaced:
        _running = false;
        _letGo();
        _write('\r\n[This session was opened on another device]\r\n');
        onClosed?.call();
      case TerminalEnd.lost:
        final attachedAt = _attachedAt;
        if (attachedAt != null && DateTime.now().difference(attachedAt) >= _stableAttachment) {
          // It held for a while: a one-off drop, reattached to straight away.
          _reattachRetries = 0;
          unawaited(_attemptReconnect());
        } else {
          // Dropped again soon after attaching: wait longer each time instead of spinning.
          _retryReattach(StateError('the terminal connection keeps dropping'));
        }
    }
  }

  void _onRefused(TerminalRefused refused) {
    switch (refused.code) {
      case TerminalRefusal.notFound:
        // The session ended while this tab was away from it.
        unawaited(_forget());
        _sessionId = null;
        _write('\r\n[The session has ended]\r\n');
        onClosed?.call();
        _fireExit();
      case TerminalRefusal.unavailable when _sessionId != null:
        // The desktop can't reach the session for the moment: try again shortly.
        _retryReattach(refused);
      case TerminalRefusal.attached when _restoring && _sessionId != null:
        // Opening a session another device has: the user may take it over (see [takeOver]).
        onError?.call(refused);
      case TerminalRefusal.attached:
        _letGo();
        _write('\r\n[This session is open on another device]\r\n');
        onClosed?.call();
      default:
        onError?.call(refused);
    }
  }

  /// The session is another device's now: this tab no longer remembers or ends it.
  void _letGo() {
    unawaited(_forget());
    _sessionId = null;
    _token = null;
  }

  Future<void> _remember() async {
    final id = _sessionId;
    final token = _token;
    if (id == null || token == null) return;
    await TerminalSessionStore.instance.save(config.realm, StoredTerminalSession(id: id, token: token));
  }

  Future<void> _forget() async {
    final id = _sessionId;
    if (id != null) await TerminalSessionStore.instance.remove(config.realm, id);
  }

  /// The older shell, which ends with its stream: a reconnect starts a new one.
  Future<void> _runShell(DesktopConnection connection) async {
    final handle = await openShell(
      connection.session,
      terminal.viewWidth,
      terminal.viewHeight,
      (bytes) {
        if (!_disposed) _write(utf8.decode(bytes, allowMalformed: true));
      },
      () {
        _running = false;
        _shellHandle = null;
        _resizeTimer?.cancel();
        if (_disposed) return;
        if (connection.session.isConnected()) {
          onClosed?.call();
          _fireExit();
        } else {
          unawaited(_attemptReconnect());
        }
      },
      closeSession: false,
    );
    if (_disposed || !_running) {
      await handle.close();
      return;
    }
    _shellHandle = handle;
    _listenForInput();
    handle.resize(terminal.viewWidth, terminal.viewHeight);
    onStarted?.call();
  }

  bool _suspended = false;

  /// Lets go of the persistent session while the app is in the background, leaving it running on
  /// the desktop; [resume] attaches to it again. An older shell can't be let go of: it keeps its
  /// connection instead (see [BackgroundWork]).
  Future<void> suspend() async {
    // An older shell that is running keeps its connection, and with it its desktop. A tab that
    // isn't running, such as one whose shell exited, has nothing to come back to.
    if (_disposed || _shellHandle != null || !_running) return;
    // Suspended even while reattaching, which then stops until [resume].
    _suspended = true;
    final attachment = _attachment;
    if (attachment == null) return;
    _seen = attachment.seen;
    _attachment = null;
    _resizeTimer?.cancel();
    await attachment.detach();
  }

  /// Whether opening this tab's session was refused as it is open on another device.
  bool needsTakeover(Object? error) =>
      error is TerminalRefused && error.code == TerminalRefusal.attached && _sessionId != null;

  /// Opens this tab's session after all, taking it over from the device that has it.
  Future<void> takeOver() async {
    if (_disposed || _sessionId == null) return;
    _takeover = true;
    await _connectAndRun();
  }

  /// Attaches again to the session [suspend] let go of, with the output missed meanwhile.
  Future<void> resume() async {
    if (_disposed || !_suspended) return;
    _suspended = false;
    // One still attaching goes on, now to keep what it attaches to.
    if (!_connecting && _attachment == null) await _connectAndRun();
  }

  void _listenForInput() {
    terminal.onResize = (int width, int height, int pixelWidth, int pixelHeight) {
      _resizeTimer?.cancel();
      _resizeTimer = Timer(const Duration(milliseconds: 100), requestRedraw);
    };
    terminal.onOutput = (String data) {
      if (!_running || data.isEmpty) return;
      var output = data;
      if (ctrl) {
        output = _applyCtrl(output);
        ctrl = false;
        onModifierChanged?.call();
      }
      if (alt) {
        output = '\x1b$output';
        alt = false;
        onModifierChanged?.call();
      }
      sendSpecialKey(output);
    };
  }

  Future<void> _attemptReconnect() async {
    if (_disposed || _reconnecting || _suspended) return;
    _reconnecting = true;
    onReconnecting?.call();
    if (_persistent != true) terminal.write('\r\n[Reconnecting…]\r\n');

    while (!_disposed) {
      // Suspended meanwhile: the app is in the background, and [resume] attaches again.
      if (_suspended) {
        _reconnecting = false;
        return;
      }
      if (!ConnectivityService().hasConnection) {
        await Future.delayed(_reconnectDelay);
        continue;
      }
      final current = DesktopConnectionManager().get(config.realm);
      if (_persistent == true && current != null && current.session.isConnected()) {
        // Only the stream dropped: attach again on the same connection.
        break;
      }
      try {
        final connection = await DesktopConnectionManager().reacquire(
          realm: config.realm,
          authId: config.authId,
          privateKey: config.privateKey,
          webRtcEnabled: config.webRtcEnabled,
        );
        connection.isAgentOnline = true;
        break;
      } catch (e) {
        _log('reconnect failed error=$e');
        if (_disposed) {
          _reconnecting = false;
          return;
        }
        await Future.delayed(_reconnectDelay);
      }
    }

    _reconnecting = false;
    if (_disposed) return;
    onReconnected?.call();
    unawaited(_connectAndRun());
  }

  String _applyCtrl(String data) {
    return data.runes.map((code) {
      if (code >= 97 && code <= 122) return String.fromCharCode(code - 96);
      return String.fromCharCode(code);
    }).join();
  }

  void sendSpecialKey(String sequence) {
    if (!_running) return;
    final bytes = Uint8List.fromList(utf8.encode(sequence));
    _attachment?.send(bytes);
    _shellHandle?.send(bytes);
  }

  void sendTab() => sendSpecialKey('\t');
  void sendEsc() => sendSpecialKey('\x1b');
  void sendCtrlC() => sendSpecialKey('\x03');
  void sendCtrlD() => sendSpecialKey('\x04');
  void sendArrowUp() => sendSpecialKey('\x1b[A');
  void sendArrowDown() => sendSpecialKey('\x1b[B');
  void sendArrowRight() => sendSpecialKey('\x1b[C');
  void sendArrowLeft() => sendSpecialKey('\x1b[D');
  void sendHome() => sendSpecialKey('\x1b[H');
  void sendEnd() => sendSpecialKey('\x1b[F');
  void sendDel() => sendSpecialKey('\x1b[3~');

  void clearScreen() {
    terminal.write('\x1b[2J\x1b[3J\x1b[H');
  }

  void requestRedraw() {
    if (!_running) return;
    _attachment?.resize(terminal.viewWidth, terminal.viewHeight);
    _shellHandle?.resize(terminal.viewWidth, terminal.viewHeight);
  }

  /// Closes the tab. Its persistent session is ended on the desktop too, as the user closed it,
  /// unless [endSession] is false: then it runs on, for the app to come back to later.
  void dispose({bool endSession = true}) => unawaited(close(endSession: endSession));

  /// [dispose], done once the session is ended or let go of.
  Future<void> close({bool endSession = true}) async {
    if (_disposed) return;
    _disposed = true;
    _running = false;
    _resizeTimer?.cancel();
    final handle = _shellHandle;
    _shellHandle = null;
    final attachment = _attachment;
    _attachment = null;
    final id = _sessionId;
    _fireExit();
    if (handle != null) await handle.close();
    if (attachment != null) await attachment.detach();
    if (id != null && endSession) await _endSession(id);
  }

  /// Ends [id] on the desktop. If the desktop can't be reached, the session is remembered as
  /// closing, and ended the next time the terminal opens instead of coming back.
  Future<void> _endSession(String id) async {
    if (await _terminate(id)) {
      await TerminalSessionStore.instance.remove(config.realm, id);
    } else {
      await TerminalSessionStore.instance.save(
        config.realm,
        StoredTerminalSession(id: id, token: _token ?? '', closing: true),
      );
    }
  }

  static const _terminateTimeout = Duration(seconds: 5);

  /// Whether [id] was ended on the desktop.
  Future<bool> _terminate(String id) async {
    try {
      final connection = DesktopConnectionManager().get(config.realm);
      if (connection == null || !connection.session.isConnected()) return false;
      await terminateTerminalSession(connection.session, id).timeout(_terminateTimeout);
      return true;
    } on TerminalRefused catch (refused) {
      // Already gone is as good as ended.
      return refused.code == TerminalRefusal.notFound;
    } catch (e) {
      _log('terminate failed session=$id error=$e');
      return false;
    }
  }
}
