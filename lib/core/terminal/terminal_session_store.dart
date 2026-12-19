import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// A persistent terminal session the app had open, to attach to again.
class StoredTerminalSession {
  const StoredTerminalSession({required this.id, required this.token, this.closing = false});

  final String id;
  final String token;

  /// The user closed its tab while the desktop couldn't be reached: it is to be ended, not
  /// opened again.
  final bool closing;

  Map<String, Object> toJson() => {'id': id, 'token': token, if (closing) 'closing': true};

  static StoredTerminalSession? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final token = json['token'];
    if (id is! String || id.isEmpty) return null;
    return StoredTerminalSession(id: id, token: token is String ? token : '', closing: json['closing'] == true);
  }
}

/// Remembers each desktop's persistent terminal sessions the app has open, so they are attached
/// to again, history and all, after the app was closed or stopped by the system meanwhile,
/// instead of running on, out of reach, on the desktop.
class TerminalSessionStore {
  TerminalSessionStore._();
  static final instance = TerminalSessionStore._();

  static String _key(String realm) => 'terminal_sessions:$realm';

  Future<List<StoredTerminalSession>> sessions(String realm) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key(realm));
    if (raw == null) return const [];
    try {
      final list = jsonDecode(raw);
      if (list is! List) return const [];
      return [for (final item in list) ?StoredTerminalSession.fromJson(item)];
    } catch (_) {
      return const [];
    }
  }

  /// Records [session], replacing an earlier record of it.
  Future<void> save(String realm, StoredTerminalSession session) => _update(realm, (list) {
    final index = list.indexWhere((s) => s.id == session.id);
    if (index == -1) {
      list.add(session);
    } else {
      list[index] = session;
    }
  });

  Future<void> remove(String realm, String id) => _update(realm, (list) => list.removeWhere((s) => s.id == id));

  Future<void> _queue = Future.value();

  Future<void> _update(String realm, void Function(List<StoredTerminalSession> list) change) {
    final next = _queue.then((_) async {
      final list = [...await sessions(realm)];
      change(list);
      final prefs = await SharedPreferences.getInstance();
      if (list.isEmpty) {
        await prefs.remove(_key(realm));
      } else {
        await prefs.setString(_key(realm), jsonEncode([for (final s in list) s.toJson()]));
      }
    });
    _queue = next.catchError((Object _) {});
    return next;
  }
}
