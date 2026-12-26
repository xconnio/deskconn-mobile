import 'package:deskconn_mobile_app/core/app_foreground.dart';
import 'dart:async';

import 'package:deskconn_mobile_app/core/auth/standalone_login.dart';
import 'package:flutter/foundation.dart';
import 'package:deskconn_mobile_app/core/wamp/core_client.dart';
import 'package:deskconn_mobile_app/core/wamp/core_webrtc.dart' as web_rtc;
import 'package:deskconn_mobile_app/core/constants.dart';
import 'package:deskconn_mobile_app/core/file_explorer/file_explorer_controller.dart';
import 'package:deskconn_mobile_app/core/network/connectivity_service.dart';
import 'package:deskconn_mobile_app/core/wamp/file_stream_server.dart';
import 'package:deskconn_mobile_app/core/wamp/file_stream_service.dart';
import 'package:deskconn_mobile_app/core/wamp/session_encryption.dart';
import 'package:deskconn_mobile_app/core/wamp/wamp_client.dart';

const bool kForceWebRtcOnly = false;

class DesktopConnection {
  final Session session;

  /// Whether new calls currently take a direct path; it follows negotiation.
  bool isP2P;
  final web_rtc.WebRTCSession? webRtcSession;

  /// Whether this connection asked for a direct path, and so has one to follow.
  final bool negotiatesDirect;
  bool isAgentOnline = false;

  FileExplorerController? explorerController;

  FileStreamServer? _fileStreamServer;

  FileStreamServer get fileStreamServer {
    return _fileStreamServer ??= FileStreamServer(FileStreamService(session));
  }

  FileStreamService get fileStreamService => fileStreamServer.service;

  DesktopConnection({required this.session, required this.isP2P, this.webRtcSession, this.negotiatesDirect = false});

  Future<void> dispose() async {
    try {
      await session.close();
    } catch (_) {}
    try {
      await webRtcSession?.connection.close();
    } catch (_) {}
    try {
      await _fileStreamServer?.dispose();
    } catch (_) {}
  }
}

/// An error whose text is already user-facing: screens that render
/// `error.toString()` show it as-is instead of "Exception: ..." noise.
class TerminalTabException implements Exception {
  const TerminalTabException(this.message);

  final String message;

  @override
  String toString() => message;
}

class DesktopConnectionConfig {
  final String realm;
  final String authId;
  final bool webRtcEnabled;
  final String privateKey;

  const DesktopConnectionConfig({
    required this.realm,
    required this.authId,
    required this.webRtcEnabled,
    required this.privateKey,
  });
}

class DesktopConnectionManager {
  static final DesktopConnectionManager _instance = DesktopConnectionManager._();
  factory DesktopConnectionManager() => _instance;
  DesktopConnectionManager._() {
    ConnectivityService().onNetworkChanged.listen((_) {
      _wakeDirectPolls();
      _handleNetworkChanged();
    });
    ConnectivityService().onConnectivityProbe.listen((_) => unawaited(_runHeartbeat()));
    AppForeground.instance.isForeground.addListener(() {
      if (!AppForeground.instance.isForeground.value) return;
      // Back on screen: the next heartbeat comes at the quick pace, if not sooner already. The
      // app checks its sessions on resuming anyway (see verifyConnections).
      _scheduleHeartbeat(notLaterThan: heartbeatInterval(foreground: true));
      _wakeDirectPolls();
    });
    _scheduleHeartbeat();
  }

  Timer? _heartbeatTimer;
  DateTime? _heartbeatDue;

  /// Runs the routine heartbeat at [heartbeatInterval] for whether the app is on screen. Going to
  /// the background leaves the next one where it is; the ones after come at the slow pace.
  void _scheduleHeartbeat({Duration? notLaterThan}) {
    final now = DateTime.now();
    var wait = heartbeatInterval(foreground: AppForeground.instance.isForeground.value);
    final due = _heartbeatDue;
    if (notLaterThan != null && due != null) {
      final remaining = due.difference(now);
      wait = remaining < notLaterThan ? (remaining.isNegative ? Duration.zero : remaining) : notLaterThan;
    }
    _heartbeatTimer?.cancel();
    _heartbeatDue = now.add(wait);
    _heartbeatTimer = Timer(wait, () {
      _heartbeatDue = null;
      unawaited(_runHeartbeat());
      _scheduleHeartbeat();
    });
  }

