import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';

enum TactileHaptic {
  none,
  selection,
  light,
  medium,
}

/// Unified tactile press feedback following design-engineering motion principles:
/// - Fast ease-out scale-down (~0.965) on press for immediate response
/// - Interruptible subtle spring bounce on release (no sluggish linear snap)
/// - Crisp optional haptic tick
/// - Respects platform reduced-motion accessibility setting
class TactilePress extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final bool enabled;
  final double pressedScale;
  final TactileHaptic haptic;
  final BorderRadius? borderRadius;

  const TactilePress({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.enabled = true,
    this.pressedScale = 0.965,
    this.haptic = TactileHaptic.selection,
    this.borderRadius,
  });

  @override
  State<TactilePress> createState() => _TactilePressState();
}

class _TactilePressState extends State<TactilePress>
    with SingleTickerProviderStateMixin {
  static const _pressCurve = Cubic(0.23, 1.0, 0.32, 1.0);
  static const _releaseSpring = SpringDescription(
    mass: 1.0,
    stiffness: 420.0,
    damping: 25.0,
  );

  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      value: 1.0,
      lowerBound: 0.88,
      upperBound: 1.06,
    );
  }

  @override
  void didUpdateWidget(covariant TactilePress oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled && oldWidget.enabled && _controller.value != 1.0) {
      _controller.stop();
      _controller.value = 1.0;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  bool get _interactive =>
      widget.enabled && (widget.onTap != null || widget.onLongPress != null);

  void _triggerHaptic() {
    switch (widget.haptic) {
      case TactileHaptic.none:
        return;
      case TactileHaptic.selection:
        HapticFeedback.selectionClick();
      case TactileHaptic.light:
        HapticFeedback.lightImpact();
      case TactileHaptic.medium:
        HapticFeedback.mediumImpact();
    }
  }

  void _animateDown() {
    if (!_interactive) return;
    if (MediaQuery.disableAnimationsOf(context)) return;
    _controller.animateTo(
      widget.pressedScale,
      duration: const Duration(milliseconds: 110),
      curve: _pressCurve,
    );
  }

  void _animateUp() {
    if (MediaQuery.disableAnimationsOf(context)) {
      _controller.value = 1.0;
      return;
    }
    final sim = SpringSimulation(_releaseSpring, _controller.value, 1.0, 0.4);
    _controller.animateWith(sim);
  }

  @override
  Widget build(BuildContext context) {
    Widget content = AnimatedBuilder(
      animation: _controller,
      child: widget.child,
      builder: (context, child) => Transform.scale(
        scale: _controller.value,
        alignment: Alignment.center,
        child: child,
      ),
    );

    if (!_interactive) return content;

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => _animateDown(),
      onTapUp: (_) => _animateUp(),
      onTapCancel: _animateUp,
      onTap: widget.onTap == null
          ? null
          : () {
              _triggerHaptic();
              widget.onTap!();
            },
      onLongPress: widget.onLongPress == null
          ? null
          : () {
              HapticFeedback.mediumImpact();
              _animateUp();
              widget.onLongPress!();
            },
      child: content,
    );
  }
}
