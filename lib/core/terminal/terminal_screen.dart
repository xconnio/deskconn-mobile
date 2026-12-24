import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:deskconn_mobile_app/theme/system_ui.dart';
import 'package:deskconn_mobile_app/theme/terminal_colors.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:xterm/core.dart';
import 'package:xterm/ui.dart' hide TerminalController;
import 'package:xterm/ui.dart' as xterm show SelectionMode, TerminalController;
import 'terminal_controller.dart';
import 'terminal_launcher.dart';
import 'terminal_session_store.dart';
import 'terminal_sessions_sheet.dart';
import 'terminal_stream.dart' show TerminalSessionInfo;
import 'terminal_link_highlighter.dart';
import 'terminal_links.dart';
import 'terminal_registry.dart';
import 'terminal_selection_math.dart';
import 'terminal_theme.dart';
import 'toolbar.dart';

void _log(String msg) => debugPrint('[TerminalScreen ${DateTime.now().millisecondsSinceEpoch}] $msg');

class TerminalScreen extends StatelessWidget {
  final String realm;
  final String desktopName;
  final bool webRtcEnabled;

  const TerminalScreen({super.key, required this.realm, required this.desktopName, required this.webRtcEnabled});

  @override
  Widget build(BuildContext context) {
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: DeskconnSystemUi.darkScreen,
      child: Scaffold(
        backgroundColor: DeskconnTerminal.background,
        body: TerminalTabsView(realm: realm, desktopName: desktopName, webRtcEnabled: webRtcEnabled),
      ),
    );
  }
}

class TerminalTabsView extends StatefulWidget {
  final String realm;
  final String desktopName;
  final bool webRtcEnabled;
  final bool embedded;
  final VoidCallback? onRequestClose;

  const TerminalTabsView({
    super.key,
    required this.realm,
    required this.desktopName,
    required this.webRtcEnabled,
    this.embedded = false,
    this.onRequestClose,
  });

  @override
  State<TerminalTabsView> createState() => _TerminalTabsViewState();
}

class _TerminalTabsViewState extends State<TerminalTabsView> {
  late final TerminalGroup _group;
  bool _addingTab = false;
  bool _keyboardOpenOnSwitch = false;

  @override
  void initState() {
    super.initState();
    _group = TerminalRegistry().groupFor(widget.realm);
    _group.pruneInactive();
    _group.addListener(_onGroupChanged);
    if (_group.isEmpty) unawaited(_openTabs());
  }

  /// Resumes what runs on the desktop: its one session straight away, a choice among several, or
  /// a new session when none runs (or the desktop can't list them).
  Future<void> _openTabs() async {
    setState(() => _addingTab = true);
    final RunningSessions? running;
    try {
      running = await sessionsToResume(
        realm: widget.realm,
        desktopName: widget.desktopName,
        webRtcEnabled: widget.webRtcEnabled,
      );
    } finally {
      if (mounted) setState(() => _addingTab = false);
    }
    if (!mounted || !_group.isEmpty) return;
    final sessions = running?.sessions ?? const <TerminalSessionInfo>[];
    if (running == null || sessions.isEmpty) return _addTab();
    if (sessions.length == 1 && !running.elsewhere(sessions.single)) {
      await _resume([sessions.single], running);
      if (mounted && _group.isEmpty) await _addTab();
      return;
    }
    await _chooseAtStart(running);
  }

  /// The sessions running, to resume one, all, or start anew. Dismissing it leaves the terminal.
  Future<void> _chooseAtStart(RunningSessions running) async {
    // The list as last loaded, which ending a session in it changes.
    var latest = running.sessions;
    List<TerminalSessionInfo> resumable() => [
      for (final session in latest)
        if (!running.elsewhere(session)) session,
    ];
    _sessionsOpen = true;
    Object? choice;
    try {
      choice = await showModalBottomSheet<Object>(
        context: context,
        backgroundColor: DeskconnTerminal.bar,
        isScrollControlled: true,
        useSafeArea: true,
        shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
        builder: (sheetContext) => TerminalSessionsSheet(
          desktopName: widget.desktopName,
          load: () async => latest = await runningTerminalSessions(
            realm: widget.realm,
            desktopName: widget.desktopName,
            webRtcEnabled: widget.webRtcEnabled,
          ),
          openHere: () => const {},
          mine: running.mine.keys.toSet(),
          onChoose: (choice) => Navigator.of(sheetContext).pop(choice),
          onEnd: (session) => endTerminalSession(
            realm: widget.realm,
            desktopName: widget.desktopName,
            webRtcEnabled: widget.webRtcEnabled,
            id: session.id,
          ),
          // Only when some session isn't open on another device: taking them all over at once
          // would surprise.
          onResumeAll: resumable().isEmpty ? null : () => Navigator.of(sheetContext).pop(const ResumeAllSessions()),
          onNew: () => Navigator.of(sheetContext).pop(const StartNewSession()),
        ),
      );
    } finally {
      _sessionsOpen = false;
    }
    if (!mounted) return;
    switch (choice) {
      case OpenSession():
        await _openSession(choice);
      case ResumeAllSessions():
        await _resume(resumable(), running);
        if (mounted && _group.isEmpty) await _addTab();
      case StartNewSession():
        await _addTab();
      default:
        if (_group.isEmpty) _close();
    }
  }