  final Map<String, DesktopConnection> _connections = {};
  final Map<String, Future<DesktopConnection>> _pendingConnections = {};
  final Set<String> _noWebRtcSupportRealms = {};
  final Set<String> _everConnectedRealms = {};
  final Set<DesktopConnection> _standaloneConnections = {};
  final Expando<String> _standaloneRealms = Expando();
  final Map<String, DesktopConnectionConfig> _savedConfigs = {};
  final Set<String> _activeReconnectingRealms = {};
  final Map<String, int> _reconnectGeneration = {};

  /// A reconnect after a network switch often completes in a few ms (the
  /// session survives the handover), which is faster than a frame, so the UI
  /// would never show "Connecting…". Hold the reconnecting state at least
  /// this long so the switch is visible.
  static const _minReconnectingVisible = Duration(milliseconds: 1000);
  final StreamController<String> _disconnects = StreamController.broadcast();

  /// The realms whose connection dropped unexpectedly, so screens can show it and connect again.
  Stream<String> get disconnects => _disconnects.stream;

  final StreamController<String> _userDisconnects = StreamController.broadcast();

  /// The realms the user disconnected on purpose: screens show them offline
  /// and leave reconnecting to the user.
  Stream<String> get userDisconnects => _userDisconnects.stream;

  /// Closes every desktop session the user has open, e.g. from the
  /// notification's Disconnect action.
  Future<void> disconnectAll() async {
    // Suspended desktops too, so that coming back doesn't reconnect them.
    for (final realm in {...activeRealms.value, ..._suspendedRealms}) {
      await release(realm);
      _userDisconnects.add(realm);
    }
  }

  final Set<String> _suspendedRealms = {};

  /// The realms closed while the app is in the background, to reconnect on its return.
  Set<String> get suspendedRealms => Set.unmodifiable(_suspendedRealms);

  /// Closes [realm]'s connection while the app is in the background with nothing needing it,
  /// so the phone can sleep. Unlike [release], it stays known: [resumeSuspended] reconnects it.
  Future<void> suspend(String realm) async {
    if (_connections['session:$realm'] == null) return;
    _log('suspend realm=$realm');
    _suspendedRealms.add(realm);
    await _release(realm, forget: false);
  }

  /// Reconnects the realms [suspend] closed, now the app is back on screen, and returns them.
  /// Without a network they stay suspended, for a later call once it is back.
  Set<String> resumeSuspended() {
    if (!ConnectivityService().hasConnection) return const {};
    final realms = Set.of(_suspendedRealms);
    _suspendedRealms.clear();
    for (final realm in realms) {
      final config = _savedConfigs[realm];
      if (config != null && _connections['session:$realm'] == null) unawaited(_reconnectRealm(config));
    }
    return realms;
  }

  @visibleForTesting
  void cacheConnection(String realm, DesktopConnection connection, {DesktopConnectionConfig? config}) {
    _connections['session:$realm'] = connection;
    if (config != null) _savedConfigs[realm] = config;
    _publishActive();
  }

  final ValueNotifier<Set<String>> reconnectingRealms = ValueNotifier(const {});

  /// The realms with a live desktop session, or one being restored after a
  /// network switch: while any is here, the foreground service keeps it open.
  final ValueNotifier<Set<String>> activeRealms = ValueNotifier(const {});

  void _publishActive() {
    final realms = {
      for (final key in _connections.keys)
        if (key.startsWith('session:')) key.substring('session:'.length),
      ...reconnectingRealms.value,
    };
    if (!setEquals(realms, activeRealms.value)) activeRealms.value = realms;
  }

  /// The realms whose new calls currently take a direct path, so screens can show it.
  final ValueNotifier<Set<String>> directRealms = ValueNotifier(const {});

  /// How often the routine heartbeat checks each desktop: often on screen, where the user sees a
  /// drop, and rarely in the background, where it would only keep the radio awake.
  @visibleForTesting
  static Duration heartbeatInterval({required bool foreground}) =>
      foreground ? const Duration(seconds: 8) : const Duration(seconds: 30);

  static const _heartbeatTimeout = Duration(seconds: 5);
  static const heartbeatMaxMisses = 3;

  static Future<void> checkAgentOnline(Session session, Duration timeout) async {
    try {
      await session.call(DeskconnProcedures.deskconndPing).timeout(timeout);
    } on ApplicationError catch (e) {
      if (!e.toString().contains('no_such_procedure')) return;
      await SessionEncryption.deskconnd(session).keys().timeout(timeout);
    }
  }

  @visibleForTesting
  static bool shouldDropAfterHeartbeatFailure({required bool strict, required bool connected, required int misses}) {
    return strict || !connected || misses >= heartbeatMaxMisses;
  }

