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
  bool isAgentOnline = false;

  FileExplorerController? explorerController;

  FileStreamServer? _fileStreamServer;

  FileStreamServer get fileStreamServer {
    return _fileStreamServer ??= FileStreamServer(FileStreamService(session));
  }

  FileStreamService get fileStreamService => fileStreamServer.service;

  DesktopConnection({required this.session, required this.isP2P, this.webRtcSession});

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

class DesktopConnectionManager {
  static final DesktopConnectionManager _instance = DesktopConnectionManager._();
  factory DesktopConnectionManager() => _instance;
  DesktopConnectionManager._() {
    ConnectivityService().onNetworkChanged.listen((_) => _handleNetworkChanged());
    ConnectivityService().onConnectivityProbe.listen((_) => unawaited(_runHeartbeat()));
    Timer.periodic(_heartbeatInterval, (_) => unawaited(_runHeartbeat()));
  }

  final Map<String, DesktopConnection> _connections = {};
  final Map<String, Future<DesktopConnection>> _pendingConnections = {};
  final Set<String> _noWebRtcSupportRealms = {};
  final Set<String> _everConnectedRealms = {};
  final Map<String, int> _webRtcFailureCount = {};
  final Set<DesktopConnection> _standaloneConnections = {};
  final Expando<String> _standaloneRealms = Expando();
  final StreamController<String> _disconnects = StreamController.broadcast();

  /// The realms whose online connection was dropped or released, so screens can show it and connect again.
  Stream<String> get disconnects => _disconnects.stream;

  @visibleForTesting
  void cacheConnection(String realm, DesktopConnection connection) => _connections['session:$realm'] = connection;

  final ValueNotifier<Set<String>> reconnectingRealms = ValueNotifier(const {});

