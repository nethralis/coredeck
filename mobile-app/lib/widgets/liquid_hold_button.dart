import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';

import 'tactile_press.dart';

/// Hold-only tactile liquid rise & spring scale-up button.
///
/// Key guarantees:
/// - Tracks raw pointer press/hold without interfering with Scrollable, GestureDetector,
///   or Draggable gesture arenas.
/// - Immediately cancels hold if the user scrolls (pointer displacement > 10px OR
///   ancestor Scrollable `isScrollingNotifier` fires) — ZERO animation during scrolling
///   so scrolling remains locked at 60 FPS.
/// - ONLY while actively pressed/held: animates a sleek dual-crest liquid wave rising
///   smoothly from the bottom edge (CustomPainter clipped to [borderRadius]) + subtle
///   spring scale-up ([holdScale], default 1.035) + crisp haptic tick.
/// - On release/cancel: drains back smoothly with Emil's ease-out (180ms).
/// - Completely stops all AnimationControllers when idle (0% idle CPU/GPU).
class LiquidHoldButton extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final GestureLongPressStartCallback? onLongPressStart;
  final GestureLongPressMoveUpdateCallback? onLongPressMoveUpdate;
  final GestureLongPressEndCallback? onLongPressEnd;
  final VoidCallback? onLongPressCancel;
  final bool enabled;
  final Color? liquidColor;
  final BorderRadius borderRadius;
  final double holdScale;
  final TactileHaptic haptic;

  /// When true (default), any pointer displacement > 10px cancels the liquid hold.
  /// Set to false for horizontal hold-and-slide gestures (e.g. Alt+Tab switcher) so
  /// horizontal sliding keeps the liquid active while vertical scroll still cancels.
  final bool cancelOnHorizontalDrag;

  const LiquidHoldButton({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.onLongPressStart,
    this.onLongPressMoveUpdate,
    this.onLongPressEnd,
    this.onLongPressCancel,
    this.enabled = true,
    this.liquidColor,
    this.borderRadius = const BorderRadius.all(Radius.circular(16)),
    this.holdScale = 1.035,
    this.haptic = TactileHaptic.selection,
    this.cancelOnHorizontalDrag = true,
  });

  @override
  State<LiquidHoldButton> createState() => _LiquidHoldButtonState();
}