  void _recomputeReconnecting() {
    final realms = {
      for (final key in _pendingConnections.keys)
        if (_everConnectedRealms.contains(key) && key.startsWith('session:')) key.substring('session:'.length),
      ..._activeReconnectingRealms,
    };
    if (!setEquals(realms, reconnectingRealms.value)) reconnectingRealms.value = realms;
    _publishActive();
  }

  static const _webRtcDisposeCooldown = Duration(seconds: 3);
  final Map<String, DateTime> _lastWebRtcDisposeAt = {};

  /// Each realm's closes of a session that may hold a WebRTC peer, still running. A managed
  /// session starts its peer as it opens, so it counts whether or not it went direct.
  final Map<String, List<Future<void>>> _pendingWebRtcDisposes = {};

  void _markWebRtcDisposed(String realm, Future<void> disposeFuture) {
    _lastWebRtcDisposeAt[realm] = DateTime.now();
    (_pendingWebRtcDisposes[realm] ??= []).add(disposeFuture);
    disposeFuture.whenComplete(() {
      final pending = _pendingWebRtcDisposes[realm];
      pending?.remove(disposeFuture);
      if (pending != null && pending.isEmpty) _pendingWebRtcDisposes.remove(realm);
    }).ignore();
  }

  Future<void> _awaitWebRtcDisposeCooldown(String realm, {bool capWait = false}) async {
    // A close on a dead network can take its full leave timeout. A managed connect's hub part need
    // not wait it out, its peer negotiation retries; a legacy WebRTC connect waits for every
    // close, as the desktop cannot have two peers from this client at once.
    final pending = List.of(_pendingWebRtcDisposes[realm] ?? const <Future<void>>[]);
    await Future.wait([
      for (final close in pending)
        (capWait ? close.timeout(_disposeWaitLimit, onTimeout: () {}) : close).catchError((_) {}),
    ]);
    final lastDispose = _lastWebRtcDisposeAt[realm];
    if (lastDispose == null) return;
    final remaining = _webRtcDisposeCooldown - DateTime.now().difference(lastDispose);
    if (remaining > Duration.zero) {
      await Future.delayed(remaining);
    }
  }

  void _log(String message) {
    debugPrint('[DesktopSession ${DateTime.now().toIso8601String()}] $message');
  }

  /// The realm's cached connection if its session is up. Unlike [get], which drops a dead one
  /// quietly, it leaves the cache alone; only onDisconnect and the heartbeat report drops.
  DesktopConnection? peek(String realm) {
    final connection = _connections['session:$realm'];
    return connection != null && connection.session.isConnected() ? connection : null;
  }

  DesktopConnection? get(String realm) {
    final key = 'session:$realm';
    final connection = _connections[key];
    if (connection != null && connection.session.isConnected()) {
      _log('cache hit realm=$realm p2p=${connection.isP2P} active=${_connections.length}');
      return connection;
    }
    if (connection != null) {
      _log('cache stale realm=$realm dropping disconnected session');
      unawaited(_dropConnection(key, connection, reason: 'session found disconnected', notify: false));
    }
    return null;
  }

  /// [remember] saves this config as the one to restore after a network
  /// switch. Pass false for fallback attempts (e.g. a routed retry after
  /// WebRTC failed) so they don't replace the caller's preferred transport.
  Future<DesktopConnection> acquire({
    required String realm,
    required String authId,
    required bool webRtcEnabled,
    required String privateKey,
    bool remember = true,
  }) {
    _log('acquire realm=$realm webrtc=$webRtcEnabled');
    return connect(
      realm: realm,
      authId: authId,
      webRtcEnabled: webRtcEnabled,
      privateKey: privateKey,
      remember: remember,
    );
  }

  Future<DesktopConnection> connect({
    required String realm,
    required String authId,
    required bool webRtcEnabled,
    required String privateKey,
    bool remember = true,
  }) {
    _suspendedRealms.remove(realm);
    if (remember) {
      _savedConfigs[realm] = DesktopConnectionConfig(
        realm: realm,
        authId: authId,
        webRtcEnabled: webRtcEnabled,
        privateKey: privateKey,
      );
    }
    return _connectShared(realm: realm, authId: authId, webRtcEnabled: webRtcEnabled, privateKey: privateKey);
  }

