import 'package:deskconn_mobile_app/theme/terminal_colors.dart';
import 'package:flutter/material.dart';

import 'terminal_stream.dart';

/// What the user chose for a session in [TerminalSessionsSheet].
sealed class SessionChoice {
  const SessionChoice(this.session);
  final TerminalSessionInfo session;
}

/// Open the session in a tab, taking it over from another device if [takeover].
class OpenSession extends SessionChoice {
  const OpenSession(super.session, {this.takeover = false});
  final bool takeover;
}

/// What the user chose when the terminal opened with several sessions running.
sealed class TerminalStartChoice {
  const TerminalStartChoice();
}

/// Open every session that isn't open on another device.
class ResumeAllSessions extends TerminalStartChoice {
  const ResumeAllSessions();
}

/// Start a new session instead.
class StartNewSession extends TerminalStartChoice {
  const StartNewSession();
}

/// The sessions running on a desktop, for the user to open one in a tab or end it. Sessions open
/// in a tab here say so; ones open on another device are taken over after asking, and ending a
/// busy one asks first.
class TerminalSessionsSheet extends StatefulWidget {
  const TerminalSessionsSheet({
    super.key,
    required this.desktopName,
    required this.load,
    required this.openHere,
    this.mine = const {},
    required this.onChoose,
    required this.onEnd,
    this.onResumeAll,
    this.onNew,
  });

  final String desktopName;
  final Future<List<TerminalSessionInfo>> Function() load;

  /// The IDs of the sessions open in this app's tabs.
  final Set<String> Function() openHere;

  /// The IDs of the sessions this app had open: one still shown as attached is this phone's own,
  /// from before the app stopped, and opens again without taking it over.
  final Set<String> mine;
  final void Function(SessionChoice choice) onChoose;
  final Future<void> Function(TerminalSessionInfo session) onEnd;

  /// Given when the terminal is opening, for buttons to resume every session or start a new one.
  final VoidCallback? onResumeAll;
  final VoidCallback? onNew;

  @override
  State<TerminalSessionsSheet> createState() => _TerminalSessionsSheetState();
}

class _TerminalSessionsSheetState extends State<TerminalSessionsSheet> {
  late Future<List<TerminalSessionInfo>> _sessions = widget.load();
  final Set<String> _ending = {};

  void _reload() {
    final sessions = widget.load();
    setState(() {
      _sessions = sessions;
    });
  }

  Future<void> _open(TerminalSessionInfo session) async {
    final here = widget.openHere().contains(session.id);
    if (!here && session.attached && !widget.mine.contains(session.id)) {
      final takeOver = await _confirm(
        title: 'Open here?',
        message: 'This session is open on another device. Opening it here closes it there; it keeps running.',
        action: 'Open here',
      );
      if (!takeOver || !mounted) return;
      widget.onChoose(OpenSession(session, takeover: true));
      return;
    }
    widget.onChoose(OpenSession(session));
  }

