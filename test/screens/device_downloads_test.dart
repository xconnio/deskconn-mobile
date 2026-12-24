import 'package:deskconn_mobile_app/screens/file_explorer_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('deskconn/file');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('a file already downloaded is found with its size', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'findInDownloads') {
        final args = call.arguments as Map;
        return args['filename'] == 'report.pdf' && args['size'] == 1234
            ? {'size': 1234, 'uri': 'content://media/external/downloads/7'}
            : null;
      }
      if (call.method == 'openFile') return (call.arguments as Map)['uri'] == 'content://media/external/downloads/7';
      return null;
    });

    final found = await findInDeviceDownloads('report.pdf', 1234);
    expect(found?.size, 1234);
    expect(found?.uri, 'content://media/external/downloads/7');
    expect(await openDeviceFile(found!.uri!, 'report.pdf'), isTrue);
    expect(await findInDeviceDownloads('other.pdf', 1234), isNull);
  });

  test('a phone that cannot look counts as not downloaded', () async {
    messenger.setMockMethodCallHandler(channel, (call) async => throw PlatformException(code: 'failed'));

    expect(await findInDeviceDownloads('report.pdf', 1234), isNull);
    expect(await openDeviceDownloads(), isFalse);
    expect(await openDeviceFile('content://x', 'report.pdf'), isFalse);
  });
}