  Future<DesktopConnection> _connectShared({
    required String realm,
    required String authId,
    required bool webRtcEnabled,
    required String privateKey,
  }) async {
    final pendingKey = 'session:$realm';
    final pending = _pendingConnections[pendingKey];
    if (pending != null) {
      _log('join pending connect realm=$realm webrtc=$webRtcEnabled');
      return pending;
    }

    final future = _connectInternal(realm: realm, authId: authId, webRtcEnabled: webRtcEnabled, privateKey: privateKey);
    _pendingConnections[pendingKey] = future;
    _recomputeReconnecting();

    try {
      return await future;
    } finally {
      if (_pendingConnections[pendingKey] == future) {
        _pendingConnections.remove(pendingKey);
        _recomputeReconnecting();
      }
    }
  }

  Future<DesktopConnection> _connectInternal({
    required String realm,
    required String authId,
    required bool webRtcEnabled,
    required String privateKey,
  }) async {
    final key = 'session:$realm';
    final existing = _connections[key];
    if (existing != null) {
      try {
        // A live session is shared, even a hub-only one a caller now wants direct: closing it would
        // end what other screens have open on it. It is replaced on its next reconnect.
        if (existing.session.isConnected()) {
          _log('reuse realm=$realm p2p=${existing.isP2P}');
          return existing;
        }
      } catch (_) {}
      await _dropConnection(key, existing, reason: 'cached session disconnected', notify: false);
    }

    final generation = _connectGeneration;
    final connection = await _negotiateConnection(
      realm: realm,
      authId: authId,
      webRtcEnabled: webRtcEnabled,
      privateKey: privateKey,
    );

    // Closed or superseded while negotiating: it must not replace a newer connection.
    if (generation != _connectGeneration || !connection.session.isConnected()) {
      final disposeFuture = connection.dispose();
      if (connection.negotiatesDirect) _markWebRtcDisposed(realm, disposeFuture);
      throw StateError('Session closed while connecting');
    }

    _connections[key] = connection;
    _everConnectedRealms.add(key);
    _publishActive();
    _log('session cached realm=$realm p2p=${connection.isP2P} active=${_connections.length}');

    connection.session.onDisconnect(() {
      unawaited(_dropConnection(key, connection, reason: 'session disconnected'));
    });
    unawaited(_verifyAgent(key, connection));
    // Polled only once cached: the poll stops as soon as its connection is no longer the realm's.
    if (connection.negotiatesDirect) unawaited(followDirectPath(realm, connection));

    return connection;
  }

  Future<DesktopConnection> connectStandalone({
    required String realm,
    required String authId,
    required bool webRtcEnabled,
    required String privateKey,
  }) async {
    // Standalone profiles (the VPN) need raw WebRTC channels, so they negotiate
    // the legacy path; the hub session alone is not enough for them.
    final connection = await _negotiateConnection(
      realm: realm,
      authId: authId,
      webRtcEnabled: webRtcEnabled,
      privateKey: privateKey,
      legacyDirect: webRtcEnabled,
    );
    _standaloneConnections.add(connection);
    _standaloneRealms[connection] = realm;
    return connection;
  }

  Future<void> releaseStandalone(DesktopConnection connection) async {
    _standaloneConnections.remove(connection);
    final disposeFuture = connection.dispose();
    final realm = _standaloneRealms[connection];
    if (connection.webRtcSession != null && realm != null) _markWebRtcDisposed(realm, disposeFuture);
    await disposeFuture;
  }

  Future<DesktopConnection> _negotiateConnection({
    required String realm,
    required String authId,
    required bool webRtcEnabled,
    required String privateKey,
    bool legacyDirect = false,
  }) async {
    final willUseWebRtc = webRtcEnabled || kForceWebRtcOnly;

    if (willUseWebRtc && kForceWebRtcOnly && _noWebRtcSupportRealms.contains(realm)) {
      _log('connect skipped realm=$realm reason=known_no_webrtc_support');
      throw Exception('wamp.error.no_such_procedure (cached: desktop agent does not support WebRTC)');
    }

    _log('connect start realm=$realm webrtcPreferred=$webRtcEnabled legacy=$legacyDirect');

    // A session asking for a direct path starts negotiating as it opens, so it waits out the
    // desktop's teardown of the previous peer first.
    final managedDirect = willUseWebRtc && !legacyDirect;
    if (managedDirect) await _awaitWebRtcDisposeCooldown(realm, capWait: true);

    final standalone = StandaloneLogin.active;
    final signalingSession = standalone != null
        ? await standalone.connect(realm, direct: managedDirect)
        : await WampClient().connectCryptoSignWithSerializer(
            authId: authId,
            privateKey: privateKey,
            realm: realm,
            serializer: MsgPackSerializer(),
            direct: managedDirect,
          );

    if (legacyDirect && willUseWebRtc) {
      return _negotiateLegacyDirect(realm, authId, privateKey, signalingSession, standalone);
    }

    if (!willUseWebRtc) {
      return DesktopConnection(session: signalingSession, isP2P: false);
    }

    await _requireAgentOnline(realm, signalingSession);

    // The hub session is usable as soon as it connects: negotiation to a direct
    // path runs in the background and new calls use the hub until it is up.
    final connection = DesktopConnection(session: signalingSession, isP2P: false, negotiatesDirect: true);
    _log('connect success realm=$realm transport=hub (direct negotiating)');
    return connection;
  }

