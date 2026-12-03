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
  final bool isP2P;
  final web_rtc.WebRTCSession? webRtcSession;
  bool isAgentOnline = false;

  FileExplorerController? explorerController;

  void Function()? onDisconnected;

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
  final Map<String, DesktopConnectionConfig> _savedConfigs = {};
  final Set<String> _activeReconnectingRealms = {};
  final Map<String, int> _reconnectGeneration = {};

  /// A reconnect after a network switch often completes in a few ms (the
  /// session survives the handover), which is faster than a frame, so the UI
  /// would never show "Connecting…". Hold the reconnecting state at least
  /// this long so the switch is visible.
  static const _minReconnectingVisible = Duration(milliseconds: 1000);

  @visibleForTesting
  void cacheConnection(String realm, DesktopConnection connection) => _connections['session:$realm'] = connection;

  final ValueNotifier<Set<String>> reconnectingRealms = ValueNotifier(const {});

  static const _webRtcFailureFallbackThreshold = 2;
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
        if (_everConnectedRealms.contains(key) && key.startsWith('session:')) key.substring('session:'.length),
      ..._activeReconnectingRealms,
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
        if (existing.session.isConnected()) {
          _log('reuse realm=$realm p2p=${existing.isP2P}');
          return existing;
        }
      } catch (_) {}
      _log('dropping disconnected cached session realm=$realm');
      await _release(realm, forget: false);
    }

    DesktopConnection connection;
    try {
      connection = await _negotiateConnection(
        realm: realm,
        authId: authId,
        webRtcEnabled: webRtcEnabled,
        privateKey: privateKey,
      );
    } catch (e) {
      if (webRtcEnabled && !kForceWebRtcOnly) {
        final failures = (_webRtcFailureCount[realm] ?? 0) + 1;
        _webRtcFailureCount[realm] = failures;
        if (failures >= _webRtcFailureFallbackThreshold) {
          _log('falling back to routed realm=$realm after $failures consecutive webrtc failures');
          return _connectInternal(realm: realm, authId: authId, webRtcEnabled: false, privateKey: privateKey);
        }
      }
      rethrow;
    }

    _connections[key] = connection;
    _everConnectedRealms.add(key);
    _log('session cached realm=$realm p2p=${connection.isP2P} active=${_connections.length}');

    connection.session.onDisconnect(() {
      unawaited(_dropConnection(key, connection, reason: 'session disconnected'));
    });
    unawaited(_verifyAgent(key, connection));

    return connection;
  }

  Future<DesktopConnection> connectStandalone({
    required String realm,
    required String authId,
    required bool webRtcEnabled,
    required String privateKey,
  }) async {
    final connection = await _negotiateConnection(
      realm: realm,
      authId: authId,
      webRtcEnabled: webRtcEnabled,
      privateKey: privateKey,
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
  }) async {
    final willUseWebRtc = webRtcEnabled || kForceWebRtcOnly;

    if (willUseWebRtc && kForceWebRtcOnly && _noWebRtcSupportRealms.contains(realm)) {
      _log('connect skipped realm=$realm reason=known_no_webrtc_support');
      throw Exception('wamp.error.no_such_procedure (cached: desktop agent does not support WebRTC)');
    }

    _log('connect start realm=$realm webrtcPreferred=$webRtcEnabled');

    final standalone = StandaloneLogin.active;
    final signalingSession = standalone != null
        ? await standalone.connect(realm)
        : await WampClient().connectCryptoSignWithSerializer(
            authId: authId,
            privateKey: privateKey,
            realm: realm,
            serializer: CBORSerializer(),
          );

    if (!willUseWebRtc) {
      return DesktopConnection(session: signalingSession, isP2P: false);
    }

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
      _log('connect success realm=$realm transport=webrtc');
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

  Future<void> verifyConnections() => _runHeartbeat(strict: true);

  Future<void> _handleNetworkChanged() async {
    _webRtcFailureCount.clear();

    final realmsToReconnect = <String>{
      for (final key in _connections.keys)
        if (key.startsWith('session:')) key.substring('session:'.length),
      for (final key in _pendingConnections.keys)
        if (key.startsWith('session:')) key.substring('session:'.length),
      for (final realm in _savedConfigs.keys)
        if (_everConnectedRealms.contains('session:$realm')) realm,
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

  Future<void> _dropConnection(String key, DesktopConnection connection, {required String reason}) async {
    if (_connections[key] != connection) return;
    _connections.remove(key);
    final realm = key.startsWith('session:') ? key.substring('session:'.length) : key;
    _log('$reason realm=$realm p2p=${connection.isP2P} active=${_connections.length}');
    _setAgentOnline(connection, false);
    final disposeFuture = connection.dispose();
    if (connection.isP2P) _markWebRtcDisposed(realm, disposeFuture);
    unawaited(disposeFuture);
    connection.onDisconnected?.call();
  }

  /// Closes the realm's session and forgets it, so later network switches
  /// don't reconnect a desktop the user has left, released or removed.
  Future<void> release(String realm) => _release(realm, forget: true);

  Future<void> _release(String realm, {required bool forget}) async {
    final key = 'session:$realm';
    if (forget) {
      _savedConfigs.remove(realm);
      _everConnectedRealms.remove(key);
    }
    final connection = _connections.remove(key);
    if (connection != null) {
      _log('release realm=$realm p2p=${connection.isP2P} remaining=${_connections.length}');
      _setAgentOnline(connection, false);
      final disposeFuture = connection.dispose();
      if (connection.isP2P) _markWebRtcDisposed(realm, disposeFuture);
      unawaited(disposeFuture);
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
    _savedConfigs.clear();
    _activeReconnectingRealms.clear();
    _reconnectGeneration.clear();
  }
}