  static const _heartbeatInterval = Duration(seconds: 8);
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
        if (_everConnectedRealms.contains(key)) key.substring('session:'.length),
    };
    if (!setEquals(realms, reconnectingRealms.value)) reconnectingRealms.value = realms;
  }

  static const _webRtcDisposeCooldown = Duration(seconds: 3);
  final Map<String, DateTime> _lastWebRtcDisposeAt = {};
  final Map<String, Future<void>> _pendingWebRtcDispose = {};

  void _markWebRtcDisposed(String realm, Future<void> disposeFuture) {
    _lastWebRtcDisposeAt[realm] = DateTime.now();
    _pendingWebRtcDispose[realm] = disposeFuture;
  }

  Future<void> _awaitWebRtcDisposeCooldown(String realm) async {
    final pending = _pendingWebRtcDispose[realm];
    if (pending != null) {
      await pending.catchError((_) {});
    }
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

  DesktopConnection? get(String realm) {
    final key = 'session:$realm';
    final connection = _connections[key];
    if (connection != null && connection.session.isConnected()) {
      _log('cache hit realm=$realm p2p=${connection.isP2P} active=${_connections.length}');
      return connection;
    }
    if (connection != null) {
      _log('cache stale realm=$realm removing disconnected session');
    }
    _connections.remove(key);
    return null;
  }

  Future<DesktopConnection> acquire({
    required String realm,
    required String authId,
    required bool webRtcEnabled,
    required String privateKey,
  }) {
    _log('acquire realm=$realm webrtc=$webRtcEnabled');
    return connect(realm: realm, authId: authId, webRtcEnabled: webRtcEnabled, privateKey: privateKey);
  }

  Future<DesktopConnection> connect({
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
        if (existing.session.isConnected()) {
          _log('reuse realm=$realm p2p=${existing.isP2P}');
          return existing;
        }
      } catch (_) {}
      _log('dropping disconnected cached session realm=$realm');
      await release(realm);
    }

    final connection = await _negotiateConnection(
      realm: realm,
      authId: authId,
      webRtcEnabled: webRtcEnabled,
      privateKey: privateKey,
    );

    _connections[key] = connection;
    _everConnectedRealms.add(key);
    _log('session cached realm=$realm p2p=${connection.isP2P} active=${_connections.length}');

    connection.session.onDisconnect(() {
      unawaited(_dropConnection(key, connection, reason: 'session disconnected'));
    });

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
    if (connection.isP2P && realm != null) _markWebRtcDisposed(realm, disposeFuture);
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

    final standalone = StandaloneLogin.active;
    final signalingSession = standalone != null
        ? await standalone.connect(realm, direct: willUseWebRtc && !legacyDirect)
        : await WampClient().connectCryptoSignWithSerializer(
            authId: authId,
            privateKey: privateKey,
            realm: realm,
            serializer: CBORSerializer(),
            direct: willUseWebRtc && !legacyDirect,
          );

    if (legacyDirect && willUseWebRtc) {
      return _negotiateLegacyDirect(realm, authId, privateKey, signalingSession, standalone);
    }

    if (!willUseWebRtc) {
      return DesktopConnection(session: signalingSession, isP2P: false);
    }

    // The hub session is usable as soon as it connects: negotiation to a direct
    // path runs in the background and new calls use the hub until it is up.
    unawaited(_checkAgentOnlineInBackground(realm, signalingSession));

    final connection = DesktopConnection(session: signalingSession, isP2P: false);
    unawaited(_negotiateDirectPath(realm, connection));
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
    try {
      await checkAgentOnline(signalingSession, const Duration(seconds: 4));
    } on ApplicationError catch (e) {
      _log('connect failed realm=$realm agent_offline=$e');
      try {
        await signalingSession.close();
      } catch (_) {}
      rethrow;
    } catch (_) {}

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
        serializer: CBORSerializer(),
        session: signalingSession,
        authenticator: standalone?.authenticator ?? CryptoSignAuthenticator(authId, privateKey),
      );

      final connection = await web_rtc.connectWAMP(config);
      _webRtcFailureCount.remove(realm);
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

  Future<void> _checkAgentOnlineInBackground(String realm, Session session) async {
    try {
      await checkAgentOnline(session, const Duration(seconds: 4));
    } catch (e) {
      _log('agent online check failed realm=$realm error=$e');
    }
  }

  static const _directPollInterval = Duration(seconds: 2);

  /// Follows the managed direct path while the hub session stays usable, so the
  /// P2P indicator reflects the path new calls actually take.
  Future<void> _negotiateDirectPath(String realm, DesktopConnection connection) async {
    await _awaitWebRtcDisposeCooldown(realm);
    var wasDirect = false;
    while (connection.session.isConnected()) {
      final path = await connection.session.path();
      final next = nextDirectState(path: path, wasDirect: wasDirect);
      if (next.direct && !wasDirect) {
        _webRtcFailureCount.remove(realm);
        _log('direct path up realm=$realm');
      } else if (!next.direct && wasDirect) {
        _log('direct path down realm=$realm path=$path');
      }
      connection.isP2P = next.direct;
      wasDirect = next.direct;

      if (!next.direct) {
        final error = await connection.session.directError();
        if (isDirectUnsupported(error)) {
          _noWebRtcSupportRealms.add(realm);
          _log('direct unsupported realm=$realm');
          return;
        }
      }
      if (next.stop) return;
      await Future<void>.delayed(_directPollInterval);
    }
  }

  /// What a polled path means for the connection: whether new calls go direct.
  static ({bool direct, bool stop}) nextDirectState({required ConnectionPath path, required bool wasDirect}) {
    return switch (path) {
      ConnectionPath.direct => (direct: true, stop: false),
      ConnectionPath.routed => (direct: false, stop: false),
      ConnectionPath.closed => (direct: false, stop: true),
    };
  }

  /// Whether a direct failure means this desktop never supports direct paths.
  static bool isDirectUnsupported(String? error) => error != null && error.contains('no_such_procedure');

  Future<void> verifyConnections() => _runHeartbeat(strict: true);

  Future<void> _handleNetworkChanged() async {
    _webRtcFailureCount.clear();
    await _runHeartbeat(strict: true);
  }

  bool _heartbeatRunning = false;
  bool _strictHeartbeatPending = false;
  final Expando<int> _heartbeatMisses = Expando();

  Future<void> _runHeartbeat({bool strict = false}) async {
    if (_heartbeatRunning) {
      if (strict) _strictHeartbeatPending = true;
      return;
    }
    _heartbeatRunning = true;
    try {
      final entries = _connections.entries.toList(growable: false);
      for (final entry in entries) {
        final key = entry.key;
        final connection = entry.value;
        if (_connections[key] != connection) continue;
        try {
          await connection.session.call(DeskconnProcedures.deskconndPing).timeout(_heartbeatTimeout);
          _heartbeatMisses[connection] = null;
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
    } finally {
      _heartbeatRunning = false;
      if (_strictHeartbeatPending) {
        _strictHeartbeatPending = false;
        unawaited(_runHeartbeat(strict: true));
      }
    }
  }

  Future<void> _dropConnection(String key, DesktopConnection connection, {required String reason}) async {
    if (_connections[key] != connection) return;
    _connections.remove(key);
    final realm = key.startsWith('session:') ? key.substring('session:'.length) : key;
    _log('$reason realm=$realm p2p=${connection.isP2P} active=${_connections.length}');
    connection.isAgentOnline = false;
    final disposeFuture = connection.dispose();
    if (connection.isP2P) _markWebRtcDisposed(realm, disposeFuture);
    unawaited(disposeFuture);
    _disconnects.add(realm);
  }

  Future<void> release(String realm) async {
    final key = 'session:$realm';
    final connection = _connections.remove(key);
    if (connection != null) {
      _log('release realm=$realm p2p=${connection.isP2P} remaining=${_connections.length}');
      final wasOnline = connection.isAgentOnline;
      connection.isAgentOnline = false;
      final disposeFuture = connection.dispose();
      if (connection.isP2P) _markWebRtcDisposed(realm, disposeFuture);
      unawaited(disposeFuture);
      if (wasOnline) _disconnects.add(realm);
      return;
    }

    final pending = _pendingConnections[key];
    if (pending != null) {
      _log('release realm=$realm pending=true');
      unawaited(
        pending.then((pendingConnection) async {
          if (_connections[key] == pendingConnection) _connections.remove(key);
          final disposeFuture = pendingConnection.dispose();
          if (pendingConnection.isP2P) _markWebRtcDisposed(realm, disposeFuture);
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
      await connection.dispose();
    }
    _noWebRtcSupportRealms.clear();
    _webRtcFailureCount.clear();
    _everConnectedRealms.clear();
  }
}