  /// The VPN rides raw WebRTC data channels, which the managed peer does not
  /// expose, so it keeps the legacy signaling until that is available.
  Future<DesktopConnection> _negotiateLegacyDirect(
    String realm,
    String authId,
    String privateKey,
    Session signalingSession,
    StandaloneLogin? standalone,
  ) async {
    await _requireAgentOnline(realm, signalingSession);
    await _awaitWebRtcDisposeCooldown(realm);

    try {
      final config = web_rtc.ClientConfig(
        realm: realm,
        procedureWebRTCOffer: DeskconnProcedures.webrtcOffer,
        topicAnswererOnCandidate: DeskconnProcedures.webrtcAnswererOnCandidate,
        topicOffererOnCandidate: DeskconnProcedures.webrtcOffererOnCandidate,
        iceServers: [
          {'urls': 'stun:stun.l.google.com:19302'},
        ],
        serializer: MsgPackSerializer(),
        session: signalingSession,
        authenticator: standalone?.authenticator ?? CryptoSignAuthenticator(authId, privateKey),
      );

      final connection = await web_rtc.connectWAMP(config);
      _log('connect success realm=$realm transport=webrtc (legacy)');
      return DesktopConnection(session: connection.session, isP2P: true, webRtcSession: connection);
    } catch (e) {
      _log('connect failed realm=$realm webrtc_failed=$e');
      _markWebRtcDisposed(realm, Future<void>.value());
      try {
        await signalingSession.close();
      } catch (_) {}
      if (e.toString().contains('wamp.error.no_such_procedure')) {
        _noWebRtcSupportRealms.add(realm);
      }
      rethrow;
    }
  }

  /// Bumped whenever a cached connection's [DesktopConnection.isAgentOnline]
  /// changes, so status UIs refresh for connections other screens opened.
  final ValueNotifier<int> agentStatusRevision = ValueNotifier(0);

  void _setAgentOnline(DesktopConnection connection, bool online) {
    if (connection.isAgentOnline == online) return;
    connection.isAgentOnline = online;
    agentStatusRevision.value++;
  }

  Future<void> _verifyAgent(String key, DesktopConnection connection) async {
    if (connection.isAgentOnline) return;
    try {
      await checkAgentOnline(connection.session, const Duration(seconds: 5));
      if (_connections[key] == connection) _setAgentOnline(connection, true);
    } catch (_) {}
  }

  /// Closes [session] and fails when the desktop agent answers that it is offline.
  Future<void> _requireAgentOnline(String realm, Session session) async {
    try {
      await checkAgentOnline(session, const Duration(seconds: 4));
    } on ApplicationError catch (e) {
      _log('connect failed realm=$realm agent_offline=$e');
      try {
        await session.close();
      } catch (_) {}
      rethrow;
    } catch (_) {}
  }

  static const _disposeWaitLimit = Duration(seconds: 2);
  static const _directPollInterval = Duration(seconds: 2);
  static const _directUnsupportedRecheck = Duration(seconds: 30);

  Completer<void> _directWake = Completer();

  /// Has every direct-path poll check again now: after a network change, a return to the screen,
  /// or a connection ending, whose poll then stops.
  void _wakeDirectPolls() {
    final wake = _directWake;
    _directWake = Completer();
    wake.complete();
  }

  /// Waits [_directPollInterval], or less if woken. While the app is in the background it waits
  /// on until the app is back on screen, as nobody sees the path there, unless [connection] has
  /// ended meanwhile.
  Future<void> _nextDirectPoll(String key, DesktopConnection connection) async {
    await Future.any([Future<void>.delayed(_directPollInterval), _directWake.future]);
    while (!AppForeground.instance.isForeground.value &&
        _connections[key] == connection &&
        connection.session.isConnected()) {
      await _directWake.future;
    }
  }

