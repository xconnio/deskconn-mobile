import 'package:deskconn_mobile_app/core/terminal/terminal_launcher.dart';
import 'package:deskconn_mobile_app/core/terminal/terminal_sessions_sheet.dart';
import 'package:deskconn_mobile_app/core/terminal/terminal_stream.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _sessions = [
  TerminalSessionInfo(id: 'a', attached: true, command: '/bin/zsh', cwd: '/home/me/app'),
  TerminalSessionInfo(
    id: 'b',
    attached: true,
    command: '/bin/bash',
    busy: true,
    foregroundCommand: 'cargo test',
    cwd: '/home/me/lib',
  ),
  TerminalSessionInfo(id: 'c', attached: false, command: '/bin/zsh'),
];

class _Harness {
  _Harness({this.mine = const {}});

  final Set<String> mine;
  final chosen = <SessionChoice>[];
  final ended = <String>[];

  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalSessionsSheet(
            desktopName: 'Office',
            load: () async => _sessions,
            openHere: () => {'a'},
            mine: mine,
            onChoose: chosen.add,
            onEnd: (session) async => ended.add(session.id),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }
}

void main() {
  test('a listed session reads its details, and names what runs in it', () {
    final session = TerminalSessionInfo.fromJson({
      'id': 's1',
      'command': '/usr/bin/fish',
      'created': '2026-12-19T10:00:00Z',
      'attached': true,
      'busy': true,
      'foreground_command': 'vim',
      'cwd': '/home/me',
    })!;
    expect(session.title, 'vim');
    expect(session.busy, isTrue);
    expect(session.cwd, '/home/me');
    expect(session.created, DateTime.utc(2026, 12, 19, 10));

    final idle = TerminalSessionInfo.fromJson({'id': 's2', 'command': '/usr/bin/fish'})!;
    expect(idle.title, 'fish');
    expect(idle.busy, isNull, reason: 'an older desktop does not tell');
  });

  testWidgets('lists each session with what it runs and where it is open', (tester) async {
    await _Harness().pump(tester);

    expect(find.text('Sessions on Office'), findsOneWidget);
    expect(find.text('zsh'), findsNWidgets(2));
    expect(find.text('cargo test'), findsOneWidget);
    expect(find.textContaining('Open in a tab'), findsOneWidget);
    expect(find.textContaining('Open on another device'), findsOneWidget);
  });

  testWidgets('a session open on another device is taken over after asking', (tester) async {
    final harness = _Harness();
    await harness.pump(tester);

    await tester.tap(find.text('cargo test'));
    await tester.pumpAndSettle();
    expect(find.text('Open here?'), findsOneWidget);
    await tester.tap(find.text('Open here'));
    await tester.pumpAndSettle();

    final choice = harness.chosen.single as OpenSession;
    expect(choice.session.id, 'b');
    expect(choice.takeover, isTrue);
  });

  testWidgets("the phone's own session, still shown as attached, opens without asking", (tester) async {
    final harness = _Harness(mine: {'b'});
    await harness.pump(tester);

    expect(find.textContaining('Open on another device'), findsNothing);
    await tester.tap(find.text('cargo test'));
    await tester.pumpAndSettle();

    expect(find.text('Open here?'), findsNothing);
    expect((harness.chosen.single as OpenSession).takeover, isFalse);
  });

  testWidgets('a free session opens straight away', (tester) async {
    final harness = _Harness();
    await harness.pump(tester);

    await tester.tap(find.text('zsh').last);
    await tester.pumpAndSettle();

    final choice = harness.chosen.single as OpenSession;
    expect(choice.session.id, 'c');
    expect(choice.takeover, isFalse);
  });

  testWidgets('ending a busy session says what it stops', (tester) async {
    final harness = _Harness();
    await harness.pump(tester);

    await tester.tap(find.byTooltip('End session').at(1));
    await tester.pumpAndSettle();
    expect(find.text('cargo test is running in it. Ending the session stops it.'), findsOneWidget);

    await tester.tap(find.text('End'));
    await tester.pumpAndSettle();
    expect(harness.ended, ['b']);
  });

  test("a session open elsewhere is another device's, unless this app had it open", () {
    const running = RunningSessions(_sessions, {'b': 'token-b'});
    expect(running.elsewhere(_sessions[0]), isTrue);
    expect(running.elsewhere(_sessions[1]), isFalse, reason: "the phone's own, from before the app stopped");
    expect(running.elsewhere(_sessions[2]), isFalse, reason: 'not attached anywhere');
  });

  testWidgets('opening the terminal offers to resume them all or start anew', (tester) async {
    var resumedAll = 0;
    var started = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalSessionsSheet(
            desktopName: 'Office',
            load: () async => _sessions,
            openHere: () => const {},
            onChoose: (_) {},
            onEnd: (_) async {},
            onResumeAll: () => resumedAll++,
            onNew: () => started++,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Resume a session on Office'), findsOneWidget);
    await tester.tap(find.text('Resume all'));
    await tester.tap(find.text('New session'));
    expect((resumedAll, started), (1, 1));
  });
}
