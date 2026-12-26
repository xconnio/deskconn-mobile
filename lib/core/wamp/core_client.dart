/// DeskConn session ownership; protocol and networking are implemented by Core.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:deskconn_mobile_app/core/network/connection_log.dart';
import 'package:crypto/crypto.dart';
import 'package:xconn/auth.dart';
import 'package:xconn/quic.dart' as core;
import 'package:xconn/xconn.dart' as core;

export 'package:xconn/auth.dart';
export 'package:xconn/serializers.dart';
export 'package:xconn/xconn.dart' show ApplicationError, Result, Invocation, Event, ConnectionPath, DirectConfig;

class Session {
  Session(this.native, {Future<void> Function()? release}) : _release = release;

  final core.Session native;
  final Future<void> Function()? _release;
  Future<void>? _closing;

  bool isConnected() => native.isConnected;

  int get id => native.id;

  /// The path new calls use: the hub until a direct path is up, and again when it drops.
  Future<core.ConnectionPath> path() => native.path();

  /// Why the last direct negotiation failed, cleared once one succeeds.
  Future<String?> directError() => native.directError();

  void onDisconnect(void Function() callback) => native.onDisconnect(callback);

  Future<core.Result> call(
    String uri, {
    List<dynamic>? args,
    Map<String, dynamic>? kwargs,
    Map<String, dynamic>? options,
  }) => native.call(uri).args(args ?? []).kwargs(kwargs ?? {}).options(options ?? {});

  /// Hands each progressive result to [receiver], awaiting it, and returns the final result.
  Future<core.Result> callProgress(String uri, Function(core.Result) receiver, {List<dynamic>? args}) async {
    final call = await native.call(uri).args(args ?? []).stream();
    await for (final result in call.results()) {
      if (result.details["progress"] != true) {
        return result;
      }
      await Future.sync(() => receiver(result));
    }
    throw StateError("$uri ended without a final result");
  }

  Future<RPCByteStream> openRPCStream(String procedure, {bool input = false}) async {
    if (!input) {
      // A download takes the call's path, direct when it is up, as with the legacy WebRTC session:
      // xconn has no way to pin a call to the hub, so a direct path dropping mid-download ends it.
      final result = await native.call(procedure);
      return RPCByteStream(await result.argStream(1));
    }
    // Offered on the hub: a stream pinned to the direct path would fail if that path dropped
    // mid-upload, while the hub carries on.
    final offered = await native.offerStream();
    final completion = native.call(procedure).arg(null).arg(offered.reference).send();
    return RPCByteStream(offered.stream, completion: completion);
  }

  Future<void> close() => _closing ??= () async {
    try {
      await native.close();
    } finally {
      await _release?.call();
    }
  }();
}

typedef QUICDialerConfig = core.ClientConfig;

/// A client config that also negotiates a direct path to the realm's edge in the
/// background, if [direct] is set.
core.ClientConfig clientConfig({
  required IClientAuthenticator authenticator,
  required core.Serializer serializer,
  bool direct = false,
}) => core.ClientConfig(
  authenticator: authenticator,
  serializer: serializer,
  direct: direct ? const core.DirectConfig() : null,
);

/// A dedicated connection owns its root session and every associated relay stream.
class QUICSession extends Session {
  QUICSession(super.native, this.connection) : super(release: connection.close);

  final core.QUICConnection connection;

  Future<Session> openSession(String realm, QUICDialerConfig config) async =>
      Session(await connection.openSession(realm, client: core.Client(config: config)));
}

Future<QUICSession> connectQUIC(
  String address,
  String realm,
  QUICDialerConfig config, {
  String? certificateFingerprint,
}) async {
  final host = Uri.parse('quic://$address').host;
  unawaited(logDnsCandidates(host));
  final connection = await traceConnection(
    'QUIC connect $address',
    () => core.QUICConnection.connect(
      address,
      serverName: host,
      verifyPeerCertificate: certificateFingerprint == null
          ? null
          : (chain) => sha256.convert(chain.first).toString() == certificateFingerprint,
    ),
  );
  try {
    final session = await traceConnection(
      'WAMP root authentication realm=$realm',
      () => connection.openSession(realm, client: core.Client(config: config)).timeout(const Duration(seconds: 15)),
    );
    return QUICSession(session, connection);
  } catch (_) {
    await connection.close();
    rethrow;
  }
}

class RPCByteStream {
  RPCByteStream(this._stream, {Future<core.Result>? completion}) : _completion = completion {
    if (completion != null) {
      unawaited(
        completion.then<void>(
          (_) {},
          onError: (Object error, StackTrace stack) async {
            _failure = error;
            await _stream.close();
          },
        ),
      );
    }
  }

  final core.RPCStream _stream;
  final Future<core.Result>? _completion;
  Object? _failure;
  Future<void>? _closing;

  Future<Uint8List> readExact(int size) async {
    final output = Uint8List(size);
    var offset = 0;
    while (offset < size) {
      final chunk = await _stream.read(size - offset);
      if (chunk.isEmpty) throw _failure ?? StateError('RPC stream ended');
      output.setRange(offset, offset + chunk.length, chunk);
      offset += chunk.length;
    }
    return output;
  }

  Future<void> writeAll(Uint8List bytes) => _stream.writeAll(bytes);

  Future<void> close() => _closing ??= () async {
    try {
      await _stream.writeEof();
      await _completion?.timeout(const Duration(seconds: 5));
    } finally {
      await _stream.close();
    }
  }();
}