  /// Follows the managed direct path while the hub session stays usable, so the
  /// P2P indicator reflects the path new calls actually take.
  @visibleForTesting
  Future<void> followDirectPath(String realm, DesktopConnection connection) async {
    final key = 'session:$realm';
    var wasDirect = false;
    DateTime? unsupportedSince;
    try {
      while (connection.session.isConnected()) {
        // A released connection owns nothing: stop instead of reporting for its realm.
        if (_connections[key] != connection) return;
        final ConnectionPath path;
        try {
          path = await connection.session.path().timeout(_directPollInterval);
        } catch (e) {
          // One failed poll is not the end of the path: try again while the session lives.
          _log('direct poll failed realm=$realm error=$e');
          await _nextDirectPoll(key, connection);
          continue;
        }
        if (_connections[key] != connection) return;
        final direct = path == ConnectionPath.direct;
        if (direct && !wasDirect) {
          _log('direct path up realm=$realm');
        } else if (!direct && wasDirect) {
          _log('direct path down realm=$realm path=$path');
        }
        connection.isP2P = direct;
        _setDirect(realm, direct);
        wasDirect = direct;

        // The desktop may only be restarting, and the peer keeps retrying: keep following the
        // path, and ask again why direct failed only now and then.
        final now = DateTime.now();
        if (!direct && (unsupportedSince == null || now.difference(unsupportedSince) >= _directUnsupportedRecheck)) {
          final error = await connection.session
              .directError()
              .timeout(_directPollInterval)
              .catchError((Object _) => null);
          if (isDirectUnsupported(error)) {
            if (unsupportedSince == null) _log('direct unsupported for now realm=$realm');
            unsupportedSince = now;
          } else {
            unsupportedSince = null;
          }
        }
        await _nextDirectPoll(key, connection);
      }
    } catch (e) {
      _log('direct poll failed realm=$realm error=$e');
    } finally {
      if (_connections[key] == connection) {
        connection.isP2P = false;
        _setDirect(realm, false);
      }
    }
  }

  void _setDirect(String realm, bool direct) {
    final current = directRealms.value;
    if (current.contains(realm) == direct) return;
    directRealms.value = direct ? {...current, realm} : ({...current}..remove(realm));
  }

  /// Whether a direct failure means this desktop never supports direct paths.
  static bool isDirectUnsupported(String? error) => error != null && error.contains('no_such_procedure');

  Future<void> verifyConnections() => _runHeartbeat(strict: true);

  /// Raised by [reconnectAll], so that attempts it superseded don't cache their connection.
  int _connectGeneration = 0;

  /// The machines still in use, including those whose reconnect attempts gave up.
  Iterable<String> get _restorableRealms => _savedConfigs.keys.where(
    (realm) => _everConnectedRealms.contains('session:$realm') && !_suspendedRealms.contains(realm),
  );

  /// Reconnects the machines in use that are offline, and leaves live ones alone.
  Future<void> reconnectDropped() => Future.wait([
    for (final realm in _restorableRealms.toList())
      if (peek(realm) == null && !_activeReconnectingRealms.contains(realm)) _reconnectRealm(_savedConfigs[realm]!),
  ]);

  /// Reconnects the machines in use after their cloud sessions were closed to change protocol.
  Future<void> reconnectAll() async {
    String realmOf(String key) => key.substring('session:'.length);
    final configs = [
      for (final realm in {
        ..._connections.keys.map(realmOf),
        ..._pendingConnections.keys.map(realmOf),
        ..._activeReconnectingRealms,
        ..._restorableRealms,
      })
        ?_savedConfigs[realm],
    ];
    // Attempts over the previous protocol can only fail. Joining one would look like a WebRTC
    // failure and reconnect the machine without a direct path.
    _connectGeneration++;
    _pendingConnections.clear();
    _activeReconnectingRealms.addAll(configs.map((config) => config.realm));
    _recomputeReconnecting();

    for (final entry in _connections.entries.toList()) {
      await _dropConnection(entry.key, entry.value, reason: 'protocol changed');
    }
    await Future.wait(configs.map(_reconnectRealm));
  }

  Future<void> _handleNetworkChanged() async {
    final realmsToReconnect = <String>{
      for (final key in _connections.keys)
        if (key.startsWith('session:')) key.substring('session:'.length),
      for (final key in _pendingConnections.keys)
        if (key.startsWith('session:')) key.substring('session:'.length),
      ..._restorableRealms,
    };

    if (realmsToReconnect.isNotEmpty) {
      _activeReconnectingRealms.addAll(realmsToReconnect);
      _recomputeReconnecting();
    }

    await _runHeartbeat(strict: true);

    for (final realm in realmsToReconnect) {
      final key = 'session:$realm';
      final conn = _connections[key];
      if (conn != null && !conn.session.isConnected()) {
        await _dropConnection(key, conn, reason: 'network changed');
      }
    }

    if (ConnectivityService().hasConnection) {
      for (final realm in realmsToReconnect) {
        final config = _savedConfigs[realm];
        if (config != null) {
          unawaited(_reconnectRealm(config));
        } else {
          _activeReconnectingRealms.remove(realm);
          _recomputeReconnecting();
        }
      }
    } else {
      _activeReconnectingRealms.clear();
      _recomputeReconnecting();
    }
  }