  Future<void> _end(TerminalSessionInfo session) async {
    final running = session.busy == true && session.foregroundCommand.isNotEmpty ? session.foregroundCommand : null;
    final confirmed = await _confirm(
      title: 'End session?',
      message: running != null
          ? '$running is running in it. Ending the session stops it.'
          : 'The shell and anything it runs stop on ${widget.desktopName}.',
      action: 'End',
      destructive: true,
    );
    if (!confirmed || !mounted) return;
    setState(() => _ending.add(session.id));
    try {
      await widget.onEnd(session);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('Could not end the session: $e')));
      }
    } finally {
      if (mounted) {
        _ending.remove(session.id);
        _reload();
      }
    }
  }

  Future<bool> _confirm({
    required String title,
    required String message,
    required String action,
    bool destructive = false,
  }) async {
    final scheme = Theme.of(context).colorScheme;
    final result = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: destructive ? TextButton.styleFrom(foregroundColor: scheme.error) : null,
            child: Text(action),
          ),
        ],
      ),
    );
    return result ?? false;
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
                const Icon(Icons.history_rounded, size: 16, color: DeskconnTerminal.muted),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    widget.onResumeAll != null
                        ? 'Resume a session on ${widget.desktopName}'
                        : 'Sessions on ${widget.desktopName}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: DeskconnTerminal.text, fontSize: 16, fontWeight: FontWeight.w700),
                  ),
                ),
                IconButton(
                  onPressed: _reload,
                  tooltip: 'Refresh',
                  icon: const Icon(Icons.refresh_rounded, color: DeskconnTerminal.text),
                ),
              ],
            ),
          ),
          if (widget.onResumeAll != null || widget.onNew != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: Row(
                children: [
                  if (widget.onResumeAll != null)
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: widget.onResumeAll,
                        // The terminal's own colours: the app theme's are for its light pages.
                        style: FilledButton.styleFrom(
                          backgroundColor: DeskconnTerminal.accent,
                          foregroundColor: DeskconnTerminal.foreground,
                        ),
                        icon: const Icon(Icons.restore_rounded, size: 18),
                        label: const Text('Resume all'),
                      ),
                    ),
                  if (widget.onResumeAll != null && widget.onNew != null) const SizedBox(width: 12),
                  if (widget.onNew != null)
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: widget.onNew,
                        style: OutlinedButton.styleFrom(
                          foregroundColor: DeskconnTerminal.text,
                          side: const BorderSide(color: DeskconnTerminal.border),
                        ),
                        icon: const Icon(Icons.add_rounded, size: 18),
                        label: const Text('New session'),
                      ),
                    ),
                ],
              ),
            ),
          Expanded(
            child: FutureBuilder<List<TerminalSessionInfo>>(
              future: _sessions,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const Center(child: CircularProgressIndicator(strokeWidth: 2, color: DeskconnTerminal.accent));
                }
                if (snapshot.hasError) {
                  return _message(
                    isTerminalStreamUnsupported(snapshot.error!)
                        ? 'This desktop runs an older Deskconn, without sessions that keep running.'
                        : 'Could not load the sessions.',
                  );
                }
                final sessions = snapshot.data ?? const [];
                if (sessions.isEmpty) return _message('No sessions are running.');
                final here = widget.openHere();
                return ListView.separated(
                  padding: const EdgeInsets.fromLTRB(8, 4, 8, 16),
                  itemCount: sessions.length,
                  separatorBuilder: (_, _) => const Divider(height: 1, color: DeskconnTerminal.border),
                  itemBuilder: (context, index) => _row(sessions[index], here.contains(sessions[index].id)),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _message(String text) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: const TextStyle(color: DeskconnTerminal.muted),
      ),
    ),
  );

  Widget _row(TerminalSessionInfo session, bool here) {
    final details = [
      if (session.cwd.isNotEmpty) session.cwd,
      if (session.created != null) 'started ${_ago(session.created!)}',
    ].join(' · ');
    final badge = here
        ? 'Open in a tab'
        : session.attached && !widget.mine.contains(session.id)
        ? 'Open on another device'
        : null;
    return ListTile(
      key: ValueKey(session.id),
      onTap: _ending.contains(session.id) ? null : () => _open(session),
      leading: Icon(
        session.busy == true ? Icons.play_circle_outline_rounded : Icons.terminal_rounded,
        color: here ? DeskconnTerminal.accent : DeskconnTerminal.muted,
      ),
      title: Text(
        session.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(color: DeskconnTerminal.text, fontWeight: FontWeight.w600),
      ),
      subtitle: Text(
        [?badge, if (details.isNotEmpty) details].join('\n'),
        maxLines: 3,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(color: DeskconnTerminal.muted, fontSize: 12.5),
      ),
      isThreeLine: badge != null && details.isNotEmpty,
      trailing: _ending.contains(session.id)
          ? const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2, color: DeskconnTerminal.accent),
            )
          : IconButton(
              onPressed: () => _end(session),
              tooltip: 'End session',
              icon: const Icon(Icons.stop_circle_outlined, color: DeskconnTerminal.muted),
            ),
    );
  }

  static String _ago(DateTime created) {
    final elapsed = DateTime.now().difference(created.toLocal());
    if (elapsed.inMinutes < 1) return 'just now';
    if (elapsed.inHours < 1) return '${elapsed.inMinutes} min ago';
    if (elapsed.inDays < 1) return '${elapsed.inHours} h ago';
    return '${elapsed.inDays} d ago';
  }
}
