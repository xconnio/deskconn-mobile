import 'package:deskconn_mobile_app/core/background/background_work.dart';
import 'package:deskconn_mobile_app/core/background/open_target.dart';
import 'package:deskconn_mobile_app/core/terminal/terminal_background_service.dart';
import 'package:deskconn_mobile_app/core/window_manager/desktop_window.dart';
import 'package:flutter_test/flutter_test.dart';

String _name(String realm) => {'r1': 'Office', 'r2': 'Laptop'}[realm] ?? 'your desktop';

BackgroundNotificationContent _describe(List<BackgroundWorkItem> work, {Set<String> realms = const {'r1'}}) =>
    describeBackground(realms: realms, work: work, desktopName: _name);

void main() {
  test('with nothing running, it names the desktops and opens one', () {
    final content = _describe(const []);

    expect(content.title, 'Deskconn');
    expect(content.text, 'Connected to Office');
    expect(content.target, const OpenTarget(realm: 'r1'));

    expect(_describe(const [], realms: {'r1', 'r2'}).text, 'Connected to 2 desktops');
  });

  test('terminal sessions say they are running, on which desktop', () {
    final one = _describe(const [BackgroundWorkItem(id: 't', realm: 'r1', kind: BackgroundWorkKind.terminal)]);
    expect((one.title, one.text), ('Terminal session running on Office', 'Tap to open'));
    expect(one.target, const OpenTarget(realm: 'r1', app: DesktopAppKind.terminal));

    final two = _describe(const [
      BackgroundWorkItem(id: 't', realm: 'r1', kind: BackgroundWorkKind.terminal, count: 2),
    ]);
    expect(two.title, '2 terminal sessions running on Office');
  });

  test('a transfer shows its file, desktop and progress', () {
    final upload = _describe(const [
      BackgroundWorkItem(
        id: 'u',
        realm: 'r1',
        kind: BackgroundWorkKind.upload,
        file: 'notes.txt',
        done: 42 * 1024 * 1024,
        total: 100 * 1024 * 1024,
      ),
    ]);
    expect(upload.title, 'Uploading notes.txt to Office');
    expect(upload.text, '42% · 42.0 MB of 100.0 MB');
    expect(upload.progress, 42);
    expect(upload.target, const OpenTarget(realm: 'r1', app: DesktopAppKind.fileExplorer));

    final download = _describe(const [
      BackgroundWorkItem(id: 'd', realm: 'r1', kind: BackgroundWorkKind.download, file: 'report.pdf'),
    ]);
    expect((download.title, download.text), ('Downloading report.pdf from Office', 'Tap to open'));
  });

  test('a port forward shows both ends', () {
    final content = _describe(const [
      BackgroundWorkItem(id: 'p', realm: 'r1', kind: BackgroundWorkKind.portForward, localPort: 8080, remotePort: 3000),
    ]);
    expect(content.title, 'Forwarding localhost:8080 → Office:3000');
  });

  test('several tasks on one desktop are summed up, and a tap opens the latest', () {
    final content = _describe(const [
      BackgroundWorkItem(id: 'u', realm: 'r1', kind: BackgroundWorkKind.upload, file: 'notes.txt'),
      BackgroundWorkItem(id: 't', realm: 'r1', kind: BackgroundWorkKind.terminal, count: 2),
    ]);

    expect(content.title, '2 tasks running on Office');
    expect(content.text, '2 terminal sessions · uploading notes.txt');
    expect(content.lines, ['2 terminal sessions', 'Uploading notes.txt']);
    expect(content.progress, isNull);
    expect(content.target, const OpenTarget(realm: 'r1', app: DesktopAppKind.terminal));
  });

  test('tasks on several desktops each name theirs', () {
    final content = _describe(
      const [
        BackgroundWorkItem(id: 'p', realm: 'r1', kind: BackgroundWorkKind.portForward, count: 2),
        BackgroundWorkItem(id: 't', realm: 'r2', kind: BackgroundWorkKind.terminal),
      ],
      realms: {'r1', 'r2'},
    );

    expect(content.title, '2 tasks running');
    expect(content.lines, ['Terminal session running on Laptop', 'Forwarding 2 ports to Office']);
  });

  test('a transfer the user started leaves a notice saying how it went', () {
    const upload = BackgroundWorkItem(
      id: 'u',
      realm: 'r1',
      kind: BackgroundWorkKind.upload,
      file: 'notes.txt',
      notifyWhenDone: true,
    );
    final uploaded = describeFinished(upload, succeeded: true, desktopName: 'Office')!;
    expect((uploaded.title, uploaded.text), ('Uploaded notes.txt to Office', 'Tap to open'));
    expect(uploaded.target, const OpenTarget(realm: 'r1', app: DesktopAppKind.fileExplorer));
    expect(uploaded.opensDownloads, isFalse);

    const download = BackgroundWorkItem(
      id: 'd',
      realm: 'r1',
      kind: BackgroundWorkKind.download,
      file: 'report.pdf',
      notifyWhenDone: true,
      savedToDownloads: true,
      savedUri: 'content://media/external/downloads/7',
    );
    final downloaded = describeFinished(download, succeeded: true, desktopName: 'Office')!;
    expect(downloaded.title, 'Downloaded report.pdf from Office');
    expect(downloaded.text, 'Saved to Downloads · Tap to open');
    expect(downloaded.opensDownloads, isTrue, reason: 'a tap opens the folder it was saved in');
    expect(downloaded.openFileUri, 'content://media/external/downloads/7', reason: 'its button opens the file');

    const keptInApp = BackgroundWorkItem(
      id: 'k',
      realm: 'r1',
      kind: BackgroundWorkKind.download,
      file: 'report.pdf',
      notifyWhenDone: true,
    );
    final inApp = describeFinished(keptInApp, succeeded: true, desktopName: 'Office')!;
    expect((inApp.text, inApp.opensDownloads), ('Tap to open', false), reason: "not in the phone's Downloads");

    final failed = describeFinished(download, succeeded: false, desktopName: 'Office')!;
    expect(failed.title, "Couldn't download report.pdf from Office");
    expect(failed.opensDownloads, isFalse);
  });

  test('a file fetched to be shown, or a terminal, leaves no notice', () {
    const preview = BackgroundWorkItem(id: 'p', realm: 'r1', kind: BackgroundWorkKind.download, file: 'photo.jpg');
    expect(describeFinished(preview, succeeded: true, desktopName: 'Office'), isNull);

    const terminal = BackgroundWorkItem(id: 't', realm: 'r1', kind: BackgroundWorkKind.terminal, notifyWhenDone: true);
    expect(describeFinished(terminal, succeeded: true, desktopName: 'Office'), isNull);
  });

  test('a target survives the trip through the notification', () {
    const target = OpenTarget(realm: 'r1', app: DesktopAppKind.portForward);
    expect(OpenTarget.fromMap(target.toMap()), target);
    expect(OpenTarget.fromMap({'realm': 'r1'}), const OpenTarget(realm: 'r1'));
    expect(OpenTarget.fromMap({'app': 'terminal'}), isNull);
  });
}