  Future<DesktopConnection?> _reconnectRealm(DesktopConnectionConfig config) async {
    final realm = config.realm;
    _log('reconnecting realm=$realm after network change');
    _activeReconnectingRealms.add(realm);
    _recomputeReconnecting();
    final generation = (_reconnectGeneration[realm] ?? 0) + 1;
    _reconnectGeneration[realm] = generation;
    final startedAt = DateTime.now();

    // Released while the reconnect was running: the user no longer uses it.
    bool stillWanted() => _savedConfigs[realm] != null && _reconnectGeneration[realm] == generation;

    Future<DesktopConnection?> tryConnect(bool webRtcEnabled) async {
      DesktopConnection? candidate;
      try {
        candidate = await _connectShared(
          realm: realm,
          authId: config.authId,
          webRtcEnabled: webRtcEnabled,
          privateKey: config.privateKey,
        );
        await checkAgentOnline(candidate.session, const Duration(seconds: 5));
        _setAgentOnline(candidate, true);
        return candidate;
      } catch (e) {
        _log('reconnect attempt failed realm=$realm webrtc=$webRtcEnabled: $e');
        // The session came up but the agent didn't answer: drop it so the
        // next attempt negotiates a fresh one instead of reusing it.
        if (candidate != null && _connections['session:$realm'] == candidate) {
          await _release(realm, forget: false);
        }
        return null;
      }
    }

    DesktopConnection? connection;
    try {
      for (var attempt = 0; attempt < 3; attempt++) {
        if (!ConnectivityService().hasConnection || !stillWanted()) break;
        if (attempt > 0) {
          await Future.delayed(Duration(milliseconds: 500 * (1 << (attempt - 1))));
          if (!stillWanted()) break;
        }
        connection = await tryConnect(config.webRtcEnabled);
        if (connection == null && attempt == 0 && config.webRtcEnabled && !kForceWebRtcOnly && stillWanted()) {
          connection = await tryConnect(false);
          if (connection != null) _log('reconnect fallback to routed success realm=$realm');
        }
        if (connection != null) {
          _log('reconnect success realm=$realm p2p=${connection.isP2P}');
          break;
        }
      }
      if (connection != null && _savedConfigs[realm] == null) {
        _log('reconnect finished after release realm=$realm; closing');
        await _release(realm, forget: false);
        connection = null;
      }
    } finally {
      final remaining = _minReconnectingVisible - DateTime.now().difference(startedAt);
      if (remaining > Duration.zero) await Future.delayed(remaining);
      // A newer network change may have started another reconnect meanwhile;
      // leave its reconnecting state alone.
      if (_reconnectGeneration[realm] == generation) {
        _activeReconnectingRealms.remove(realm);
        _recomputeReconnecting();
      }
    }
    return connection;
  }

  Future<void>? _heartbeatRun;
  Future<void>? _strictHeartbeatFollowUp;
  final Expando<int> _heartbeatMisses = Expando();

  /// Joins a running pass. A strict request made while a lenient pass is
  /// running waits for it and then runs its own strict pass, so callers
  /// (e.g. a network switch) only continue once sessions are verified.
  Future<void> _runHeartbeat({bool strict = false}) {
    final running = _heartbeatRun;
    if (running != null) {
      if (!strict) return running;
      return _strictHeartbeatFollowUp ??= running.then((_) {
        _strictHeartbeatFollowUp = null;
        return _runHeartbeat(strict: true);
      });
    }
    final run = _heartbeatPass(strict).whenComplete(() => _heartbeatRun = null);
    _heartbeatRun = run;
    return run;
  }