  /// Opens [sessions] in tabs, with this app's tokens for the ones it had open.
  Future<void> _resume(List<TerminalSessionInfo> sessions, RunningSessions running) async {
    setState(() => _addingTab = true);
    try {
      for (final session in sessions) {
        try {
          final controller = await startNewTerminalTab(
            realm: widget.realm,
            desktopName: widget.desktopName,
            webRtcEnabled: widget.webRtcEnabled,
            resume: StoredTerminalSession(id: session.id, token: running.mine[session.id] ?? ''),
          );
          if (!mounted) {
            // The user left before seeing it: it runs on, to come back to next time.
            controller.dispose(endSession: false);
            return;
          }
          _group.addTab(controller);
        } catch (_) {}
      }
    } finally {
      if (mounted) setState(() => _addingTab = false);
    }
  }

  @override
  void dispose() {
    _group.removeListener(_onGroupChanged);
    super.dispose();
  }

  void _onGroupChanged() {
    if (!mounted) return;
    // With the sessions sheet open, closing waits for it (see _showSessions).
    if (_group.isEmpty && !_sessionsOpen) {
      _close();
      return;
    }
    setState(() {});
  }

  bool _sessionsOpen = false;

  /// Lists the sessions running on the desktop, to open one in a tab or end it.
  Future<void> _showSessions() async {
    // Tabs still opening could be for a session picked here.
    if (_addingTab) return;
    final mine = await TerminalSessionStore.instance.sessions(widget.realm);
    if (!mounted) return;
    _sessionsOpen = true;
    final SessionChoice? choice;
    try {
      choice = await showModalBottomSheet<SessionChoice>(
        context: context,
        backgroundColor: DeskconnTerminal.bar,
        isScrollControlled: true,
        useSafeArea: true,
        shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
        builder: (sheetContext) => TerminalSessionsSheet(
          desktopName: widget.desktopName,
          load: () => runningTerminalSessions(
            realm: widget.realm,
            desktopName: widget.desktopName,
            webRtcEnabled: widget.webRtcEnabled,
          ),
          openHere: () => {for (final tab in _group.tabs) ?tab.controller.sessionId},
          mine: {for (final session in mine) session.id},
          onChoose: (choice) => Navigator.of(sheetContext).pop(choice),
          // A tab showing it closes once the desktop reports the session ended.
          onEnd: (session) => endTerminalSession(
            realm: widget.realm,
            desktopName: widget.desktopName,
            webRtcEnabled: widget.webRtcEnabled,
            id: session.id,
          ),
        ),
      );
    } finally {
      _sessionsOpen = false;
    }
    if (!mounted) return;
    if (choice is OpenSession) {
      await _openSession(choice);
    } else if (_group.isEmpty) {
      _close();
    }
  }

