import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:deskconn_mobile_app/core/wamp/core_client.dart';

import 'shell_wire.dart';

/// The desktop's persistent terminal sessions (com.deskconn.terminal.stream). A session runs on
/// the desktop whether or not the phone is attached: closing the stream only detaches, and
/// attaching again restores the screen and the output missed meanwhile.
const terminalStreamProcedure = 'com.deskconn.terminal.stream';

const Duration _pingInterval = Duration(seconds: 10);

/// Refusal codes, in [TerminalRefused.code].
abstract final class TerminalRefusal {
  static const notFound = 'not_found';
  static const attached = 'attached';
  static const unavailable = 'unavailable';
  static const disabled = 'disabled';
  static const denied = 'denied';
}

/// The desktop refused a terminal request.
class TerminalRefused implements Exception {
  TerminalRefused(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => message.isEmpty ? 'terminal request refused ($code)' : message;
}

/// Whether [error] means the desktop has no persistent terminals, so the older shell is used.
bool isTerminalStreamUnsupported(Object error) => error.toString().contains('no_such_procedure');

/// How an attachment ended.
enum TerminalEnd {
  /// The shell exited: the session is gone.
  exited,

  /// The session was ended as the user's access to the desktop was revoked.
  denied,

  /// Another client took the session over. It runs on there.
  displaced,

  /// The stream ended without a word: the connection dropped. The session runs on, detached.
  lost,
}

/// Follows the output offset of an attachment, as the desktop's client does: the output starts
/// with a snapshot of [snapshot] bytes that redraws the screen as it was at [offset], which is
/// shown only when [restore] is set.
class TerminalOutputCursor {
  TerminalOutputCursor({required int offset, required int snapshot, required this.restore})
    : _seen = offset,
      _snapshot = snapshot;

  final bool restore;
  int _seen;
  int _snapshot;

  /// The output offset seen up to, to attach again from.
  int get seen => _seen;

  /// What of [data] to show, counting it as seen.
  Uint8List take(Uint8List data) {
    final n = math.min(_snapshot, data.length);
    _snapshot -= n;
    _seen += data.length - n;
    return restore || n == 0 ? data : Uint8List.sublistView(data, n);
  }
}

/// An attachment to a persistent terminal session.
class TerminalAttachment {
  TerminalAttachment._(this._wire, this.session, this.token, this.historyGap, this._cursor);

  final ShellWire _wire;

  /// The session's ID and this attachment's token, to attach again with.
  final String session;
  final String token;

  /// The desktop no longer keeps some of the output a reattach would restore.
  final bool historyGap;

  final TerminalOutputCursor _cursor;
  Timer? _ping;
  bool _ended = false;

  /// The output offset seen up to.
  int get seen => _cursor.seen;

  void send(Uint8List bytes) => _wire.send(shellKindData, bytes);

  void resize(int cols, int rows) => _wire.sendControl({'op': 'size', 'cols': cols, 'rows': rows});

  /// Ends the attachment, leaving the session running on the desktop.
  Future<void> detach() async {
    if (_ended) return;
    _ended = true;
    _ping?.cancel();
    _wire.sendControl({'op': 'detach'});
    await _wire.close();
  }
}

/// Creates a session, or attaches to [attach] with [token] and [since], and serves its output to
/// [onOutput] until [onEnd]. A new session's snapshot is not shown; a reattach's is, as it
/// redraws the screen.
Future<TerminalAttachment> openTerminalSession(
  Session session, {
  String? attach,
  String? token,
  int? since,
  required int cols,
  required int rows,
  required void Function(Uint8List data) onOutput,
  required void Function(TerminalEnd end) onEnd,
}) async {
  final wire = await ShellWire.open(session, terminalStreamProcedure);
  final Map<String, dynamic> reply;
  try {
    await wire.write(
      shellKindControl,
      utf8.encode(
        jsonEncode({
          'op': attach == null ? 'create' : 'attach',
          'session': ?attach,
          'token': ?token,
          'since': ?since,
          'cols': cols,
          'rows': rows,
        }),
      ),
    );
    reply = await wire.readControl();
    _throwIfRefused(reply);
  } catch (_) {
    await wire.close();
    rethrow;
  }

  final attachment = TerminalAttachment._(
    wire,
    reply['session'] as String? ?? attach ?? '',
    reply['token'] as String? ?? '',
    reply['history_gap'] as bool? ?? false,
    TerminalOutputCursor(
      offset: (reply['offset'] as num?)?.toInt() ?? 0,
      snapshot: (reply['snapshot'] as num?)?.toInt() ?? 0,
      restore: attach != null,
    ),
  );

  unawaited(() async {
    var end = TerminalEnd.lost;
    try {
      while (true) {
        final (kind, plaintext) = await wire.read();
        if (kind == shellKindData) {
          final shown = attachment._cursor.take(plaintext);
          if (shown.isNotEmpty) onOutput(shown);
          continue;
        }
        final msg = jsonDecode(utf8.decode(plaintext)) as Map<String, dynamic>;
        if (msg['op'] == 'exit') {
          end = msg['code'] == TerminalRefusal.denied ? TerminalEnd.denied : TerminalEnd.exited;
          break;
        }
        if (msg['op'] == 'displaced') {
          end = TerminalEnd.displaced;
          break;
        }
      }
    } catch (_) {
      // The stream ended: the connection dropped, or this side detached.
    }
    attachment._ping?.cancel();
    final detached = attachment._ended;
    attachment._ended = true;
    await wire.close();
    if (!detached) onEnd(end);
  }());

  attachment._ping = Timer.periodic(_pingInterval, (_) => wire.sendControl({'op': 'ping'}));
  return attachment;
}

/// A session running on the desktop.
class TerminalSessionInfo {
  const TerminalSessionInfo({required this.id, required this.attached});

  final String id;

  /// Some client is attached to it.
  final bool attached;
}

/// The user's sessions running on the desktop.
Future<List<TerminalSessionInfo>> listTerminalSessions(Session session) async {
  final wire = await ShellWire.open(session, terminalStreamProcedure);
  try {
    await wire.write(shellKindControl, utf8.encode(jsonEncode({'op': 'list'})));
    final reply = await wire.readControl();
    _throwIfRefused(reply);
    final sessions = reply['sessions'];
    if (sessions is! List) return const [];
    return [
      for (final s in sessions)
        if (s is Map && s['id'] is String) TerminalSessionInfo(id: s['id'] as String, attached: s['attached'] == true),
    ];
  } finally {
    await wire.close();
  }
}

/// Ends [id] and its processes on the desktop.
Future<void> terminateTerminalSession(Session session, String id) async {
  final wire = await ShellWire.open(session, terminalStreamProcedure);
  try {
    await wire.write(shellKindControl, utf8.encode(jsonEncode({'op': 'terminate', 'session': id})));
    _throwIfRefused(await wire.readControl());
  } finally {
    await wire.close();
  }
}

void _throwIfRefused(Map<String, dynamic> reply) {
  final code = reply['code'] as String?;
  final error = reply['error'] as String?;
  if ((code != null && code.isNotEmpty) || (error != null && error.isNotEmpty)) {
    throw TerminalRefused(code ?? '', error ?? '');
  }
}