  Future<void> _heartbeatPass(bool strict) async {
    final entries = _connections.entries.toList(growable: false);
    for (final entry in entries) {
      final key = entry.key;
      final connection = entry.value;
      if (_connections[key] != connection) continue;
      try {
        await connection.session.call(DeskconnProcedures.deskconndPing).timeout(_heartbeatTimeout);
        _heartbeatMisses[connection] = null;
        if (_connections[key] == connection) _setAgentOnline(connection, true);
      } on ApplicationError {
        _heartbeatMisses[connection] = null;
      } catch (e) {
        if (_connections[key] != connection) continue;
        final misses = (_heartbeatMisses[connection] ?? 0) + 1;
        _heartbeatMisses[connection] = misses;
        final connected = connection.session.isConnected();
        _log('heartbeat failed key=$key strict=$strict connected=$connected misses=$misses error=$e');
        if (shouldDropAfterHeartbeatFailure(strict: strict, connected: connected, misses: misses)) {
          await _dropConnection(key, connection, reason: strict ? 'network changed' : 'heartbeat failed');
        }
      }
    }
  }

  Future<void> _dropConnection(
    String key,
    DesktopConnection connection, {
    required String reason,
    bool notify = true,
  }) async {
    if (_connections[key] != connection) return;
    _connections.remove(key);
    _publishActive();
    _wakeDirectPolls();
    final realm = key.startsWith('session:') ? key.substring('session:'.length) : key;
    _log('$reason realm=$realm p2p=${connection.isP2P} active=${_connections.length}');
    _setAgentOnline(connection, false);
    final hadDirect = connection.webRtcSession != null || connection.negotiatesDirect;
    connection.isP2P = false;
    _setDirect(realm, false);
    final disposeFuture = connection.dispose();
    if (hadDirect) _markWebRtcDisposed(realm, disposeFuture);
    unawaited(disposeFuture);
    if (notify) _disconnects.add(realm);
  }

  /// Closes the realm's session and forgets it, so later network switches
  /// don't reconnect a desktop the user has left, released or removed.
  Future<void> release(String realm) {
    _suspendedRealms.remove(realm);
    return _release(realm, forget: true);
  }

  Future<void> _release(String realm, {required bool forget}) async {
    final key = 'session:$realm';
    if (forget) {
      _savedConfigs.remove(realm);
      _everConnectedRealms.remove(key);
    }
    final connection = _connections.remove(key);
    _publishActive();
    if (connection != null) {
      _wakeDirectPolls();
      _log('release realm=$realm p2p=${connection.isP2P} remaining=${_connections.length}');
      _setAgentOnline(connection, false);
      final hadDirect = connection.webRtcSession != null || connection.negotiatesDirect;
      connection.isP2P = false;
      _setDirect(realm, false);
      final disposeFuture = connection.dispose();
      if (hadDirect) _markWebRtcDisposed(realm, disposeFuture);
      unawaited(disposeFuture);
      return;
    }

    final pending = _pendingConnections[key];
    if (pending != null) {
      _log('release realm=$realm pending=true');
      unawaited(
        pending.then((pendingConnection) async {
          // Already dropped (and disposed) by the time it connected: nothing is left to release.
          if (_connections[key] != pendingConnection) return;
          _connections.remove(key);
          _publishActive();
          pendingConnection.isAgentOnline = false;
          pendingConnection.isP2P = false;
          _setDirect(realm, false);
          final disposeFuture = pendingConnection.dispose();
          if (pendingConnection.webRtcSession != null || pendingConnection.negotiatesDirect) {
            _markWebRtcDisposed(realm, disposeFuture);
          }
          unawaited(disposeFuture);
        }, onError: (_) {}),
      );
      return;
    }

    _log('release realm=$realm skipped=no_session');
  }

  bool isDeadSessionError(Session session, Object error) {
    return !(session.isConnected() && error is! TimeoutException);
  }

  Future<DesktopConnection> reacquire({
    required String realm,
    required String authId,
    required String privateKey,
    required bool webRtcEnabled,
  }) async {
    await release(realm);
    return acquire(realm: realm, authId: authId, privateKey: privateKey, webRtcEnabled: webRtcEnabled);
  }

  Future<void> invalidateAll() async {
    final realms = _connections.keys
        .map((key) => key.startsWith('session:') ? key.substring('session:'.length) : key)
        .toList(growable: false);
    for (final realm in realms) {
      await release(realm);
    }
    final standalones = List<DesktopConnection>.of(_standaloneConnections);
    _standaloneConnections.clear();
    for (final connection in standalones) {
      final disposeFuture = connection.dispose();
      final realm = _standaloneRealms[connection];
      if (connection.webRtcSession != null && realm != null) _markWebRtcDisposed(realm, disposeFuture);
      // One failing close must not leave the rest, or the caches below, behind.
      await disposeFuture.catchError((_) {});
    }
    _noWebRtcSupportRealms.clear();
    _everConnectedRealms.clear();
    _savedConfigs.clear();
    _activeReconnectingRealms.clear();
    _reconnectGeneration.clear();
    directRealms.value = const {};
  }
}
