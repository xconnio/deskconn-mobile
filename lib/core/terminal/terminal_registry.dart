import 'dart:async';

import 'package:flutter/foundation.dart';

import '../background/background_work.dart';
import '../wamp/desktop_connection_manager.dart';
import 'terminal_controller.dart';

class TerminalTab {
  final String id;
  final TerminalController controller;
  String title;

  TerminalTab({required this.id, required this.controller, required this.title});
}

class TerminalGroup extends ChangeNotifier {
  final String realm;

  TerminalGroup(this.realm);

  final List<TerminalTab> _tabs = [];
  String? _activeId;
  int _nextId = 0;
  int _nextTabNumber = 1;

  List<TerminalTab> get tabs => List.unmodifiable(_tabs);

  @override
  void notifyListeners() {
    _syncBackgroundWork();
    super.notifyListeners();
  }

  /// Open terminals keep their desktop connected while the app is in the background, and show in
  /// the notification, until they are closed.
  void _syncBackgroundWork() {
    final id = 'terminals:$realm';
    final running = [
      for (final tab in _tabs)
        if (tab.controller.isActive) tab,
    ];
    if (running.isEmpty) {
      BackgroundWork.instance.remove(id);
      return;
    }
    // The kind of work only, as for transfers and forwards: the notification names the desktop.
    BackgroundWork.instance.add(
      BackgroundWorkItem(id: id, realm: realm, kind: BackgroundWorkKind.terminal, count: running.length),
    );
  }

  String? get activeId => _activeId;
  bool get isEmpty => _tabs.isEmpty;

  TerminalTab addTab(TerminalController controller) {
    final tab = TerminalTab(id: 't${_nextId++}', controller: controller, title: 'Terminal ${_nextTabNumber++}');
    controller.terminal.onTitleChange = (title) {
      if (title.trim().isEmpty) return;
      tab.title = title;
      notifyListeners();
    };
    // Followed whether or not a screen shows it: a tab whose shell exits closes, and one that
    // stops running leaves the notification.
    controller.activity.addListener(notifyListeners);
    controller.addExitListener(() => closeTab(tab.id));
    _tabs.add(tab);
    _activeId = tab.id;
    notifyListeners();
    return tab;
  }

  void selectTab(String id) {
    if (_activeId == id || !_tabs.any((t) => t.id == id)) return;
    _activeId = id;
    notifyListeners();
  }

  /// Closes a tab, ending its session on the desktop.
  void closeTab(String id) {
    final index = _tabs.indexWhere((t) => t.id == id);
    if (index == -1) return;
    final tab = _tabs.removeAt(index);
    _unfollow(tab);
    tab.controller.dispose();
    if (_activeId == id) {
      _activeId = _tabs.isEmpty ? null : _tabs[index.clamp(0, _tabs.length - 1)].id;
    }
    notifyListeners();
  }

  void pruneInactive() {
    final inactive = [
      for (final tab in _tabs)
        if (!tab.controller.isActive) tab,
    ];
    if (inactive.isEmpty) return;
    for (final tab in inactive) {
      _tabs.remove(tab);
      _unfollow(tab);
    }
    // Let go of, so a retry one still has pending doesn't attach it again with no tab for it.
    for (final tab in inactive) {
      tab.controller.dispose(endSession: false);
    }
    if (_activeId != null && !_tabs.any((t) => t.id == _activeId)) {
      _activeId = _tabs.isEmpty ? null : _tabs.first.id;
    }
    notifyListeners();
  }

  void _unfollow(TerminalTab tab) => tab.controller.activity.removeListener(notifyListeners);

  /// Closes every tab, done once their sessions are ended on the desktop.
  Future<void> closeAll() async {
    // Out of the group first: a closing tab's exit would otherwise remove it from the list being
    // closed.
    final tabs = List.of(_tabs);
    _tabs.clear();
    _activeId = null;
    for (final tab in tabs) {
      _unfollow(tab);
    }
    final closing = [for (final tab in tabs) tab.controller.close()];
    notifyListeners();
    await Future.wait(closing);
  }
}

class TerminalRegistry {
  static final _instance = TerminalRegistry._();
  factory TerminalRegistry() => _instance;
  TerminalRegistry._();

  final Map<String, TerminalGroup> _groups = {};

  TerminalGroup groupFor(String realm) => _groups.putIfAbsent(realm, () => TerminalGroup(realm));

  TerminalGroup? getActive(String realm) {
    final group = _groups[realm];
    if (group == null) return null;
    group.pruneInactive();
    if (group.isEmpty) {
      _groups.remove(realm);
      return null;
    }
    return group;
  }

  /// Lets go of the realm's persistent terminal sessions while the app is in the background.
  Future<void> suspend(String realm) async {
    final group = _groups[realm];
    if (group == null) return;
    await Future.wait([for (final tab in group.tabs) tab.controller.suspend()]);
  }

  /// Attaches every suspended terminal again, but those on [waiting] desktops, which wait for
  /// their connection to be restored.
  void resumeAll({Set<String> waiting = const {}}) {
    for (final realm in _groups.keys) {
      if (!waiting.contains(realm)) resume(realm);
    }
  }

  /// Attaches the realm's terminals again once the app is back.
  void resume(String realm) {
    for (final tab in _groups[realm]?.tabs ?? const <TerminalTab>[]) {
      unawaited(tab.controller.resume());
    }
  }

  /// Closes the realm's terminals and then, unless [release] is false, its connection, which
  /// ending their sessions needs.
  Future<void> closeTerminal(String realm, {bool release = true}) async {
    final group = _groups.remove(realm);
    await group?.closeAll();
    if (release) await DesktopConnectionManager().release(realm);
  }
}