class _LiquidHoldButtonState extends State<LiquidHoldButton>
    with TickerProviderStateMixin {
  static const double _scrollCancelSlopPx = 9.0;
  static const Duration _holdIntentDelay = Duration(milliseconds: 80);
  static const Duration _riseDuration = Duration(milliseconds: 380);
  static const Duration _drainDuration = Duration(milliseconds: 180);
  static const Cubic _emilEaseOut = Cubic(0.23, 1.0, 0.32, 1.0);
  static const Cubic _riseCurve = Cubic(0.22, 1.0, 0.36, 1.0);
  static const SpringDescription _scaleUpSpring = SpringDescription(
    mass: 1.0,
    stiffness: 390.0,
    damping: 24.0,
  );

  late final AnimationController _fillController;
  late final AnimationController _waveController;
  late final AnimationController _scaleController;

  ScrollPosition? _scrollPosition;
  double? _scrollStartPixels;
  Timer? _holdIntentTimer;
  int? _activePointerId;
  Offset? _downPosition;
  bool _holdActive = false;
  bool _cancelledByScroll = false;

  bool get _interactive =>
      widget.enabled &&
      (widget.onTap != null ||
          widget.onLongPress != null ||
          widget.onLongPressStart != null);

  @override
  void initState() {
    super.initState();
    _fillController = AnimationController(
      vsync: this,
      value: 0.0,
      duration: _riseDuration,
      reverseDuration: _drainDuration,
    )..addStatusListener(_handleFillStatus);

    _waveController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 920),
    );

    _scaleController = AnimationController(
      vsync: this,
      value: 1.0,
      lowerBound: 0.92,
      upperBound: 1.12,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextPos = Scrollable.maybeOf(context)?.position;
    if (nextPos != _scrollPosition) {
      _scrollPosition?.isScrollingNotifier.removeListener(_onScrollStateChanged);
      _scrollPosition?.removeListener(_onScrollPixelsChanged);
      _scrollPosition = nextPos;
      _scrollPosition?.isScrollingNotifier.addListener(_onScrollStateChanged);
      _scrollPosition?.addListener(_onScrollPixelsChanged);
    }
  }

  @override
  void didUpdateWidget(covariant LiquidHoldButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled && (oldWidget.enabled || _holdActive)) {
      _cancelHold(immediate: true);
    }
  }

  @override
  void dispose() {
    _holdIntentTimer?.cancel();
    _scrollPosition?.isScrollingNotifier.removeListener(_onScrollStateChanged);
    _scrollPosition?.removeListener(_onScrollPixelsChanged);
    _fillController.removeStatusListener(_handleFillStatus);
    _fillController.dispose();
    _waveController.dispose();
    _scaleController.dispose();
    super.dispose();
  }

  void _handleFillStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed) {
      // Strictly stop wave ticker when idle -> 0% idle CPU/GPU.
      if (_waveController.isAnimating) {
        _waveController.stop();
      }
      _waveController.value = 0.0;
    }
  }

  void _onScrollStateChanged() {
    if (_scrollPosition?.isScrollingNotifier.value == true) {
      _cancelledByScroll = true;
      _cancelHold(immediate: true);
    }
  }

  void _onScrollPixelsChanged() {
    final pos = _scrollPosition;
    if (pos == null || _scrollStartPixels == null) return;
    if ((pos.pixels - _scrollStartPixels!).abs() > 1.5) {
      _cancelledByScroll = true;
      _cancelHold(immediate: true);
    }
  }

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

  void _onPointerDown(PointerDownEvent event) {
    if (!_interactive) return;
    if (_activePointerId != null) return;
    if (_scrollPosition?.isScrollingNotifier.value == true) return;

    _activePointerId = event.pointer;
    _downPosition = event.position;
    _scrollStartPixels = _scrollPosition?.hasPixels == true ? _scrollPosition!.pixels : null;
    _cancelledByScroll = false;

    _holdIntentTimer?.cancel();
    _holdIntentTimer = Timer(_holdIntentDelay, () {
      if (!mounted) return;
      if (_activePointerId != event.pointer || _cancelledByScroll) return;
      if (_scrollPosition?.isScrollingNotifier.value == true) return;
      _engageHold();
    });
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (_activePointerId != event.pointer || _downPosition == null) return;
    final delta = event.position - _downPosition!;
    final exceeded = widget.cancelOnHorizontalDrag
        ? delta.distance > _scrollCancelSlopPx
        : delta.dy.abs() > _scrollCancelSlopPx;

    if (exceeded) {
      _cancelledByScroll = true;
      _cancelHold(immediate: !_holdActive);
    }
  }

  void _onPointerEnd(int pointerId) {
    if (_activePointerId != pointerId) return;
    _activePointerId = null;
    _downPosition = null;
    _scrollStartPixels = null;
    _holdIntentTimer?.cancel();
    _holdIntentTimer = null;

    if (_holdActive) {
      _drainHold();
    }
  }

  void _engageHold() {
    if (_holdActive || !_interactive) return;
    _holdActive = true;
    HapticFeedback.selectionClick();

    if (MediaQuery.disableAnimationsOf(context)) {
      _fillController.value = 1.0;
      _scaleController.value = 1.0;
      return;
    }

    if (!_waveController.isAnimating) {
      _waveController.repeat();
    }
    _fillController.animateTo(
      1.0,
      duration: _riseDuration,
      curve: _riseCurve,
    );

    final sim = SpringSimulation(
      _scaleUpSpring,
      _scaleController.value,
      widget.holdScale,
      0.35,
    );
    _scaleController.animateWith(sim);
  }

  void _drainHold() {
    _holdActive = false;
    if (MediaQuery.disableAnimationsOf(context)) {
      _fillController.value = 0.0;
      _scaleController.value = 1.0;
      _waveController.stop();
      return;
    }

    _fillController.animateTo(
      0.0,
      duration: _drainDuration,
      curve: _emilEaseOut,
    );
    _scaleController.animateTo(
      1.0,
      duration: _drainDuration,
      curve: _emilEaseOut,
    );
  }

  void _cancelHold({required bool immediate}) {
    _holdIntentTimer?.cancel();
    _holdIntentTimer = null;
    _activePointerId = null;
    _downPosition = null;
    _scrollStartPixels = null;

    if (!_holdActive && _fillController.value == 0.0 && _scaleController.value == 1.0) {
      return;
    }
    _holdActive = false;

    if (immediate || MediaQuery.disableAnimationsOf(context)) {
      _fillController.stop();
      _fillController.value = 0.0;
      _scaleController.stop();
      _scaleController.value = 1.0;
      _waveController.stop();
      _waveController.value = 0.0;
      return;
    }

    _fillController.animateTo(
      0.0,
      duration: _drainDuration,
      curve: _emilEaseOut,
    );
    _scaleController.animateTo(
      1.0,
      duration: _drainDuration,
      curve: _emilEaseOut,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final liquidColor = widget.liquidColor ?? theme.colorScheme.primary;

    Widget content = AnimatedBuilder(
      animation: _scaleController,
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          widget.child,
          Positioned.fill(
            child: IgnorePointer(
              child: ClipRRect(
                borderRadius: widget.borderRadius,
                child: AnimatedBuilder(
                  animation: Listenable.merge([_fillController, _waveController]),
                  builder: (_, __) {
                    final fill = _fillController.value;
                    if (fill <= 0.001) return const SizedBox.shrink();
                    return RepaintBoundary(
                      child: CustomPaint(
                        painter: _LiquidWavePainter(
                          fillProgress: fill,
                          wavePhase: _waveController.value * math.pi * 2.0,
                          color: liquidColor,
                          isDark: isDark,
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        ],
      ),
      builder: (_, child) {
        final scale = _scaleController.value;
        if ((scale - 1.0).abs() < 0.0005) return child!;
        return Transform.scale(
          scale: scale,
          alignment: Alignment.center,
          child: child,
        );
      },
    );

    if (!_interactive) return content;

    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _onPointerDown,
      onPointerMove: _onPointerMove,
      onPointerUp: (e) => _onPointerEnd(e.pointer),
      onPointerCancel: (e) => _onPointerEnd(e.pointer),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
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
                _drainHold();
                widget.onLongPress!();
              },
        onLongPressStart: widget.onLongPressStart,
        onLongPressMoveUpdate: widget.onLongPressMoveUpdate,
        onLongPressEnd: widget.onLongPressEnd == null
            ? null
            : (details) {
                _drainHold();
                widget.onLongPressEnd!(details);
              },
        onLongPressCancel: widget.onLongPressCancel == null
            ? null
            : () {
                _drainHold();
                widget.onLongPressCancel!();
              },
        child: content,
      ),
    );
  }
}

class _LiquidWavePainter extends CustomPainter {
  final double fillProgress;
  final double wavePhase;
  final Color color;
  final bool isDark;

  const _LiquidWavePainter({
    required this.fillProgress,
    required this.wavePhase,
    required this.color,
    required this.isDark,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || fillProgress <= 0.001) return;

    // Smooth wave amplitude envelope: swells as liquid rises, settles gently at top
    final envelope = math.sin(fillProgress.clamp(0.0, 1.0) * math.pi);
    final ampPrimary = (3.5 + size.height * 0.045).clamp(3.5, 8.5) * (0.35 + 0.65 * envelope);
    final ampSecondary = ampPrimary * 0.65;

    // Rise cleanly from bottom edge (height + amp) to fully filled (-amp)
    final baseY = size.height + ampPrimary - (size.height + ampPrimary * 2.2) * fillProgress;
    final steps = math.max(16, (size.width / 8).round());

    // 1. Back wave (softer translucent depth layer)
    final backPath = Path()..moveTo(0, size.height);
    for (int i = 0; i <= steps; i++) {
      final t = i / steps;
      final x = t * size.width;
      final y = baseY -
          1.5 +
          math.sin(t * math.pi * 2.0 - wavePhase * 0.85 + 1.2) * ampSecondary;
      backPath.lineTo(x, y);
    }
    backPath
      ..lineTo(size.width, size.height)
      ..close();

    final backPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          color.withValues(alpha: isDark ? 0.14 : 0.11),
          color.withValues(alpha: isDark ? 0.08 : 0.05),
        ],
      ).createShader(Offset.zero & size);
    canvas.drawPath(backPath, backPaint);

    // 2. Front wave (richer translucent liquid + crest highlight)
    final frontPath = Path()..moveTo(0, size.height);
    final crestPath = Path();
    for (int i = 0; i <= steps; i++) {
      final t = i / steps;
      final x = t * size.width;
      final y = baseY +
          math.sin(t * math.pi * 2.1 + wavePhase) * ampPrimary +
          math.cos(t * math.pi * 3.4 - wavePhase * 1.15) * (ampPrimary * 0.25);
      frontPath.lineTo(x, y);
      if (i == 0) {
        crestPath.moveTo(x, y);
      } else {
        crestPath.lineTo(x, y);
      }
    }
    frontPath
      ..lineTo(size.width, size.height)
      ..close();

    final frontPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          color.withValues(alpha: isDark ? 0.27 : 0.20),
          color.withValues(alpha: isDark ? 0.16 : 0.10),
        ],
      ).createShader(Offset.zero & size);
    canvas.drawPath(frontPath, frontPaint);

    // 3. Crisp specular meniscus highlight along the rising liquid surface
    if (fillProgress < 0.96) {
      final crestPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.25
        ..strokeCap = StrokeCap.round
        ..shader = LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: [
            color.withValues(alpha: 0.18),
            Colors.white.withValues(alpha: isDark ? 0.45 : 0.72),
            color.withValues(alpha: 0.48),
            Colors.white.withValues(alpha: isDark ? 0.38 : 0.65),
            color.withValues(alpha: 0.18),
          ],
        ).createShader(Rect.fromLTWH(0, baseY - ampPrimary, size.width, ampPrimary * 2 + 2));
      canvas.drawPath(crestPath, crestPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _LiquidWavePainter oldDelegate) {
    return oldDelegate.fillProgress != fillProgress ||
        oldDelegate.wavePhase != wavePhase ||
        oldDelegate.color != color ||
        oldDelegate.isDark != isDark;
  }
}
