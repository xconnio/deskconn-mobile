import 'dart:async';

import 'package:flutter/material.dart';

import 'package:deskconn_mobile_app/core/file_explorer/models.dart';
import 'package:deskconn_mobile_app/core/text_editor/editor_files.dart';
import 'package:deskconn_mobile_app/theme/overlay.dart';
import 'package:deskconn_mobile_app/theme/type_scale.dart';
import 'package:deskconn_mobile_app/widgets/remote_path_picker.dart';

Color? gitStatusColor(GitFileStatus? status) => switch (status) {
  GitFileStatus.untracked || GitFileStatus.added => DeskconnGit.untracked,
  GitFileStatus.modified => DeskconnGit.modified,
  GitFileStatus.ignored => DeskconnGit.ignored,
  null => null,
};

const _skippedDirs = {'node_modules', 'build', 'dist', 'target', 'vendor', 'venv', '__pycache__'};
const _maxIndexedFiles = 5000;
const _maxResults = 100;

String _trimSlash(String path) => path.length > 1 && path.endsWith('/') ? path.substring(0, path.length - 1) : path;

bool _isInside(String path, String dir) {
  final d = _trimSlash(dir);
  return path != d && path.startsWith(d == '/' ? '/' : '$d/');
}

String _parentOf(String path) {
  final trimmed = _trimSlash(path);
  final slash = trimmed.lastIndexOf('/');
  return slash <= 0 ? '/' : trimmed.substring(0, slash);
}

int? fuzzyScore(String query, String candidate) {
  final nameStart = candidate.lastIndexOf('/') + 1;
  var score = 0;
  var matched = 0;
  var last = -2;
  for (var i = 0; i < candidate.length && matched < query.length; i++) {
    if (candidate[i] != query[matched]) continue;
    score += i == last + 1 ? 5 : 1;
    if (i >= nameStart) score += i == nameStart ? 7 : 3;
    last = i;
    matched++;
  }
  return matched == query.length ? score : null;
}

class EditorFileTree extends StatefulWidget {
  final EditorFiles files;
  final String rootPath;
  final String? activePath;
  final ValueChanged<String> onOpenFile;

  const EditorFileTree({
    super.key,
    required this.files,
    required this.rootPath,
    required this.onOpenFile,
    this.activePath,
  });

  @override
  State<EditorFileTree> createState() => EditorFileTreeState();
}

