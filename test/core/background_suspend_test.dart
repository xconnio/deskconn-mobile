import 'package:deskconn_mobile_app/core/app_foreground.dart';
import 'package:deskconn_mobile_app/core/background/background_suspender.dart';
import 'package:deskconn_mobile_app/core/background/background_work.dart';
import 'package:deskconn_mobile_app/core/wamp/core_client.dart' show Session;
import 'package:deskconn_mobile_app/core/wamp/desktop_connection_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

BackgroundWorkItem _item(String id, String realm) =>
    BackgroundWorkItem(id: id, realm: realm, kind: BackgroundWorkKind.upload, label: 'Uploading $id');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('background work', () {
    final work = BackgroundWork.instance;
    tearDown(() => work.items.value = const []);

    test('keeps the desktops it runs on, until it ends', () async {
      work.add(_item('a', 'realm.a'));
      expect(work.keeps('realm.a'), isTrue);
      expect(work.keeps('realm.b'), isFalse);

      work.update('a', progress: 0.5);
      expect(work.items.value.single.progress, 0.5);

      work.remove('a');
      expect(work.keeps('realm.a'), isFalse);
    });

    test('a tracked task is removed once it ends, even when it fails', () async {
      await expectLater(work.track(_item('b', 'realm.b'), () async => throw StateError('lost')), throwsStateError);
      expect(work.items.value, isEmpty);
    });
  });

  group('after a minute in the background', () {
    final manager = DesktopConnectionManager();
    const idle = 'test.suspend.idle';
    const busy = 'test.suspend.busy';

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      for (final realm in [idle, busy]) {
        manager.cacheConnection(
          realm,
          DesktopConnection(session: _Session(), isP2P: false),
          config: DesktopConnectionConfig(realm: realm, authId: 'id', webRtcEnabled: false, privateKey: 'key'),
        );
      }
      BackgroundWork.instance.add(_item('busy', busy));
      AppForeground.instance.isForeground.value = false;
    });

    tearDown(() async {
      AppForeground.instance.isForeground.value = true;
      BackgroundWork.instance.items.value = const [];
      BackgroundSuspender.instance.keepConnected.value = false;
      await manager.release(idle);
      await manager.release(busy);
    });

    test('desktops with nothing running disconnect, the ones with work stay', () async {
      await BackgroundSuspender.instance.suspendIdle();

      expect(manager.activeRealms.value, contains(busy));
      expect(manager.activeRealms.value, isNot(contains(idle)));
      expect(manager.suspendedRealms, {idle});
    });

    test('disconnecting everything also forgets the suspended desktops', () async {
      await BackgroundSuspender.instance.suspendIdle();
      expect(manager.suspendedRealms, {idle});

      await manager.disconnectAll();
      expect(manager.suspendedRealms, isEmpty);
      expect(manager.activeRealms.value, isNot(contains(busy)));
    });

    test('nothing disconnects with the setting to stay connected', () async {
      BackgroundSuspender.instance.keepConnected.value = true;
      await BackgroundSuspender.instance.suspendIdle();

      expect(manager.activeRealms.value, containsAll([idle, busy]));
      expect(manager.suspendedRealms, isEmpty);
    });
  });
}

class _Session implements Session {
  @override
  bool isConnected() => true;

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