  Future<void> _openSession(OpenSession choice) async {
    final open = _group.tabs.where((tab) => tab.controller.sessionId == choice.session.id).firstOrNull;
    if (open != null) {
      _group.selectTab(open.id);
      return;
    }
    setState(() => _addingTab = true);
    try {
      // The token the app has for it, if it had it open, attaches without a takeover.
      final stored = (await TerminalSessionStore.instance.sessions(
        widget.realm,
      )).where((session) => session.id == choice.session.id).firstOrNull;
      final controller = await startNewTerminalTab(
        realm: widget.realm,
        desktopName: widget.desktopName,
        webRtcEnabled: widget.webRtcEnabled,
        resume: StoredTerminalSession(id: choice.session.id, token: stored?.token ?? ''),
        takeover: choice.takeover,
      );
      if (!mounted) {
        controller.dispose(endSession: false);
        return;
      }
      _group.addTab(controller);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('Could not open the session: $e')));
      }
    } finally {
      if (mounted) {
        setState(() => _addingTab = false);
        // The last tab closed while the sheet was open, and none opened instead.
        if (_group.isEmpty) _close();
      }
    }
  }

  void _close() {
    if (widget.embedded) {
      widget.onRequestClose?.call();
    } else if (Navigator.canPop(context)) {
      Navigator.pop(context);
    }
  }

  Future<void> _addTab() async {
    if (_addingTab) return;
    setState(() => _addingTab = true);
    try {
      final controller = await startNewTerminalTab(
        realm: widget.realm,
        desktopName: widget.desktopName,
        webRtcEnabled: widget.webRtcEnabled,
      );
      if (!mounted) {
        controller.dispose();
        return;
      }
      _group.addTab(controller);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('Could not open a new tab: $e')));
      }
    } finally {
      if (mounted) setState(() => _addingTab = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tabs = _group.tabs;
    if (tabs.isEmpty) return const SizedBox.shrink();

    final activeIndex = tabs.indexWhere((t) => t.id == _group.activeId).clamp(0, tabs.length - 1);

    return SafeArea(
      top: !widget.embedded,
      bottom: false,
      child: Container(
        color: DeskconnTerminal.background,
        child: Column(
          children: [
            _TerminalTabBar(
              group: _group,
              tabs: tabs,
              activeId: _group.activeId,
              addingTab: _addingTab,
              onSelect: _group.selectTab,
              onClose: _group.closeTab,
              onAdd: _addTab,
              onSessions: _showSessions,
              onBeforeSwitch: () => _keyboardOpenOnSwitch = View.of(context).viewInsets.bottom > 0,
            ),
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  for (final (index, tab) in tabs.indexed)
                    Visibility(
                      key: ValueKey(tab.id),
                      visible: index == activeIndex,
                      maintainState: true,
                      maintainAnimation: true,
                      maintainSize: true,
                      child: TerminalPane(
                        controller: tab.controller,
                        active: index == activeIndex,
                        focusOnActivate: _keyboardOpenOnSwitch,
                        embedded: true,
                        onRequestClose: () => _group.closeTab(tab.id),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TerminalTabBar extends StatelessWidget {
  final TerminalGroup group;
  final List<TerminalTab> tabs;
  final String? activeId;
  final bool addingTab;
  final void Function(String id) onSelect;
  final void Function(String id) onClose;
  final VoidCallback onAdd;
  final VoidCallback onSessions;
  final VoidCallback onBeforeSwitch;

  const _TerminalTabBar({
    required this.group,
    required this.tabs,
    required this.activeId,
    required this.addingTab,
    required this.onSelect,
    required this.onClose,
    required this.onAdd,
    required this.onSessions,
    required this.onBeforeSwitch,
  });

  Future<void> _showSwitcher(BuildContext context) {
    onBeforeSwitch();
    return showModalBottomSheet<void>(
      context: context,
      backgroundColor: DeskconnTerminal.bar,
      isScrollControlled: true,
      useSafeArea: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(18))),
      builder: (sheetContext) => ListenableBuilder(
        listenable: group,
        builder: (_, _) => _TabSwitcherSheet(
          tabs: group.tabs,
          activeId: group.activeId,
          onSelect: (id) {
            Navigator.of(sheetContext).pop();
            onSelect(id);
          },
          onClose: (id) {
            if (group.tabs.length <= 1) Navigator.of(sheetContext).pop();
            onClose(id);
          },
          onAdd: () {
            Navigator.of(sheetContext).pop();
            onAdd();
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final activeTab = tabs.firstWhere((t) => t.id == activeId, orElse: () => tabs.first);
    return Container(
      height: 52,
      padding: const EdgeInsets.only(left: 4, right: 4),
      decoration: const BoxDecoration(
        color: DeskconnTerminal.bar,
        border: Border(bottom: BorderSide(color: DeskconnTerminal.border, width: 0.5)),
      ),
      child: Row(
        children: [
          Flexible(
            child: InkWell(
              onTap: () => _showSwitcher(context),
              borderRadius: BorderRadius.circular(10),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 30,
                      height: 30,
                      decoration: BoxDecoration(
                        color: kTerminalAccent.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: const Icon(Icons.terminal_rounded, size: 17, color: kTerminalAccent),
                    ),
                    const SizedBox(width: 10),
                    Flexible(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            activeTab.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: DeskconnTerminal.text,
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 1),
                          Text(
                            activeTab.controller.config.desktopName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: DeskconnTerminal.muted, fontSize: 11.5),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          IconButton(
            onPressed: () {
              onBeforeSwitch();
              onClose(activeTab.id);
            },
            tooltip: 'Close tab',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.close_rounded, size: 18, color: DeskconnTerminal.muted),
          ),
          addingTab
              ? const SizedBox(
                  width: 48,
                  height: 48,
                  child: Padding(
                    padding: EdgeInsets.all(15),
                    child: CircularProgressIndicator(strokeWidth: 2, color: kTerminalAccent),
                  ),
                )
              : IconButton(
                  onPressed: onAdd,
                  tooltip: 'New tab',
                  icon: const Icon(Icons.add_rounded, size: 24, color: DeskconnTerminal.text),
                ),
          const Spacer(),
          IconButton(
            onPressed: () {
              onBeforeSwitch();
              onSessions();
            },
            tooltip: 'Sessions',
            icon: const Icon(Icons.history_rounded, size: 22, color: DeskconnTerminal.text),
          ),
          IconButton(
            onPressed: () => _showSwitcher(context),
            tooltip: 'Tabs',
            icon: Container(
              width: 22,
              height: 22,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(5),
                border: Border.all(color: DeskconnTerminal.text, width: 1.6),
              ),
              child: Text(
                '${tabs.length}',
                style: const TextStyle(
                  color: DeskconnTerminal.text,
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  height: 1,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TabSwitcherSheet extends StatelessWidget {
  final List<TerminalTab> tabs;
  final String? activeId;
  final void Function(String id) onSelect;
  final void Function(String id) onClose;
  final VoidCallback onAdd;

  const _TabSwitcherSheet({
    required this.tabs,
    required this.activeId,
    required this.onSelect,
    required this.onClose,
    required this.onAdd,
  });

  static const _previewLines = 6;

  String _previewOf(TerminalTab tab) {
    final lines = tab.controller.preview.split('\n').where((line) => line.trim().isNotEmpty).toList();
    if (lines.length <= _previewLines) return lines.join('\n');
    return lines.sublist(lines.length - _previewLines).join('\n');
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.72,
      child: Column(
        children: [
          const SizedBox(height: 8),
          Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(color: DeskconnTerminal.border, borderRadius: BorderRadius.circular(2)),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 8, 4),
            child: Row(
              children: [
                const Icon(Icons.grid_view_rounded, size: 16, color: DeskconnTerminal.muted),
                const SizedBox(width: 8),
                const Text(
                  'Tabs',
                  style: TextStyle(color: DeskconnTerminal.text, fontSize: 16, fontWeight: FontWeight.w700),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: kTerminalAccent.withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '${tabs.length}',
                    style: const TextStyle(color: kTerminalAccent, fontSize: 12, fontWeight: FontWeight.w700),
                  ),
                ),
                const Spacer(),
                IconButton(
                  onPressed: onAdd,
                  tooltip: 'New tab',
                  icon: const Icon(Icons.add, color: DeskconnTerminal.text),
                ),
              ],
            ),
          ),
          Expanded(
            child: GridView.builder(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                crossAxisSpacing: 16,
                mainAxisSpacing: 18,
                childAspectRatio: 1.05,
              ),
              itemCount: tabs.length,
              itemBuilder: (context, index) => _card(tabs[index]),
            ),
          ),
        ],
      ),
    );
  }

  Widget _card(TerminalTab tab) {
    final active = tab.id == activeId;
    final card = GestureDetector(
      onTap: () => onSelect(tab.id),
      child: Container(
        decoration: BoxDecoration(color: DeskconnTerminal.surface, borderRadius: BorderRadius.circular(12)),
        // The outline is drawn over the content, which would otherwise cover it at the bottom.
        foregroundDecoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: active ? kTerminalAccent : DeskconnTerminal.border, width: active ? 1.5 : 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 7, 10, 6),
              child: Row(
                children: [
                  Icon(Icons.terminal, size: 13, color: active ? kTerminalAccent : DeskconnTerminal.muted),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      tab.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: active ? DeskconnTerminal.text : DeskconnTerminal.muted,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: Container(
                color: DeskconnTerminal.background,
                padding: const EdgeInsets.all(8),
                child: Text(
                  _previewOf(tab),
                  maxLines: _previewLines,
                  style: const TextStyle(
                    color: DeskconnTerminal.muted,
                    fontSize: 8,
                    fontFamily: 'monospace',
                    height: 1.35,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned.fill(child: card),
        Positioned(
          top: -18,
          right: -18,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => onClose(tab.id),
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: Container(
                width: 30,
                height: 30,
                decoration: BoxDecoration(
                  color: DeskconnTerminal.closeBadge,
                  shape: BoxShape.circle,
                  border: Border.all(color: DeskconnTerminal.bar, width: 2),
                  boxShadow: const [BoxShadow(color: DeskconnTerminal.shadow, blurRadius: 4, offset: Offset(0, 1))],
                ),
                child: const Icon(Icons.close_rounded, size: 18, color: DeskconnTerminal.text),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class TerminalPane extends StatefulWidget {
  final TerminalController controller;
  final bool active;
  final bool focusOnActivate;
  final bool embedded;
  final VoidCallback? onRequestClose;

  const TerminalPane({
    super.key,
    required this.controller,
    this.active = true,
    this.focusOnActivate = false,
    this.embedded = false,
    this.onRequestClose,
  });

  @override
  State<TerminalPane> createState() => _TerminalPaneState();
}

class _TerminalPaneState extends State<TerminalPane> with WidgetsBindingObserver {
  static const double _minFontSize = 8;
  static const double _maxFontSize = 32;
  static const Duration _tapTimeout = Duration(milliseconds: 500);

  final xterm.TerminalController _xtermController = xterm.TerminalController();
  final FocusNode _focusNode = FocusNode();
  late final bool _autofocus = widget.active;
  final GlobalKey _stackKey = GlobalKey();
  final GlobalKey<TerminalViewState> _viewKey = GlobalKey<TerminalViewState>();
  late final TerminalLinkRepaint _linkRepaint;
  final GlobalKey _linkAreaKey = GlobalKey();

  double _fontSize = 14;
  double _fontSizeOnScaleStart = 14;
  bool _isLoading = false;
  Object? _startError;
  late final VoidCallback _onStarted;
  late final void Function(Object error) _onError;
  _SelectionGeometry? _selectionGeometry;
  bool _draggingHandle = false;
  Offset _handleGrabOffset = Offset.zero;
  CellOffset? _dragAnchorCell;
  Offset? _pointerDownPosition;
  DateTime? _pointerDownTime;
  bool _keyboardWasOpenOnDown = false;
  String? _pendingLink;
  Offset? _pasteMenuAnchor;
  Timer? _longPressTimer;
  bool _shown = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _linkRepaint = TerminalLinkRepaint(widget.controller.terminal);
    _xtermController.addListener(_syncSelection);

    _isLoading = !widget.controller.isReady;
    // A tab still attached keeps its screen and scrollback in its terminal: shown as they are.
    _onStarted = () {
      if (!mounted) return;
      setState(() => _isLoading = false);
      _focusWhenShown();
      widget.controller.clearScreen();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.controller.requestRedraw();
      });
    };
    _onError = (e) {
      if (mounted) setState(() => _startError = e);
    };
    widget.controller
      ..onStarted = _onStarted
      ..onExit = _close
      ..onError = _onError;

    _log('attached realm=${widget.controller.config.realm} isReady=${widget.controller.isReady}');
  }

  @override
  void dispose() {
    _log('dispose — detaching callbacks');
    WidgetsBinding.instance.removeObserver(this);
    // Another screen showing the tab since keeps the callbacks it set.
    final controller = widget.controller;
    if (controller.onStarted == _onStarted) controller.onStarted = null;
    // Method tear-offs are equal, not identical.
    if (controller.onExit == _close) controller.onExit = null;
    if (controller.onError == _onError) controller.onError = null;
    // Leaving the screen keeps the tab, still attached, in its desktop's TerminalGroup: coming back
    // shows it as it is, and the open terminal keeps the app connected meanwhile (see
    // TerminalGroup). Only closing the tab ends it.
    _linkRepaint.dispose();
    _xtermController.removeListener(_syncSelection);
    _xtermController.dispose();
    _longPressTimer?.cancel();
    _focusNode.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final shown = TickerMode.valuesOf(context).enabled;
    if (shown && !_shown) _focusWhenShown();
    _shown = shown;
  }

  void _focusWhenShown() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.active && _shown && !_focusNode.hasFocus) _focusNode.requestFocus();
    });
  }

  @override
  void didUpdateWidget(TerminalPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.active && widget.focusOnActivate) _focusNode.requestFocus();
      });
    }
  }

  void _close() {
    if (!mounted) return;
    if (widget.embedded) {
      widget.onRequestClose?.call();
    } else {
      Navigator.pop(context);
    }
  }

  AppBar _launchAppBar() {
    return AppBar(
      backgroundColor: DeskconnTerminal.background,
      foregroundColor: DeskconnTerminal.foreground,
      systemOverlayStyle: DeskconnSystemUi.darkScreen,
      elevation: 0,
      title: Text(widget.controller.config.desktopName, style: const TextStyle(fontSize: 15)),
    );
  }

  Widget _chrome({PreferredSizeWidget? appBar, required Widget body}) {
    if (widget.embedded) return Container(color: DeskconnTerminal.background, child: body);
    return Scaffold(backgroundColor: DeskconnTerminal.background, appBar: appBar, body: body);
  }

  @override
  Widget build(BuildContext context) {
    if (_startError != null) {
      return _chrome(
        appBar: _launchAppBar(),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.error_outline, color: DeskconnTerminal.error, size: 48),
                const SizedBox(height: 16),
                const Text(
                  'Could not open terminal',
                  style: TextStyle(color: DeskconnTerminal.foreground, fontSize: 16),
                ),
                const SizedBox(height: 8),
                Text(
                  _startError.toString(),
                  style: const TextStyle(color: DeskconnTerminal.foregroundMuted, fontSize: 13),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 24),
                if (widget.controller.needsTakeover(_startError)) ...[
                  FilledButton(
                    onPressed: () {
                      setState(() {
                        _startError = null;
                        _isLoading = true;
                      });
                      unawaited(widget.controller.takeOver());
                    },
                    child: const Text('Open here'),
                  ),
                  const SizedBox(height: 12),
                ],
                OutlinedButton(
                  onPressed: _close,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: DeskconnTerminal.foreground,
                    side: const BorderSide(color: DeskconnTerminal.outline),
                  ),
                  child: const Text('Go back'),
                ),
              ],
            ),
          ),
        ),
      );
    }

    if (_isLoading) {
      return _chrome(
        appBar: _launchAppBar(),
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.terminal, color: DeskconnTerminal.placeholder, size: 48),
              const SizedBox(height: 20),
              const CircularProgressIndicator(color: DeskconnTerminal.foregroundSoft),
              const SizedBox(height: 20),
              Text(
                'Connecting to ${widget.controller.config.desktopName}…',
                style: const TextStyle(color: DeskconnTerminal.foregroundMuted, fontSize: 14),
              ),
            ],
          ),
        ),
      );
    }

    return _chrome(
      body: SafeArea(
        child: Stack(
          key: _stackKey,
          children: [
            Positioned.fill(
              child: Column(
                children: [
                  Expanded(
                    child: NotificationListener<SizeChangedLayoutNotification>(
                      onNotification: (_) {
                        WidgetsBinding.instance.addPostFrameCallback((_) => _syncSelection());
                        return false;
                      },
                      child: SizeChangedLayoutNotifier(child: _terminalArea()),
                    ),
                  ),
                  Toolbar(controller: widget.controller),
                ],
              ),
            ),
            ..._selectionOverlay(),
          ],
        ),
      ),
    );
  }

  Widget _terminalArea() {
    return Stack(
      key: _linkAreaKey,
      children: [
        Positioned.fill(
          child: NotificationListener<ScrollNotification>(
            onNotification: (_) {
              _linkRepaint.refresh();
              if (_xtermController.selection != null) {
                WidgetsBinding.instance.addPostFrameCallback((_) => _syncSelection());
              }
              return false;
            },
            child: Listener(
              onPointerDown: _handlePointerDown,
              onPointerMove: _handlePointerMove,
              onPointerUp: _handlePointerUp,
              onPointerCancel: (_) {
                _pointerDownPosition = null;
                _longPressTimer?.cancel();
              },
              child: GestureDetector(
                onScaleStart: (_) => _fontSizeOnScaleStart = _fontSize,
                onScaleUpdate: (details) {
                  if (details.pointerCount < 2) return;
                  final newSize = (_fontSizeOnScaleStart * details.scale).clamp(_minFontSize, _maxFontSize);
                  if ((newSize - _fontSize).abs() >= 0.5) {
                    setState(() => _fontSize = newSize);
                    WidgetsBinding.instance.addPostFrameCallback((_) => _syncSelection());
                  }
                },
                child: TerminalView(
                  widget.controller.terminal,
                  key: _viewKey,
                  controller: _xtermController,
                  focusNode: _focusNode,
                  theme: kTerminalTheme,
                  autofocus: _autofocus,
                  deleteDetection: defaultTargetPlatform == TargetPlatform.iOS,
                  keyboardType: TextInputType.text,
                  textStyle: TerminalStyle(fontSize: _fontSize),
                ),
              ),
            ),
          ),
        ),
        Positioned.fill(
          child: CustomPaint(
            painter: TerminalLinkPainter(
              terminal: widget.controller.terminal,
              theme: kTerminalTheme,
              textStyle: TerminalStyle(fontSize: _fontSize),
              textScaler: MediaQuery.textScalerOf(context),
              resolveOrigin: _linkOrigin,
              repaint: _linkRepaint,
            ),
          ),
        ),
      ],
    );
  }

  TextSelectionControls get _handleControls {
    switch (defaultTargetPlatform) {
      case TargetPlatform.iOS:
      case TargetPlatform.macOS:
        return cupertinoTextSelectionHandleControls;
      default:
        return materialTextSelectionHandleControls;
    }
  }

  List<Widget> _selectionOverlay() {
    final geometry = _selectionGeometry;
    final pasteAnchor = _pasteMenuAnchor;
    if (geometry == null && pasteAnchor != null) {
      return [
        Positioned.fill(
          child: AdaptiveTextSelectionToolbar.buttonItems(
            anchors: TextSelectionToolbarAnchors(primaryAnchor: pasteAnchor),
            buttonItems: [ContextMenuButtonItem(type: ContextMenuButtonType.paste, onPressed: _pasteFromClipboard)],
          ),
        ),
      ];
    }
    if (geometry == null) return const [];

    final controls = _handleControls;
    final lineHeight = geometry.lineHeight;
    final overlays = <Widget>[];

    if (!_draggingHandle) {
      final multiline = (geometry.end.dy - geometry.start.dy) > lineHeight / 2;
      final anchorX = multiline ? geometry.viewportWidth / 2 : (geometry.start.dx + geometry.end.dx) / 2;
      overlays.add(
        Positioned.fill(
          child: AdaptiveTextSelectionToolbar.buttonItems(
            anchors: TextSelectionToolbarAnchors(
              primaryAnchor: Offset(anchorX, geometry.start.dy),
              secondaryAnchor: Offset(anchorX, geometry.end.dy),
            ),
            buttonItems: [
              ContextMenuButtonItem(type: ContextMenuButtonType.copy, onPressed: _copySelection),
              ContextMenuButtonItem(type: ContextMenuButtonType.paste, onPressed: _pasteFromClipboard),
              ContextMenuButtonItem(type: ContextMenuButtonType.share, onPressed: _shareSelection),
              ContextMenuButtonItem(type: ContextMenuButtonType.selectAll, onPressed: _selectAll),
              ContextMenuButtonItem(type: ContextMenuButtonType.searchWeb, onPressed: _searchSelectionWeb),
            ],
          ),
        ),
      );
    }

    overlays.add(_selectionHandle(geometry, TextSelectionHandleType.left, true, controls));
    overlays.add(_selectionHandle(geometry, TextSelectionHandleType.right, false, controls));
    return overlays;
  }

  Widget _selectionHandle(
    _SelectionGeometry geometry,
    TextSelectionHandleType type,
    bool isStart,
    TextSelectionControls controls,
  ) {
    const minTouchSize = kMinInteractiveDimension;
    final size = controls.getHandleSize(geometry.lineHeight);
    final touchWidth = math.max(minTouchSize, size.width);
    final touchHeight = math.max(minTouchSize, size.height);
    final anchor = isStart ? geometry.start : geometry.end;
    final natural = anchor - controls.getHandleAnchor(type, geometry.lineHeight);

    final handleLeft = natural.dx.clamp(0.0, math.max(0.0, geometry.viewportWidth - size.width)).toDouble();
    final handleTop = natural.dy.clamp(0.0, math.max(0.0, geometry.viewportHeight - size.height)).toDouble();
    final left = (handleLeft - (touchWidth - size.width) / 2)
        .clamp(0.0, math.max(0.0, geometry.viewportWidth - touchWidth))
        .toDouble();
    final top = (handleTop - (touchHeight - size.height) / 2)
        .clamp(0.0, math.max(0.0, geometry.viewportHeight - touchHeight))
        .toDouble();
    final drawOffset = Offset(handleLeft - left, handleTop - top);

    return Positioned(
      left: left,
      top: top,
      width: touchWidth,
      height: touchHeight,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanStart: (details) => _startHandleDrag(isStart, details.globalPosition),
        onPanUpdate: (details) => _updateHandleDrag(isStart, details.globalPosition),
        onPanEnd: (_) => _endHandleDrag(),
        onPanCancel: _endHandleDrag,
        child: Padding(
          padding: EdgeInsets.only(left: drawOffset.dx, top: drawOffset.dy),
          child: _themedHandle(type, geometry.lineHeight),
        ),
      ),
    );
  }

  Widget _themedHandle(TextSelectionHandleType type, double lineHeight) {
    return TextSelectionTheme(
      data: TextSelectionTheme.of(
        context,
      ).copyWith(selectionHandleColor: kTerminalAccent, selectionColor: kTerminalSelection),
      child: CupertinoTheme(
        data: CupertinoTheme.of(context).copyWith(selectionHandleColor: kTerminalAccent),
        child: Builder(builder: (handleContext) => _handleControls.buildHandle(handleContext, type, lineHeight)),
      ),
    );
  }

  Offset? _linkOrigin() {
    final render = _viewKey.currentState?.renderTerminal;
    final stack = _linkAreaKey.currentContext?.findRenderObject() as RenderBox?;
    if (render == null || stack == null || !render.hasSize || !stack.hasSize) return null;
    return stack.globalToLocal(render.localToGlobal(render.getOffset(const CellOffset(0, 0))));
  }

  void _startHandleDrag(bool isStart, Offset globalPosition) {
    final geometry = _selectionGeometry;
    final stack = _linkAreaKey.currentContext?.findRenderObject() as RenderBox?;
    final selection = _xtermController.selection;
    if (geometry == null || stack == null || selection == null) return;
    final range = selection.normalized;
    setState(() {
      _draggingHandle = true;
      _dragAnchorCell = isStart ? range.end : range.begin;
      _handleGrabOffset = globalPosition - stack.localToGlobal(isStart ? geometry.start : geometry.end);
    });
  }

  void _updateHandleDrag(bool isStart, Offset globalPosition) {
    final render = _viewKey.currentState?.renderTerminal;
    final selection = _xtermController.selection;
    if (render == null || !render.hasSize || selection == null) return;

    final point = TerminalSelectionMath.handleDragPoint(
      isStart: isStart,
      position: render.globalToLocal(globalPosition - _handleGrabOffset),
      cellSize: render.cellSize,
    );
    final cell = render.getCellOffset(point);
    final moving = isStart ? cell : CellOffset(cell.x + 1, cell.y);

    final anchor = _dragAnchorCell ?? (isStart ? selection.normalized.end : selection.normalized.begin);
    final next = TerminalSelectionMath.rangeForEdge(moving: moving, anchor: anchor);
    if (next.begin.isEqual(next.end)) return;

    final buffer = widget.controller.terminal.buffer;
    _xtermController.setSelection(
      buffer.createAnchorFromOffset(next.begin),
      buffer.createAnchorFromOffset(next.end),
      mode: xterm.SelectionMode.line,
    );
  }

  void _endHandleDrag() {
    if (!_draggingHandle) return;
    setState(() {
      _draggingHandle = false;
      _dragAnchorCell = null;
    });
  }

  void _syncSelection() {
    if (!mounted) return;
    final selection = _xtermController.selection;
    final render = _viewKey.currentState?.renderTerminal;
    final stack = _linkAreaKey.currentContext?.findRenderObject() as RenderBox?;
    if (selection == null || render == null || stack == null) {
      if (_selectionGeometry != null) setState(() => _selectionGeometry = null);
      return;
    }
    if (!render.hasSize || !stack.hasSize) return;

    final cell = render.cellSize;
    final begin = selection.normalized.begin;
    final end = selection.normalized.end;
    final start = stack.globalToLocal(render.localToGlobal(render.getOffset(begin)));
    final endPoint = render.getOffset(CellOffset(end.x, end.y)) + Offset(0, cell.height);
    final geometry = _SelectionGeometry(
      start: start,
      end: stack.globalToLocal(render.localToGlobal(endPoint)),
      lineHeight: cell.height,
      viewportWidth: stack.size.width,
      viewportHeight: stack.size.height,
    );
    if ((_selectionGeometry?.matches(geometry) ?? false) && _pasteMenuAnchor == null) return;
    setState(() {
      _selectionGeometry = geometry;
      _pasteMenuAnchor = null;
    });
  }

  String? _takeSelectionText() {
    final selection = _xtermController.selection;
    if (selection == null) return null;
    final text = widget.controller.terminal.buffer.getText(selection);
    _xtermController.clearSelection();
    return text.trim().isEmpty ? null : text;
  }

  Future<void> _copySelection() async {
    final text = _takeSelectionText();
    if (text == null) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.showSnackBar(const SnackBar(content: Text('Copied to clipboard'), duration: Duration(seconds: 1)));
  }

  Future<void> _shareSelection() async {
    final text = _takeSelectionText();
    if (text == null) return;
    await SharePlus.instance.share(ShareParams(text: text));
  }

  Future<void> _searchSelectionWeb() async {
    final text = _takeSelectionText();
    if (text == null) return;
    final uri = Uri.tryParse('https://www.google.com/search?q=${Uri.encodeComponent(text.trim())}');
    if (uri == null) return;
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  Future<void> _pasteFromClipboard() async {
    _dismissPasteMenu();
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null || text.isEmpty) return;
    _xtermController.clearSelection();
    widget.controller.terminal.paste(text.replaceAll(RegExp(r'\r?\n'), '\r'));
  }

  void _dismissPasteMenu() {
    if (_pasteMenuAnchor != null && mounted) setState(() => _pasteMenuAnchor = null);
  }

  void _showPasteMenuIfNothingSelected(Offset globalPosition) {
    if (!mounted || _xtermController.selection != null) return;
    final stack = _linkAreaKey.currentContext?.findRenderObject() as RenderBox?;
    if (stack == null || !stack.hasSize) return;
    HapticFeedback.mediumImpact();
    setState(() => _pasteMenuAnchor = stack.globalToLocal(globalPosition));
  }

  void _selectAll() {
    final terminal = widget.controller.terminal;
    final buffer = terminal.buffer;
    _xtermController.setSelection(
      buffer.createAnchor(0, buffer.height - terminal.viewHeight),
      buffer.createAnchor(terminal.viewWidth, buffer.height - 1),
      mode: xterm.SelectionMode.line,
    );
  }

  void _handlePointerDown(PointerDownEvent event) {
    _dismissPasteMenu();
    final secondPointer = _longPressTimer?.isActive ?? false;
    _longPressTimer?.cancel();
    if (!secondPointer) {
      final position = event.position;
      _longPressTimer = Timer(
        kLongPressTimeout + const Duration(milliseconds: 20),
        () => _showPasteMenuIfNothingSelected(position),
      );
    }
    _pointerDownPosition = event.position;
    _pointerDownTime = DateTime.now();
    _keyboardWasOpenOnDown = _viewKey.currentState?.hasInputConnection ?? false;
    _pendingLink = _linkAt(event.position);
  }

  void _handlePointerMove(PointerMoveEvent event) {
    final downPosition = _pointerDownPosition;
    if (downPosition != null && (event.position - downPosition).distance > kTouchSlop) _longPressTimer?.cancel();
  }

  void _handlePointerUp(PointerUpEvent event) {
    _longPressTimer?.cancel();
    final downPosition = _pointerDownPosition;
    final downTime = _pointerDownTime;
    final link = _pendingLink;
    _pendingLink = null;
    _pointerDownPosition = null;
    _pointerDownTime = null;
    if (link == null || downPosition == null || downTime == null) return;
    if ((event.position - downPosition).distance > kTouchSlop) return;
    if (DateTime.now().difference(downTime) > _tapTimeout) return;
    if (!_keyboardWasOpenOnDown) _viewKey.currentState?.closeKeyboard();
    _openLink(link);
  }

  String? _linkAt(Offset globalPosition) {
    final render = _viewKey.currentState?.renderTerminal;
    if (render == null || !render.hasSize) return null;
    return TerminalLinks.urlAt(widget.controller.terminal, render.getCellOffset(render.globalToLocal(globalPosition)));
  }

  void _openLink(String link) {
    final uri = Uri.tryParse(link.contains('://') ? link : 'https://$link');
    if (uri == null) return;
    unawaited(launchUrl(uri, mode: LaunchMode.externalApplication));
  }
}

class _SelectionGeometry {
  final Offset start;
  final Offset end;
  final double lineHeight;
  final double viewportWidth;
  final double viewportHeight;

  const _SelectionGeometry({
    required this.start,
    required this.end,
    required this.lineHeight,
    required this.viewportWidth,
    required this.viewportHeight,
  });

  bool matches(_SelectionGeometry other) {
    return (start - other.start).distance < 1 &&
        (end - other.end).distance < 1 &&
        lineHeight == other.lineHeight &&
        viewportWidth == other.viewportWidth &&
        viewportHeight == other.viewportHeight;
  }
}
