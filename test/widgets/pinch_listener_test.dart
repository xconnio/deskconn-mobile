import 'package:deskconn_mobile_app/screens/text_editor_screen.dart';
import 'package:deskconn_mobile_app/widgets/pinch_listener.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late List<String> events;
  late ScrollController scroll;

  Future<void> pump(WidgetTester tester) async {
    events = [];
    scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: PinchListener(
          onStart: () => events.add('start'),
          onUpdate: (scale) => events.add(scale.toStringAsFixed(1)),
          onEnd: () => events.add('end'),
          child: ListView(controller: scroll, children: [for (var i = 0; i < 100; i++) Text('line $i')]),
        ),
      ),
    );
  }

  testWidgets('spreading two fingers reports the scale from where they started', (tester) async {
    await pump(tester);
    final a = await tester.startGesture(const Offset(300, 300));
    final b = await tester.startGesture(const Offset(400, 300));
    await a.moveTo(const Offset(250, 300));
    await b.moveTo(const Offset(450, 300));
    await a.up();
    await b.up();

    expect(events, ['start', '1.5', '2.0', 'end']);
  });

  testWidgets('one finger scrolls the content and is not a pinch', (tester) async {
    await pump(tester);
    await tester.drag(find.byType(ListView), const Offset(0, -200));
    await tester.pump();

    expect(events, isEmpty);
    expect(scroll.offset, greaterThan(0));
  });

  test('the editor font follows the pinch in half-point steps within limits', () {
    expect(editorFontSizeFor(13, 1), 13);
    expect(editorFontSizeFor(13, 1.5), 19.5);
    expect(editorFontSizeFor(13, 1.04), 13.5);
    expect(editorFontSizeFor(13, 0.1), 8);
    expect(editorFontSizeFor(13, 10), 32);
  });
}
