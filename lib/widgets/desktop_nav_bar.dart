import 'package:deskconn_mobile_app/theme/colors.dart';
import 'package:deskconn_mobile_app/theme/motion.dart';
import 'package:deskconn_mobile_app/theme/overlay.dart';
import 'package:deskconn_mobile_app/theme/system_ui.dart';
import 'package:deskconn_mobile_app/theme/type_scale.dart';
import 'package:deskconn_mobile_app/widgets/nav_destination.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// The Machines / Apps / Settings bar, at the bottom of a desktop, its overlays and the machines
/// home screen. It looks the same on every tab and screen and follows the app's theme; the selected
/// tab gets a soft pill behind its icon. The phone's own navigation area below takes the bar's
/// colour, so the two read as one surface.
class DesktopNavBar extends StatefulWidget {
  final bool settingsSelected;
  final bool machinesSelected;
  final VoidCallback onMachineTap;
  final VoidCallback onWindowsTap;
  final VoidCallback onSettingsTap;

  const DesktopNavBar({
    super.key,
    required this.onMachineTap,
    required this.onWindowsTap,
    required this.onSettingsTap,
    this.settingsSelected = false,
    this.machinesSelected = false,
  });

  @override
  State<DesktopNavBar> createState() => _DesktopNavBarState();
}

class _DesktopNavBarState extends State<DesktopNavBar> {
  bool _fromSystemEdge = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = DeskconnPalette.of(context);
    final appsSelected = !widget.settingsSelected && !widget.machinesSelected;

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: DeskconnSystemUi.overlayStyle(theme.brightness).copyWith(systemNavigationBarColor: palette.surface),
      child: GestureDetector(
        onVerticalDragStart: (details) {
          final screenHeight = MediaQuery.sizeOf(context).height;
          _fromSystemEdge =
              details.globalPosition.dy >= screenHeight - MediaQuery.systemGestureInsetsOf(context).bottom;
        },
        onVerticalDragEnd: (details) {
          if (!_fromSystemEdge && (details.primaryVelocity ?? 0) < -300) widget.onWindowsTap();
        },
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: palette.surface,
            border: Border(top: BorderSide(color: palette.cardBorder)),
          ),
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: [
                  _DesktopNavBarItem(
                    destination: DeskconnDestination.machines,
                    onTap: widget.onMachineTap,
                    selected: widget.machinesSelected,
                  ),
                  _DesktopNavBarItem(
                    destination: DeskconnDestination.apps,
                    onTap: widget.onWindowsTap,
                    selected: appsSelected,
                  ),
                  _DesktopNavBarItem(
                    destination: DeskconnDestination.settings,
                    onTap: widget.onSettingsTap,
                    selected: widget.settingsSelected,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DesktopNavBarItem extends StatelessWidget {
  final DeskconnDestination destination;
  final VoidCallback onTap;
  final bool selected;

  const _DesktopNavBarItem({required this.destination, required this.onTap, this.selected = false});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final palette = DeskconnPalette.of(context);
    final color = selected ? scheme.primary : palette.muted;

    return Expanded(
      child: Material(
        type: MaterialType.transparency,
        // The pill is the tap feedback, as in Material 3's navigation bar: a ripple across the whole
        // item as well would show the selection twice.
        child: InkWell(
          onTap: onTap,
          splashFactory: NoSplash.splashFactory,
          highlightColor: Colors.transparent,
          hoverColor: Colors.transparent,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                AnimatedContainer(
                  duration: DeskconnMotion.normal,
                  curve: Curves.easeOut,
                  padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 4),
                  decoration: BoxDecoration(
                    color: selected ? scheme.primary.withValues(alpha: 0.12) : null,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Icon(destination.icon, size: 22, color: color),
                ),
                const SizedBox(height: 4),
                Text(
                  destination.label,
                  style: DeskconnText.caption.copyWith(
                    color: color,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The wallpaper a desktop shows until it has its own.
class DefaultWallpaper extends StatelessWidget {
  const DefaultWallpaper({super.key});

  @override
  Widget build(BuildContext context) {
    return const DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [DeskconnOverlay.wallpaperStart, DeskconnOverlay.wallpaperMid, DeskconnOverlay.wallpaperEnd],
        ),
      ),
    );
  }
}
