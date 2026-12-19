import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:deskconn_mobile_app/core/wamp/core_client.dart';

import 'shell_wire.dart';

export 'shell_wire.dart' show ShellStreamException;

const Duration _pingInterval = Duration(seconds: 10);
const Duration _closeTimeout = Duration(seconds: 5);

class ShellHandle {
  ShellHandle({
    required this.shellId,
    required void Function(Uint8List bytes) send,
    required void Function(int cols, int rows) resize,
    required Future<void> Function() close,
  }) : _send = send,
       _resize = resize,
       _close = close;

  final String shellId;
  final void Function(Uint8List bytes) _send;
  final void Function(int cols, int rows) _resize;
  final Future<void> Function() _close;

  void send(Uint8List bytes) => _send(bytes);
  void resize(int cols, int rows) => _resize(cols, rows);
  Future<void> close() => _close();
}

/// Opens a shell with the older protocol, for desktops without persistent terminals: the shell
/// ends with its stream. Each shell owns its RPC stream, while the WAMP session may be shared by
/// tabs.
Future<ShellHandle> openShell(
  Session session,
  int cols,
  int rows,
  void Function(Uint8List data) onData,
  void Function() onClose, {
  bool closeSession = false,
}) async {
  final wire = await ShellWire.open(session, 'com.deskconn.shell.stream');
  Timer? pingTimer;

  Future<void> closeStream() async {
    if (wire.isClosed) return;
    pingTimer?.cancel();
    await wire.close();
    try {
      if (closeSession) await session.close().timeout(_closeTimeout);
    } catch (_) {}
  }

  final Map<String, dynamic> ack;
  try {
    await wire.write(shellKindControl, utf8.encode(jsonEncode({'op': 'size', 'cols': cols, 'rows': rows})));
    ack = await wire.readControl();
    final error = ack['error'] as String?;
    if (error != null && error.isNotEmpty) throw ShellStreamException(error);
  } catch (_) {
    await closeStream();
    rethrow;
  }

  unawaited(() async {
    try {
      while (true) {
        final (kind, plaintext) = await wire.read();
        if (kind == shellKindData) onData(plaintext);
      }
    } catch (_) {
      // The desktop closes the stream once the PTY exits, which is how a
      // session normally ends.
    }
    if (wire.isClosed) return;
    await closeStream();
    onClose();
  }());

  pingTimer = Timer.periodic(_pingInterval, (_) => wire.sendControl({'op': 'ping'}));

  return ShellHandle(
    shellId: ack['shell_id'] as String? ?? '',
    send: (bytes) => wire.send(shellKindData, bytes),
    resize: (c, r) => wire.sendControl({'op': 'size', 'cols': c, 'rows': r}),
    close: closeStream,
  );
}
