import 'dart:typed_data';

import 'package:deskconn_mobile_app/screens/manifest_app_screen.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('lists every app as a capability and only enabled manifest apps as tiles', () {
    final apps = parseDesktopApps([
      {'id': 'terminal', 'name': 'Terminal', 'enabled': true},
      {'id': 'printer', 'name': 'Printer', 'enabled': true, 'manifest': true},
      {'id': 'camera', 'name': 'Camera', 'enabled': false, 'manifest': true},
      {'id': 'notes', 'enabled': true, 'manifest': true},
    ]);

    expect(apps.capabilities, {'terminal': true, 'printer': true, 'camera': false, 'notes': true});
    expect([for (final app in apps.manifestApps) (app.id, app.name)], [('printer', 'Printer'), ('notes', 'notes')]);
  });

  test('skips entries that are not maps', () {
    final apps = parseDesktopApps([
      'garbage',
      42,
      {'id': 'files', 'enabled': true},
    ]);

    expect(apps.capabilities, {'files': true});
    expect(apps.manifestApps, isEmpty);
  });

  test('treats a missing or non-true enabled flag as disabled', () {
    final apps = parseDesktopApps([
      {'id': 'vpn'},
      {'id': 'ports', 'enabled': 'yes', 'manifest': true},
    ]);

    expect(apps.capabilities, {'vpn': false, 'ports': false});
    expect(apps.manifestApps, isEmpty);
  });

  test('keeps the icon each app names, if it is a string', () {
    final apps = parseDesktopApps([
      {'id': 'example', 'enabled': true, 'manifest': true, 'icon': 'icons/app.png'},
      {'id': 'other', 'enabled': true, 'manifest': true, 'icon': 42},
      {'id': 'plain', 'enabled': true, 'manifest': true},
    ]);

    expect([for (final app in apps.manifestApps) app.icon], ['icons/app.png', null, null]);
  });

  test('loads each app file once, and tries a failed one again', () async {
    final cache = ManifestFileCache();
    final loads = <String>[];
    var fail = true;
    Future<Uint8List> load(String path) async {
      loads.add(path);
      if (path == 'icons/b.png' && fail) throw StateError('offline');
      return Uint8List.fromList(path.codeUnits);
    }

    final first = cache.loader('desktop-a/example', load);
    final second = cache.loader('desktop-b/example', load);

    expect(await first('icons/a.png'), 'icons/a.png'.codeUnits);
    expect(await first('icons/a.png'), 'icons/a.png'.codeUnits);
    expect(await cache.loader('desktop-a/example', load)('icons/a.png'), 'icons/a.png'.codeUnits);
    expect(loads, ['icons/a.png']);

    await second('icons/a.png');
    expect(loads, ['icons/a.png', 'icons/a.png'], reason: 'each machine has its own files');

    loads.clear();
    await expectLater(first('icons/b.png'), throwsStateError);
    fail = false;
    expect(await first('icons/b.png'), 'icons/b.png'.codeUnits);
    await first('icons/b.png');
    expect(loads, ['icons/b.png', 'icons/b.png']);
  });
}
