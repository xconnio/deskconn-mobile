import 'package:deskconn_mobile_app/core/app_foreground.dart';
import 'package:deskconn_mobile_app/core/background/background_suspender.dart';
import 'package:deskconn_mobile_app/core/background/background_work.dart';
import 'package:deskconn_mobile_app/core/wamp/core_client.dart' show Session;
import 'package:deskconn_mobile_app/core/wamp/desktop_connection_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

BackgroundWorkItem _item(String id, String realm) =>
    BackgroundWorkItem(id: id, realm: realm, kind: BackgroundWorkKind.upload, file: '$id.txt');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('background work', () {
    final work = BackgroundWork.instance;
    tearDown(() => work.items.value = const []);

    test('keeps the desktops it runs on, until it ends', () async {
      work.add(_item('a', 'realm.a'));
      expect(work.keeps('realm.a'), isTrue);
      expect(work.keeps('realm.b'), isFalse);

      work.update('a', done: 50, total: 100);
      expect(work.items.value.single.progress, 0.5);

      work.remove('a');
      expect(work.keeps('realm.a'), isFalse);
    });

    test('tracked work says when it ends, and how, with its last progress', () async {
      final ended = <({BackgroundWorkItem item, bool succeeded})>[];
      final subscription = work.finished.listen(ended.add);
      addTearDown(subscription.cancel);

      await work.track(_item('c', 'realm.c'), () async => work.update('c', done: 5, total: 10));
      await expectLater(work.track(_item('d', 'realm.d'), () async => throw StateError('lost')), throwsStateError);
      await Future<void>.delayed(Duration.zero);

      expect([for (final e in ended) (e.item.id, e.succeeded)], [('c', true), ('d', false)]);
      expect(ended.first.item.progress, 0.5);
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
