import 'package:deskconn_mobile_app/core/background/background_work.dart';
import 'package:deskconn_mobile_app/core/background/open_target.dart';
import 'package:deskconn_mobile_app/core/terminal/terminal_background_service.dart';
import 'package:deskconn_mobile_app/core/window_manager/desktop_window.dart';
import 'package:flutter_test/flutter_test.dart';

String _name(String realm) => {'r1': 'Office', 'r2': 'Laptop'}[realm] ?? 'your desktop';

void main() {
  test('with nothing running, it names the desktops and opens one', () {
    final content = describeBackground(realms: {'r1'}, work: const [], desktopName: _name);

    expect(content.title, 'Deskconn');
    expect(content.text, 'Connected to Office');
    expect(content.target, const OpenTarget(realm: 'r1'));

    expect(
      describeBackground(realms: {'r1', 'r2'}, work: const [], desktopName: _name).text,
      'Connected to 2 desktops',
    );
  });

  test('one transfer shows its progress and opens the files', () {
    final content = describeBackground(
      realms: {'r1'},
      work: const [
        BackgroundWorkItem(
          id: 'u',
          realm: 'r1',
          kind: BackgroundWorkKind.upload,
          label: 'Uploading notes.txt',
          progress: 0.42,
        ),
      ],
      desktopName: _name,
    );

    expect(content.title, 'Uploading notes.txt');
    expect(content.text, 'On Office');
    expect(content.progress, 42);
    expect(content.target, const OpenTarget(realm: 'r1', app: DesktopAppKind.fileExplorer));
  });

  test('several tasks are listed, and a tap opens the latest', () {
    final content = describeBackground(
      realms: {'r1', 'r2'},
      work: const [
        BackgroundWorkItem(id: 'p', realm: 'r1', kind: BackgroundWorkKind.portForward, label: 'Forwarding port 8080'),
        BackgroundWorkItem(id: 't', realm: 'r2', kind: BackgroundWorkKind.terminal, label: 'Terminal on Laptop'),
      ],
      desktopName: _name,
    );

    expect(content.title, '2 tasks running');
    expect(content.lines, ['Terminal on Laptop · Laptop', 'Forwarding port 8080 · Office']);
    expect(content.progress, isNull);
    expect(content.target, const OpenTarget(realm: 'r2', app: DesktopAppKind.terminal));
  });

  test('a target survives the trip through the notification', () {
    const target = OpenTarget(realm: 'r1', app: DesktopAppKind.portForward);
    expect(OpenTarget.fromMap(target.toMap()), target);
    expect(OpenTarget.fromMap({'realm': 'r1'}), const OpenTarget(realm: 'r1'));
    expect(OpenTarget.fromMap({'app': 'terminal'}), isNull);
  });
}
