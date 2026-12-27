import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/jarvis_controller.dart';

/// Global floating Jarvis Orb overlay mounted across ALL CoreDeck routes (including 2nd Monitor).
/// - Idle: compact draggable orb with spring edge-snap and saved position.
/// - Active: smoothly morphs to bottom-center pill with soundLevel-reactive waveform,
///   live partial transcript bubble, and 5-second Ya/Batal guardrail for heavy commands.
class JarvisOverlay extends StatefulWidget {
  final JarvisController controller;

  const JarvisOverlay({super.key, required this.controller});

  @override
  State<JarvisOverlay> createState() => _JarvisOverlayState();
}

class _JarvisOverlayState extends State<JarvisOverlay> with TickerProviderStateMixin {
  static const double _orbSize = 50.0;
  static const double _edgeMargin = 14.0;
  static const double _navClearance = 82.0;

  late final AnimationController _snapCtrl;
  late final AnimationController _waveCtrl;
  final ValueNotifier<Offset?> _liveDragPos = ValueNotifier<Offset?>(null);
  Animation<Offset>? _snapAnim;
  bool _isDragging = false;
  Size _lastViewport = Size.zero;

  @override
  void initState() {
    super.initState();
    _snapCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 320),
    )..addListener(() {
        if (_snapAnim != null) {
          _liveDragPos.value = _snapAnim!.value;
        }
      });

    _waveCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    )..repeat();

    widget.controller.addListener(_onControllerUpdated);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerUpdated);
    _snapCtrl.dispose();
    _waveCtrl.dispose();
    _liveDragPos.dispose();
    super.dispose();
  }

  void _onControllerUpdated() {
    if (!_isDragging && !_snapCtrl.isAnimating && _lastViewport != Size.zero) {
      _liveDragPos.value = null;
    }
  }

  Rect _dragBounds(Size viewport, EdgeInsets safePadding) {
    final isLandscape = viewport.width > viewport.height;
    final bottomClear = isLandscape ? 16.0 : _navClearance;
    final minX = safePadding.left + _edgeMargin;
    final maxX = (viewport.width - safePadding.right - _orbSize - _edgeMargin)
        .clamp(minX, viewport.width);
    final minY = safePadding.top + 14.0;
    final maxY = (viewport.height - safePadding.bottom - bottomClear - _orbSize)
        .clamp(minY, viewport.height);
    return Rect.fromLTRB(minX, minY, maxX, maxY);
  }

  Offset _savedIdleOffset(Rect bounds) {
    return Offset(
      bounds.left + widget.controller.normX * bounds.width,
      bounds.top + widget.controller.normY * bounds.height,
    );
  }

  void _snapToEdge(Offset current, Rect bounds) {
    final centerX = current.dx + _orbSize / 2;
    final snapLeft = centerX < (bounds.left + bounds.right + _orbSize) / 2;
    final targetX = snapLeft ? bounds.left : bounds.right;
    final targetY = current.dy.clamp(bounds.top, bounds.bottom);
    final target = Offset(targetX, targetY);

    _snapAnim = Tween<Offset>(begin: current, end: target).animate(
      CurvedAnimation(parent: _snapCtrl, curve: Curves.easeOutBack),
    );
    _snapCtrl.forward(from: 0);

    final normX = bounds.width > 0 ? ((target.dx - bounds.left) / bounds.width).clamp(0.0, 1.0) : 0.0;
    final normY = bounds.height > 0 ? ((target.dy - bounds.top) / bounds.height).clamp(0.0, 1.0) : 0.84;
    widget.controller.savePosition(normX, normY);
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final ctrl = widget.controller;
        if (!ctrl.enabled) return const SizedBox.shrink();

        final mq = MediaQuery.of(context);
        final viewport = mq.size;
        if (viewport.width <= 0 || viewport.height <= 0) {
          return const SizedBox.shrink();
        }
        _lastViewport = viewport;

        final bounds = _dragBounds(viewport, mq.padding);
        final isLandscape = viewport.width > viewport.height;
        final isActive = ctrl.isActive;
        final state = ctrl.visualState;

        final accent = switch (state) {
          JarvisVisualState.warning || JarvisVisualState.confirming => const Color(0xFFF59E0B),
          _ => const Color(0xFF10B981),
        };

        final activePillWidth = (viewport.width - 36).clamp(240.0, 320.0);
        const activePillHeight = 54.0;
        final activeBottomOffset = mq.padding.bottom + (isLandscape ? 18.0 : 88.0);
        final activeTop = (viewport.height - activeBottomOffset - activePillHeight)
            .clamp(mq.padding.top + 64.0, viewport.height - activePillHeight - 12.0);
        final activeLeft = (viewport.width - activePillWidth) / 2.0;

        return ValueListenableBuilder<Offset?>(
          valueListenable: _liveDragPos,
          builder: (_, dragPos, __) {
            final idlePos = dragPos ?? _savedIdleOffset(bounds);
            final clampedIdle = Offset(
              idlePos.dx.clamp(bounds.left, bounds.right),
              idlePos.dy.clamp(bounds.top, bounds.bottom),
            );

            final double targetLeft = isActive ? activeLeft : clampedIdle.dx;
            final double targetTop = isActive ? activeTop : clampedIdle.dy;
            final double targetWidth = isActive ? activePillWidth : _orbSize;
            final double targetHeight = isActive ? activePillHeight : _orbSize;

            return Stack(
              fit: StackFit.expand,
              children: [
                // Live transcript / response / guardrail confirmation bubble above active pill
                if (isActive)
                  Positioned(
                    left: 18,
                    right: 18,
                    bottom: viewport.height - targetTop + 10,
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 360),
                        child: Material(
                          color: Colors.transparent,
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 220),
                            curve: Curves.easeOutCubic,
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                            decoration: BoxDecoration(
                              color: const Color(0xF214161B),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: accent.withValues(alpha: 0.55),
                                width: 1.1,
                              ),
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.48),
                                  blurRadius: 18,
                                  offset: const Offset(0, 6),
                                ),
                              ],
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Container(
                                      width: 7,
                                      height: 7,
                                      decoration: BoxDecoration(
                                        color: accent,
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      switch (state) {
                                        JarvisVisualState.listening =>
                                          'JARVIS · ${ctrl.isEnglish ? "EN" : "ID"} LISTENING',
                                        JarvisVisualState.confirming =>
                                          'JARVIS · KONFIRMASI (${ctrl.confirmCountdownSec}d)',
                                        JarvisVisualState.success => 'JARVIS · SELESAI',
                                        JarvisVisualState.warning => 'JARVIS · INFO',
                                        JarvisVisualState.idle => 'JARVIS',
                                      },
                                      style: TextStyle(
                                        color: accent,
                                        fontSize: 10,
                                        fontWeight: FontWeight.w700,
                                        letterSpacing: 0.8,
                                      ),
                                    ),
                                    const Spacer(),
                                    GestureDetector(
                                      onTap: ctrl.cancel,
                                      child: const Icon(Icons.close_rounded, size: 16, color: Color(0xFF94A3B8)),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  state == JarvisVisualState.listening
                                      ? (ctrl.liveTranscript.isEmpty
                                          ? (ctrl.isEnglish
                                              ? 'Speak a command...'
                                              : 'Ucapkan perintah...')
                                          : '"${ctrl.liveTranscript}"')
                                      : ctrl.responseText,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w500,
                                    height: 1.35,
                                  ),
                                ),
                                if (state == JarvisVisualState.confirming) ...[
                                  const SizedBox(height: 10),
                                  Row(
                                    children: [
                                      Expanded(
                                        child: OutlinedButton(
                                          style: OutlinedButton.styleFrom(
                                            foregroundColor: Colors.white70,
                                            side: const BorderSide(color: Color(0xFF23262F)),
                                            padding: const EdgeInsets.symmetric(vertical: 8),
                                            shape: RoundedRectangleBorder(
                                              borderRadius: BorderRadius.circular(10),
                                            ),
                                          ),
                                          onPressed: ctrl.cancelPendingCommand,
                                          child: const Text('Batal', style: TextStyle(fontSize: 12.5)),
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: FilledButton(
                                          style: FilledButton.styleFrom(
                                            backgroundColor: const Color(0xFFF59E0B),
                                            foregroundColor: Colors.black,
                                            padding: const EdgeInsets.symmetric(vertical: 8),
                                            shape: RoundedRectangleBorder(
                                              borderRadius: BorderRadius.circular(10),
                                            ),
                                          ),
                                          onPressed: ctrl.confirmPendingCommand,
                                          child: Text(
                                            'Ya (${ctrl.confirmCountdownSec}s)',
                                            style: const TextStyle(
                                              fontSize: 12.5,
                                              fontWeight: FontWeight.w700,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),

                // Morphing Orb <-> Bottom-Center Live Waveform Pill
                AnimatedPositioned(
                  duration: _isDragging
                      ? Duration.zero
                      : const Duration(milliseconds: 300),
                  curve: Curves.easeOutCubic,
                  left: targetLeft,
                  top: targetTop,
                  width: targetWidth,
                  height: targetHeight,
                  child: Material(
                    color: Colors.transparent,
                    child: GestureDetector(
                      onTap: () {
                        if (state == JarvisVisualState.idle) {
                          ctrl.startListening();
                        } else if (state == JarvisVisualState.listening) {
                          ctrl.stopListeningNow();
                        } else if (state != JarvisVisualState.confirming) {
                          ctrl.cancel();
                        }
                      },
                      onLongPress: state == JarvisVisualState.idle
                          ? () {
                              HapticFeedback.lightImpact();
                              ctrl.toggleLocale();
                            }
                          : null,
                      onPanStart: state == JarvisVisualState.idle
                          ? (_) {
                              _snapCtrl.stop();
                              HapticFeedback.lightImpact();
                              setState(() => _isDragging = true);
                              _liveDragPos.value = clampedIdle;
                            }
                          : null,
                      onPanUpdate: state == JarvisVisualState.idle
                          ? (details) {
                              final prev = _liveDragPos.value ?? clampedIdle;
                              final next = Offset(
                                (prev.dx + details.delta.dx).clamp(bounds.left, bounds.right),
                                (prev.dy + details.delta.dy).clamp(bounds.top, bounds.bottom),
                              );
                              _liveDragPos.value = next;
                            }
                          : null,
                      onPanEnd: state == JarvisVisualState.idle
                          ? (_) {
                              final cur = _liveDragPos.value ?? clampedIdle;
                              setState(() => _isDragging = false);
                              _snapToEdge(cur, bounds);
                            }
                          : null,
                      child: AnimatedScale(
                        scale: _isDragging ? 1.12 : 1.0,
                        duration: const Duration(milliseconds: 140),
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 280),
                          curve: Curves.easeOutCubic,
                          decoration: BoxDecoration(
                            color: const Color(0xF014161B),
                            borderRadius: BorderRadius.circular(isActive ? 27 : _orbSize / 2),
                            border: Border.all(
                              color: isActive || _isDragging
                                  ? accent
                                  : accent.withValues(alpha: 0.55),
                              width: isActive ? 1.6 : 1.2,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: accent.withValues(alpha: isActive ? 0.28 : (_isDragging ? 0.3 : 0.14)),
                                blurRadius: isActive ? 22 : (_isDragging ? 18 : 10),
                                spreadRadius: isActive ? 1 : 0,
                                offset: const Offset(0, 4),
                              ),
                            ],
                          ),
                          child: isActive
                              ? _buildActivePillContent(ctrl, accent)
                              : _buildIdleOrbContent(accent),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildIdleOrbContent(Color accent) {
    return Center(
      child: Container(
        width: 34,
        height: 34,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: RadialGradient(
            colors: [
              accent.withValues(alpha: 0.34),
              accent.withValues(alpha: 0.08),
            ],
          ),
        ),
        child: Icon(
          Icons.graphic_eq_rounded,
          size: 20,
          color: accent,
        ),
      ),
    );
  }

  Widget _buildActivePillContent(JarvisController ctrl, Color accent) {
    final state = ctrl.visualState;
    if (state == JarvisVisualState.listening) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: Row(
          children: [
            Icon(Icons.mic_rounded, size: 19, color: accent),
            const SizedBox(width: 10),
            Expanded(
              child: AnimatedBuilder(
                animation: _waveCtrl,
                builder: (_, __) {
                  return Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      for (int i = 0; i < 9; i++)
                        _buildWaveBar(i, _waveCtrl.value, ctrl.soundLevel, accent),
                    ],
                  );
                },
              ),
            ),
            const SizedBox(width: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: accent.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                'STOP',
                style: TextStyle(
                  color: accent,
                  fontSize: 9.5,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          ],
        ),
      );
    }

    final icon = switch (state) {
      JarvisVisualState.success => Icons.check_circle_rounded,
      JarvisVisualState.confirming => Icons.shield_outlined,
      _ => Icons.info_outline_rounded,
    };
    final label = switch (state) {
      JarvisVisualState.success => 'Jarvis Selesai',
      JarvisVisualState.confirming => 'Menunggu Konfirmasi...',
      _ => 'Jarvis Siap',
    };

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, size: 19, color: accent),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: accent,
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildWaveBar(int idx, double phase, double level, Color accent) {
    final wave = (math.sin((phase * 2 * math.pi) + idx * 0.75) + 1.0) / 2.0;
    final centerWeight = 1.0 - ((idx - 4).abs() / 5.0);
    final h = (6.0 + (22.0 * (0.28 + level * 0.72) * (0.35 + 0.65 * wave) * (0.55 + 0.45 * centerWeight)))
        .clamp(5.0, 28.0);
    return AnimatedContainer(
      duration: const Duration(milliseconds: 65),
      width: 3.5,
      height: h,
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.65 + 0.35 * wave),
        borderRadius: BorderRadius.circular(999),
      ),
    );
  }
}
