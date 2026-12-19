import 'dart:async';

import 'package:deskconn_mobile_app/core/constants.dart';
import 'package:deskconn_mobile_app/core/network/connectivity_service.dart';
import 'package:flutter/foundation.dart';
import 'package:deskconn_mobile_app/core/wamp/core_client.dart';

class QUICConnectionManager {
  static final _instance = QUICConnectionManager._();

  factory QUICConnectionManager() => _instance;

  QUICConnectionManager._() {
    ConnectivityService().onNetworkChanged.listen((_) => _handleNetworkChanged());
  }

  QUICSession? _root;
  Future<QUICSession>? _connecting;
  final Map<String, QUICSession> _dedicated = {};

  void _handleNetworkChanged() {
    final root = _root;
    _root = null;
    _connecting = null;
    if (root != null) {
      unawaited(root.close());
    }
    final dedicated = _dedicated.values.toList();
    _dedicated.clear();
    for (final session in dedicated) {
      unawaited(session.close());
    }
  }

  Future<Session> openSession(String realm, QUICDialerConfig config) async {
    final root = _root;
    if (root != null && root.isConnected()) {
      try {
        return await _openRealmSession(root, realm, config);
      } catch (e) {
        // A realm-level failure (auth rejected, open timed out) leaves the
        // shared root healthy: surface it instead of dropping the account
        // session and every other realm. Only a dead transport warrants a
        // new root.
        if (root.isConnected()) rethrow;
        if (_root == root) {
          _root = null;
          unawaited(root.close());
        }
      }
    }

    final newRoot = await _connectRoot(realm, config);
    return _openRealmSession(newRoot, realm, config);
  }

  Future<Session> _openRealmSession(QUICSession root, String realm, QUICDialerConfig config) {
    return root
        .openSession(realm, config)
        .timeout(
          const Duration(seconds: 15),
          onTimeout: () => throw TimeoutException('WAMP session open did not complete', const Duration(seconds: 15)),
        );
  }

  static QUICDialerConfig _withoutDirect(QUICDialerConfig config) => config.direct == null
      ? config
      : QUICDialerConfig(
          authenticator: config.authenticator,
          serializer: config.serializer,
          keepAliveInterval: config.keepAliveInterval,
        );

  // Coalesces concurrent callers into a single in-flight connect instead of
  // racing separate connectQUIC() calls, whose last-writer-wins assignment
  // to _root would silently orphan whichever session lost the race.
  Future<QUICSession> _connectRoot(String realm, QUICDialerConfig config) {
    final existing = _connecting;
    if (existing != null) return existing;
    late final Future<QUICSession> attempt;
    attempt = () async {
      try {
        final newRoot = await _withRetry(
          // The root is shared: only the realm sessions opened on it negotiate a direct path.
          () => connectQUIC(DeskconnConfig.quicAddr, realm, _withoutDirect(config)).timeout(
            const Duration(seconds: 15),
            onTimeout: () => throw TimeoutException('QUIC root connect did not complete', const Duration(seconds: 15)),
          ),
        );
        // A network change abandoned this attempt while it was dialling:
        // don't let the stale root replace whatever a newer attempt produces.
        // Hand the caller a root dialled on the current network instead.
        if (!identical(_connecting, attempt)) {
          unawaited(newRoot.close());
          final current = _root;
          if (current != null && current.isConnected()) return current;
          return await _connectRoot(realm, config);
        }
        _root = newRoot;
        newRoot.onDisconnect(() {
          if (_root == newRoot) {
            _root = null;
          }
        });
        ConnectivityService().reportBackendReachable();
        return newRoot;
      } catch (e) {
        if (identical(_connecting, attempt)) ConnectivityService().reportBackendUnreachable();
        rethrow;
      } finally {
        if (identical(_connecting, attempt)) _connecting = null;
      }
    }();
    _connecting = attempt;
    return attempt;
  }

  // The router only relays a raw stream to the realm its own connection
  // authenticated to, so a stream meant for a desktop can't ride the shared
  // root connection -- it needs one dialled straight into that realm. The
  // caller owns the returned session and closes it.
  Future<QUICSession> connectDedicated(String realm, QUICDialerConfig config) {
    return connectQUIC(DeskconnConfig.quicAddr, realm, config).timeout(
      const Duration(seconds: 15),
      onTimeout: () => throw TimeoutException('QUIC connect did not complete', const Duration(seconds: 15)),
    );
  }

  Future<Session> dedicatedSession(String realm, QUICDialerConfig config) async {
    final existing = _dedicated[realm];
    if (existing != null && existing.isConnected()) return existing;
    if (existing != null) {
      _dedicated.remove(realm);
      unawaited(existing.close());
    }
    final session = await connectDedicated(realm, config);
    _dedicated[realm] = session;
    session.onDisconnect(() {
      if (_dedicated[realm] == session) _dedicated.remove(realm);
    });
    return session;
  }

  Future<void> close() async {
    final root = _root;
    _root = null;
    final dedicated = _dedicated.values.toList();
    _dedicated.clear();
    await root?.close();
    for (final session in dedicated) {
      await session.close();
    }
  }
}

// A single transient hiccup (e.g. a brief handshake timeout during a cell
// tower handoff) previously required a manual user action (pull-to-refresh,
// leaving/reopening a screen) to recover. Retrying here, inside the
// deduped in-flight future, means concurrent callers share one retry
// sequence instead of each independently retrying against a struggling
// backend.
Future<T> _withRetry<T>(
  Future<T> Function() attempt, {
  int maxAttempts = 3,
  Duration delay = const Duration(milliseconds: 300),
}) async {
  for (var i = 0; i < maxAttempts; i++) {
    try {
      return await attempt();
    } catch (e, st) {
      debugPrint('QUIC connect attempt ${i + 1}/$maxAttempts failed: $e');
      if (i == maxAttempts - 1) {
        debugPrint('$st');
        rethrow;
      }
      await Future.delayed(delay);
    }
  }
  throw StateError('unreachable');
}
