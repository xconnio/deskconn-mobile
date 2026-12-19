import 'dart:convert';
import 'dart:typed_data';

import 'package:deskconn_mobile_app/core/terminal/terminal_session_store.dart';
import 'package:deskconn_mobile_app/core/terminal/terminal_stream.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

Uint8List _bytes(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  group('output after attaching', () {
    test('a new session skips its snapshot and counts the output after it', () {
      final cursor = TerminalOutputCursor(offset: 100, snapshot: 4, restore: false);

      expect(utf8.decode(cursor.take(_bytes('snapAB'))), 'AB');
      expect(cursor.seen, 102);
      expect(utf8.decode(cursor.take(_bytes('CD'))), 'CD');
      expect(cursor.seen, 104);
    });

    test('a reattach shows its snapshot, which redraws the screen', () {
      final cursor = TerminalOutputCursor(offset: 50, snapshot: 6, restore: true);

      expect(utf8.decode(cursor.take(_bytes('snap'))), 'snap');
      expect(utf8.decode(cursor.take(_bytes('shotX'))), 'shotX');
      expect(cursor.seen, 53, reason: 'only the output after the snapshot moves the offset on');
    });

    test('with no snapshot every byte is new output', () {
      final cursor = TerminalOutputCursor(offset: 0, snapshot: 0, restore: false);

      expect(utf8.decode(cursor.take(_bytes('hello'))), 'hello');
      expect(cursor.seen, 5);
    });
  });

  test('a desktop without the procedure falls back to the older shell', () {
    expect(isTerminalStreamUnsupported(Exception('wamp.error.no_such_procedure')), isTrue);
    expect(isTerminalStreamUnsupported(TerminalRefused(TerminalRefusal.notFound, 'gone')), isFalse);
  });

  group('the sessions the app has open', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('are remembered per desktop and forgotten once ended', () async {
      final store = TerminalSessionStore.instance;
      await store.save('realm.a', const StoredTerminalSession(id: 's1', token: 't1'));
      await store.save('realm.a', const StoredTerminalSession(id: 's2', token: 't2'));
      await store.save('realm.b', const StoredTerminalSession(id: 's3', token: 't3'));

      expect([for (final s in await store.sessions('realm.a')) s.id], ['s1', 's2']);
      expect([for (final s in await store.sessions('realm.b')) s.id], ['s3']);

      await store.remove('realm.a', 's1');
      expect([for (final s in await store.sessions('realm.a')) s.id], ['s2']);
    });

    test('remember a tab closed while offline as one to end, not to reopen', () async {
      final store = TerminalSessionStore.instance;
      await store.save('realm.a', const StoredTerminalSession(id: 's1', token: 't1', closing: true));
      await store.save('realm.a', const StoredTerminalSession(id: 's2', token: 't2'));

      final sessions = await store.sessions('realm.a');
      expect({for (final s in sessions) s.id: s.closing}, {'s1': true, 's2': false});
    });

    test('keep the latest token of a session attached to again', () async {
      final store = TerminalSessionStore.instance;
      await store.save('realm.a', const StoredTerminalSession(id: 's1', token: 'old'));
      await store.save('realm.a', const StoredTerminalSession(id: 's1', token: 'new'));

      final sessions = await store.sessions('realm.a');
      expect(sessions, hasLength(1));
      expect(sessions.single.token, 'new');
    });
  });
}
