import 'package:flutter/widgets.dart';

/// Reports a two-finger pinch as a scale relative to where the pinch started.
///
/// It watches raw pointers instead of joining the gesture arena, so one-finger
/// scrolling, taps and text selection in [child] keep working as before.
class PinchListener extends StatefulWidget {
  final VoidCallback onStart;
  final ValueChanged<double> onUpdate;
  final VoidCallback? onEnd;
  final Widget child;

  const PinchListener({super.key, required this.onStart, required this.onUpdate, this.onEnd, required this.child});

  @override
  State<PinchListener> createState() => _PinchListenerState();
}

class _PinchListenerState extends State<PinchListener> {
  final Map<int, Offset> _pointers = {};
  double? _startDistance;

  double get _distance {
    final points = _pointers.values.take(2).toList();
    return (points[0] - points[1]).distance;
  }

  void _down(PointerDownEvent event) {
    _pointers[event.pointer] = event.position;
    if (_pointers.length == 2) {
      _startDistance = _distance;
      widget.onStart();
    }
  }

  void _move(PointerMoveEvent event) {
    if (!_pointers.containsKey(event.pointer)) return;
    _pointers[event.pointer] = event.position;
    final start = _startDistance;
    if (start == null || start == 0 || _pointers.length < 2) return;
    widget.onUpdate(_distance / start);
  }

  void _up(PointerEvent event) {
    _pointers.remove(event.pointer);
    if (_startDistance != null && _pointers.length < 2) {
      _startDistance = null;
      widget.onEnd?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerDown: _down,
      onPointerMove: _move,
      onPointerUp: _up,
      onPointerCancel: _up,
      child: widget.child,
    );
  }
}
