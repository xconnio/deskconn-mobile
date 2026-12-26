import 'dart:async';

import 'package:deskconn_mobile_app/core/constants.dart';
import 'package:deskconn_mobile_app/core/network/connectivity_service.dart';
import 'package:deskconn_mobile_app/core/wamp/cloud_protocol.dart';
import 'package:deskconn_mobile_app/core/wamp/core_client.dart';
import 'package:flutter/foundation.dart';

class CloudConnectionManager {
  static final _instance = CloudConnectionManager._();

  factory CloudConnectionManager() => _instance;

  CloudConnectionManager._() {
    ConnectivityService().onNetworkChanged.listen((_) => unawaited(close()));
  }

  // Each XConn client session owns its transport. Drop them together on a
  // network change so the next connection uses the new route.
  final _sessions = <Session>{};
  int _generation = 0;

  /// The protocol new sessions use. main() loads the saved one before the app connects.
  CloudProtocol protocol = CloudProtocol.automatic;

  /// Closes every session, so that the next ones use [value], and saves it.
  Future<void> setProtocol(CloudProtocol value) async {
    protocol = value;
    // Not awaited: on a network that dropped the old protocol, a close waits out its timeout.
    unawaited(close().catchError((Object e) => debugPrint('Closing cloud sessions failed: $e')));
    try {
      await value.save();
    } catch (e) {
      debugPrint('Saving the cloud protocol failed: $e');
    }
  }

  Future<Session> openSession(String realm, ClientConfig config) async {
    final generation = _generation;
    try {
      final session = await _withRetry(
        () => connectSession(protocol.apply(DeskconnConfig.routerUrl), realm, config),
        generation: generation,
      );
      if (generation != _generation) {
        await session.close();
        throw StateError('Cloud connection closed during sign-in');
      }
      _sessions.removeWhere((session) => !session.isConnected());
      _sessions.add(session);
      ConnectivityService().reportBackendReachable();
      return session;
    } catch (_) {
      if (generation == _generation && _sessions.every((session) => !session.isConnected())) {
        ConnectivityService().reportBackendUnreachable();
      }
      rethrow;
    }
  }

  Future<void> close() async {
    _generation++;
    final sessions = _sessions.toList();
    _sessions.clear();
    await Future.wait(sessions.map((session) => session.close()));
  }

  // Retry transient failures during network handoffs.
  Future<T> _withRetry<T>(
    Future<T> Function() attempt, {
    required int generation,
    int maxAttempts = 3,
    Duration delay = const Duration(milliseconds: 300),
  }) async {
    for (var i = 0; i < maxAttempts; i++) {
      if (generation != _generation) throw StateError('Cloud connection closed during sign-in');
      try {
        return await attempt();
      } catch (e, st) {
        debugPrint('Cloud connect attempt ${i + 1}/$maxAttempts failed: $e');
        if (i == maxAttempts - 1) {
          debugPrint('$st');
          rethrow;
        }
        await Future.delayed(delay);
      }
    }
    throw StateError('unreachable');
  }
}
