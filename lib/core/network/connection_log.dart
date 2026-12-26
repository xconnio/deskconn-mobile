import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:xconn/xconn.dart' show ApplicationError, ProtocolError;

Future<T> traceConnection<T>(String stage, Future<T> Function() run) async {
  final timer = Stopwatch()..start();
  debugPrint('[Connection] $stage started');
  try {
    final result = await run();
    debugPrint('[Connection] $stage completed in ${timer.elapsedMilliseconds} ms');
    return result;
  } catch (error) {
    // Keep RPC arguments, credentials and response bodies out of logcat.
    final reason = switch (error) {
      ApplicationError e => e.message,
      ProtocolError e => e.message,
      StateError e => e.message,
      TimeoutException e => 'timeout after ${e.duration}',
      SocketException e => e.osError ?? e.message,
      _ => error.runtimeType,
    };
    debugPrint('[Connection] $stage failed in ${timer.elapsedMilliseconds} ms ($reason)');
    rethrow;
  }
}

// Core races addresses internally. This diagnostic lookup only reports candidates.
Future<void> logDnsCandidates(String host) async {
  if (InternetAddress.tryParse(host) != null) return;
  try {
    final addresses = await traceConnection('DNS lookup for $host', () => InternetAddress.lookup(host));
    debugPrint('[Connection] DNS candidates for $host: ${addresses.map((ip) => ip.address).join(', ')}');
  } catch (_) {
    // Already logged. The independent lookup must not affect the connection.
  }
}
