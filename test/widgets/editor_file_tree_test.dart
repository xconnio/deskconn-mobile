import 'package:deskconn_mobile_app/core/file_explorer/models.dart';
import 'package:deskconn_mobile_app/core/text_editor/editor_files.dart';
import 'package:deskconn_mobile_app/widgets/editor_file_tree.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// /repo holds README.md and blocks/, and blocks/ holds poll.yaml.
class _Files implements EditorFiles {
  static final _dirs = {
    '/repo': [('blocks', true), ('README.md', false)],
    '/repo/blocks': [('poll.yaml', false)],
  };

  @override
  Future<FileBrowseResult> browse(String path) async => FileBrowseResult(
    path: path,
    homePath: '/repo',
    entries: [
      for (final (name, isDir) in _dirs[path] ?? const <(String, bool)>[])
        FileEntry(name: name, path: '$path/$name', isDir: isDir, size: 0, mtime: 0, mode: 0, isSymlink: false),
    ],
  );

  @override
  Future<Map<String, GitFileStatus>> gitStatus(String path) async => const {};

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final key = GlobalKey<EditorFileTreeState>();

  Future<void> pump(WidgetTester tester, {String? activePath}) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EditorFileTree(
            key: key,
            files: _Files(),
            rootPath: '/repo',
            activePath: activePath,
            onOpenFile: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('opens in the folder of a nested active file', (tester) async {
    await pump(tester, activePath: '/repo/blocks/poll.yaml');

    expect(find.text('poll.yaml'), findsOneWidget);
    expect(find.text('README.md'), findsNothing);
    expect(find.text('repo/blocks'), findsOneWidget);
  });

  testWidgets('back goes up one folder, then reports the opened folder', (tester) async {
    await pump(tester, activePath: '/repo/blocks/poll.yaml');

    expect(key.currentState!.goUp(), isTrue);
    await tester.pumpAndSettle();
    expect(find.text('README.md'), findsOneWidget);
    expect(find.text('poll.yaml'), findsNothing);

    expect(key.currentState!.goUp(), isFalse);
  });

  testWidgets('tapping a folder goes into it', (tester) async {
    await pump(tester);

    await tester.tap(find.text('blocks'));
    await tester.pumpAndSettle();

    expect(find.text('poll.yaml'), findsOneWidget);
    expect(find.text('README.md'), findsNothing);
  });
}