/// Browses [EditorFileTree.rootPath] one folder at a time, starting in the folder of the active file.
class EditorFileTreeState extends State<EditorFileTree> {
  final Map<String, List<(String, FileEntry)>> _children = {};
  late String _dir;
  final Set<String> _loading = {};
  Map<String, GitFileStatus> _status = const {};
  String? _error;
  final TextEditingController _query = TextEditingController();
  List<String>? _index;
  bool _indexing = false;
  bool _indexTruncated = false;
  int _indexGeneration = 0;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _dir = _startDir();
    _refresh();
  }

  @override
  void didUpdateWidget(EditorFileTree oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.rootPath != widget.rootPath) {
      _dir = _startDir();
      _refresh();
    }
  }

  String get _root => _trimSlash(widget.rootPath);

  bool get _atRoot => _trimSlash(_dir) == _root;

  String _startDir() {
    final active = widget.activePath;
    return active != null && _isInside(active, _root) ? _parentOf(active) : _root;
  }

  /// Handles Back: clears the search, or goes up one folder. Returns false at the opened folder.
  bool goUp() {
    if (_query.text.isNotEmpty) {
      setState(_query.clear);
      return true;
    }
    if (_atRoot) return false;
    _open(_parentOf(_dir));
    return true;
  }

  void _open(String dir) {
    setState(() {
      _dir = dir;
      _error = null;
    });
    if (!_children.containsKey(dir)) unawaited(_loadDir(dir));
  }

  Future<void> _refresh() async {
    setState(() {
      _children.clear();
      _error = null;
      _index = null;
      _indexing = false;
      _indexGeneration++;
    });
    if (_query.text.isNotEmpty) unawaited(_buildIndex());
    await Future.wait([_loadDir(_dir), _loadStatus()]);
  }

  Future<void> _loadStatus() async {
    final status = await widget.files.gitStatus(widget.rootPath);
    if (mounted) setState(() => _status = status);
  }

  Future<void> _loadDir(String path) async {
    setState(() => _loading.add(path));
    try {
      final browse = await widget.files.browse(path);
      final entries = [...browse.entries]..sort(compareEntries);
      if (!mounted) return;
      setState(() => _children[path] = [for (final e in entries) (entryPath(browse, e), e)]);
    } catch (e) {
      if (mounted && path == _dir) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading.remove(path));
    }
  }

  Future<void> _buildIndex() async {
    if (_index != null || _indexing) return;
    final generation = _indexGeneration;
    setState(() => _indexing = true);
    final files = <String>[];
    final pending = [widget.rootPath];
    var truncated = false;
    while (pending.isNotEmpty && !truncated) {
      final batch = [for (var i = 0; i < 4 && pending.isNotEmpty; i++) pending.removeLast()];
      final results = await Future.wait(
        batch.map((dir) => widget.files.browse(dir).then<FileBrowseResult?>((b) => b, onError: (_) => null)),
      );
      if (!mounted || generation != _indexGeneration) return;
      for (final browse in results.nonNulls) {
        for (final entry in browse.entries) {
          if (entry.name.startsWith('.')) continue;
          final path = entryPath(browse, entry);
          if (entry.isDir) {
            if (!_skippedDirs.contains(entry.name)) pending.add(path);
          } else if (files.length < _maxIndexedFiles) {
            files.add(path);
          } else {
            truncated = true;
          }
        }
      }
    }
    if (!mounted || generation != _indexGeneration) return;
    setState(() {
      _index = files;
      _indexing = false;
      _indexTruncated = truncated;
    });
  }

  String _relative(String path) {
    final root = widget.rootPath.endsWith('/') ? widget.rootPath : '${widget.rootPath}/';
    return path.startsWith(root) ? path.substring(root.length) : path;
  }

  List<String> _matches() {
    final query = _query.text.trim().toLowerCase().replaceAll(' ', '');
    final index = _index;
    if (query.isEmpty || index == null) return const [];
    final scored = <(String, int)>[];
    for (final path in index) {
      final score = fuzzyScore(query, _relative(path).toLowerCase());
      if (score != null) scored.add((path, score));
    }
    scored.sort((a, b) {
      final byScore = b.$2.compareTo(a.$2);
      return byScore != 0 ? byScore : a.$1.length.compareTo(b.$1.length);
    });
    return [for (final (path, _) in scored.take(_maxResults)) path];
  }

  Widget _buildResults(ThemeData theme) {
    final matches = _matches();
    if (matches.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Text(
          _indexing ? 'Indexing files…' : 'No matching files',
          style: DeskconnText.body.copyWith(color: theme.hintColor),
        ),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 16),
      itemCount: matches.length + (_indexTruncated ? 1 : 0),
      itemBuilder: (context, index) {
        if (index == matches.length) {
          return Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              'Only the first $_maxIndexedFiles files are searched.',
              style: DeskconnText.body.copyWith(color: theme.hintColor),
            ),
          );
        }
        final path = matches[index];
        final relative = _relative(path);
        final slash = relative.lastIndexOf('/');
        final color = gitStatusColor(_status[path]);
        return InkWell(
          onTap: () => widget.onOpenFile(path),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  relative.substring(slash + 1),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: DeskconnText.body.copyWith(color: color, fontWeight: FontWeight.w600),
                ),
                if (slash > 0)
                  Text(
                    relative.substring(0, slash),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: DeskconnText.caption.copyWith(color: theme.hintColor),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final rootName = _root.split('/').where((s) => s.isNotEmpty).lastOrNull ?? _root;
    final dirName = _dir.split('/').where((s) => s.isNotEmpty).lastOrNull ?? _dir;
    final rows = _children[_dir] ?? const <(String, FileEntry)>[];
    final active = widget.activePath;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(_atRoot ? 16 : 4, 12, 4, 8),
          child: Row(
            children: [
              if (!_atRoot)
                IconButton(
                  tooltip: 'Up one folder',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.arrow_back, size: 20),
                  onPressed: goUp,
                ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      (_atRoot ? rootName : dirName).toUpperCase(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        letterSpacing: 0.8,
                        fontWeight: FontWeight.w700,
                        color: gitStatusColor(_status[_dir]),
                      ),
                    ),
                    if (!_atRoot)
                      Text(
                        '$rootName/${_relative(_dir)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: DeskconnText.caption.copyWith(color: theme.hintColor),
                      ),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'Refresh',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.refresh, size: 20),
                onPressed: _refresh,
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          child: TextField(
            controller: _query,
            autocorrect: false,
            enableSuggestions: false,
            onTap: () => unawaited(_buildIndex()),
            onChanged: (_) {
              unawaited(_buildIndex());
              setState(() {});
            },
            decoration: InputDecoration(
              isDense: true,
              hintText: 'Go to file',
              prefixIcon: const Icon(Icons.search, size: 20),
              suffixIcon: _query.text.isEmpty
                  ? null
                  : IconButton(icon: const Icon(Icons.close, size: 18), onPressed: () => setState(_query.clear)),
              filled: true,
              contentPadding: const EdgeInsets.symmetric(vertical: 10),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
            ),
          ),
        ),
        if (_loading.contains(_dir) || (_indexing && _query.text.isNotEmpty))
          const LinearProgressIndicator(minHeight: 2),
        Expanded(
          child: _query.text.trim().isNotEmpty
              ? _buildResults(theme)
              : _error != null
              ? Padding(padding: const EdgeInsets.all(16), child: Text(_error!))
              : ListView.builder(
                  padding: const EdgeInsets.only(bottom: 16),
                  itemCount: rows.length,
                  itemBuilder: (context, index) {
                    final (path, entry) = rows[index];
                    final color = gitStatusColor(_status[path]);
                    final isActive = path == active;
                    final holdsActive = entry.isDir && active != null && _isInside(active, path);
                    return Material(
                      color: isActive ? theme.colorScheme.primary.withValues(alpha: 0.14) : Colors.transparent,
                      child: InkWell(
                        onTap: () => entry.isDir ? _open(path) : widget.onOpenFile(path),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 9, 8, 9),
                          child: Row(
                            children: [
                              Icon(
                                entry.isDir
                                    ? (holdsActive ? Icons.folder_open_outlined : Icons.folder_outlined)
                                    : Icons.insert_drive_file_outlined,
                                size: 18,
                                color: color ?? (entry.isDir ? theme.colorScheme.primary : theme.hintColor),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  entry.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: DeskconnText.body.copyWith(
                                    color: color,
                                    fontWeight: isActive || holdsActive ? FontWeight.w600 : null,
                                  ),
                                ),
                              ),
                              if (entry.isDir) Icon(Icons.chevron_right, size: 18, color: theme.hintColor),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}
