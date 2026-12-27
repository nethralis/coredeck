import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/jarvis_controller.dart';

/// Global Nara Floating Orb Overlay (Siri-style 3-layer organic waving aura ring):
/// - Idle: stops AnimationController completely (0% CPU/GPU), dims/shrinks subtly after idle,
///   freely draggable + spring edge-snap, respects punch-hole SafeArea padding.
/// - Auto-hides smoothly (`viewInsets.bottom > 0`) whenever soft keyboard is open.
/// - Listening: expands to bottom-center organic Siri aura orb whose 3 layered rings
///   (emerald #10B981, cyan #22D3EE, mint #A7F3D0) ripple live with microphone `soundLevel`
///   plus live partial transcript bubble.
/// - Speaking / Done: gentle rhythmic breathing pulse synced to Nara's voice.
class JarvisOverlay extends StatefulWidget {
  final JarvisController controller;

  const JarvisOverlay({super.key, required this.controller});

  @override
  State<JarvisOverlay> createState() => _JarvisOverlayState();
}

class _JarvisOverlayState extends State<JarvisOverlay> with TickerProviderStateMixin {
  static const double _orbSize = 48.0;
  static const double _activeOrbSize = 74.0;
  static const double _edgeMargin = 12.0;
  static const double _navClearance = 82.0;

  late final AnimationController _snapCtrl;
  late final AnimationController _auraCtrl;
  final ValueNotifier<Offset?> _liveDragPos = ValueNotifier<Offset?>(null);
  Animation<Offset>? _snapAnim;
  bool _isDragging = false;
  bool _idleDimmed = false;
  Timer? _idleDimTimer;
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

    // Stopped completely when idle so GPU/CPU usage is strictly 0%!
    _auraCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    );

    widget.controller.addListener(_onControllerUpdated);
    _syncAuraAnimation();
    _armIdleDimTimer();
  }

  @override
  void dispose() {
    _idleDimTimer?.cancel();
    widget.controller.removeListener(_onControllerUpdated);
    _snapCtrl.dispose();
    _auraCtrl.dispose();
    _liveDragPos.dispose();
    super.dispose();
  }

  void _armIdleDimTimer() {
    _idleDimTimer?.cancel();
    if (_idleDimmed) {
      setState(() => _idleDimmed = false);
    }
    _idleDimTimer = Timer(const Duration(seconds: 5), () {
      if (mounted && !widget.controller.isActive && !_isDragging) {
        setState(() => _idleDimmed = true);
      }
    });
  }

  void _syncAuraAnimation() {
    final active = widget.controller.isActive;
    if (active) {
      _idleDimTimer?.cancel();
      if (_idleDimmed && mounted) setState(() => _idleDimmed = false);
      if (!_auraCtrl.isAnimating) {
        _auraCtrl.repeat();
      }
    } else {
      if (_auraCtrl.isAnimating) {
        _auraCtrl.stop();
        _auraCtrl.value = 0.0;
      }
      _armIdleDimTimer();
    }
  }

  void _onControllerUpdated() {
    _syncAuraAnimation();
    if (!_isDragging && !_snapCtrl.isAnimating && _lastViewport != Size.zero) {
      _liveDragPos.value = null;
    }
  }

  Rect _dragBounds(Size viewport, EdgeInsets safePadding) {
    final isLandscape = viewport.width > viewport.height;
    final bottomClear = isLandscape ? 16.0 : _navClearance;
    // Respect horizontal punch-hole / notch padding in both landscapeLeft & landscapeRight!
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
    _armIdleDimTimer();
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

        // Auto-hide smoothly whenever the soft keyboard is open so Nara never overlaps typing/Send!
        final keyboardOpen = mq.viewInsets.bottom > 0;
        final bounds = _dragBounds(viewport, mq.padding);
        final isLandscape = viewport.width > viewport.height;
        final isActive = ctrl.isActive;
        final state = ctrl.visualState;

        final isAmber = state == JarvisVisualState.warning || state == JarvisVisualState.confirming;
        final accent = isAmber ? const Color(0xFFF59E0B) : const Color(0xFF10B981);

        final activeBottomOffset = mq.padding.bottom + (isLandscape ? 16.0 : 84.0);
        final activeTop = (viewport.height - activeBottomOffset - _activeOrbSize)
            .clamp(mq.padding.top + 60.0, viewport.height - _activeOrbSize - 12.0);
        final activeLeft = (viewport.width - _activeOrbSize) / 2.0;

        return IgnorePointer(
          ignoring: keyboardOpen,
          child: AnimatedOpacity(
            duration: const Duration(milliseconds: 180),
            opacity: keyboardOpen ? 0.0 : 1.0,
            child: ValueListenableBuilder<Offset?>(
              valueListenable: _liveDragPos,
              builder: (_, dragPos, __) {
                final idlePos = dragPos ?? _savedIdleOffset(bounds);
                final clampedIdle = Offset(
                  idlePos.dx.clamp(bounds.left, bounds.right),
                  idlePos.dy.clamp(bounds.top, bounds.bottom),
                );

                final double targetLeft = isActive ? activeLeft : clampedIdle.dx;
                final double targetTop = isActive ? activeTop : clampedIdle.dy;
                final double targetSize = isActive ? _activeOrbSize : _orbSize;

                return Stack(
                  fit: StackFit.expand,
                  children: [
                    // Live transcript / response / 5s confirmation bubble floating above the Siri orb
                    if (isActive)
                      Positioned(
                        left: mq.padding.left + 18,
                        right: mq.padding.right + 18,
                        bottom: viewport.height - targetTop + 12,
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
                                  color: const Color(0xF00C0F14),
                                  borderRadius: BorderRadius.circular(15),
                                  border: Border.all(
                                    color: accent.withValues(alpha: 0.55),
                                    width: 1.1,
                                  ),
                                  boxShadow: [
                                    BoxShadow(
                                      color: Colors.black.withValues(alpha: 0.52),
                                      blurRadius: 20,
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
                                              'NARA · ${ctrl.isEnglish ? "EN" : "ID"} MENDENGARKAN',
                                            JarvisVisualState.thinking => 'NARA · MEMPROSES',
                                            JarvisVisualState.speaking => 'NARA · BERBICARA',
                                            JarvisVisualState.confirming =>
                                              'NARA · KONFIRMASI (${ctrl.confirmCountdownSec}d)',
                                            JarvisVisualState.success => 'NARA · SELESAI',
                                            JarvisVisualState.warning => 'NARA · INFO',
                                            JarvisVisualState.idle => 'NARA',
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
                                          child: const Icon(
                                            Icons.close_rounded,
                                            size: 16,
                                            color: Color(0xFF94A3B8),
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 6),
                                    Text(
                                      state == JarvisVisualState.listening
                                          ? (ctrl.liveTranscript.isEmpty
                                              ? (ctrl.isEnglish
                                                  ? 'Listening... speak a command'
                                                  : 'Ucapkan perintah untuk Nara...')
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

                    // Siri-Style Organic Aura Orb (Idle static 0% CPU <-> Active bottom-center waving aura)
                    AnimatedPositioned(
                      duration: _isDragging
                          ? Duration.zero
                          : const Duration(milliseconds: 300),
                      curve: Curves.easeOutCubic,
                      left: targetLeft,
                      top: targetTop,
                      width: targetSize,
                      height: targetSize,
                      child: Material(
                        color: Colors.transparent,
                        child: GestureDetector(
                          onTap: () {
                            _armIdleDimTimer();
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
                                  _armIdleDimTimer();
                                  ctrl.toggleLocale();
                                }
                              : null,
                          onPanStart: state == JarvisVisualState.idle
                              ? (_) {
                                  _snapCtrl.stop();
                                  _idleDimTimer?.cancel();
                                  HapticFeedback.lightImpact();
                                  setState(() {
                                    _isDragging = true;
                                    _idleDimmed = false;
                                  });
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
                          child: AnimatedOpacity(
                            duration: const Duration(milliseconds: 350),
                            opacity: (!isActive && _idleDimmed && !_isDragging) ? 0.56 : 1.0,
                            child: AnimatedScale(
                              scale: _isDragging
                                  ? 1.12
                                  : (!isActive && _idleDimmed ? 0.90 : 1.0),
                              duration: const Duration(milliseconds: 220),
                              curve: Curves.easeOutCubic,
                              child: isActive
                                  ? AnimatedBuilder(
                                      animation: _auraCtrl,
                                      builder: (_, __) => _buildAuraOrb(
                                        phase: _auraCtrl.value,
                                        state: state,
                                        soundLevel: ctrl.soundLevel,
                                        isAmber: isAmber,
                                        accent: accent,
                                      ),
                                    )
                                  : _buildStaticIdleOrb(accent),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        );
      },
    );
  }

  /// Zero-animation static glass orb for idle state (strictly 0% CPU/GPU).
  Widget _buildStaticIdleOrb(Color accent) {
    return Container(
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: const Color(0xEB0C0F14),
        border: Border.all(color: accent.withValues(alpha: 0.65), width: 1.3),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF10B981).withValues(alpha: 0.22),
            blurRadius: 12,
            spreadRadius: 0.5,
          ),
        ],
      ),
      child: Center(
        child: Container(
          width: 30,
          height: 30,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(
              colors: [
                const Color(0xFF22D3EE).withValues(alpha: 0.28),
                const Color(0xFF10B981).withValues(alpha: 0.14),
                Colors.transparent,
              ],
            ),
          ),
          child: const Icon(
            Icons.auto_awesome_rounded,
            size: 17,
            color: Color(0xFFA7F3D0),
          ),
        ),
      ),
    );
  }

  Widget _buildAuraOrb({
    required double phase,
    required JarvisVisualState state,
    required double soundLevel,
    required bool isAmber,
    required Color accent,
  }) {
    final speakPulse = state == JarvisVisualState.speaking || state == JarvisVisualState.success
        ? 1.0 + 0.045 * math.sin(phase * 2 * math.pi * 2)
        : 1.0;

    final icon = switch (state) {
      JarvisVisualState.listening => Icons.mic_rounded,
      JarvisVisualState.thinking => Icons.auto_awesome_rounded,
      JarvisVisualState.speaking => Icons.graphic_eq_rounded,
      JarvisVisualState.confirming => Icons.shield_outlined,
      JarvisVisualState.success => Icons.check_rounded,
      JarvisVisualState.warning => Icons.priority_high_rounded,
      JarvisVisualState.idle => Icons.auto_awesome_rounded,
    };

    return Transform.scale(
      scale: speakPulse,
      child: CustomPaint(
        painter: _NaraSiriAuraPainter(
          phase: phase,
          amplitude: state == JarvisVisualState.listening
              ? (0.28 + soundLevel * 0.72)
              : (state == JarvisVisualState.speaking ? 0.36 : 0.24),
          isAmber: isAmber,
        ),
        child: Center(
          child: Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: const Color(0xF50C0F14),
              border: Border.all(
                color: accent.withValues(alpha: 0.55),
                width: 1.0,
              ),
            ),
            child: Icon(
              icon,
              size: 21,
              color: isAmber ? const Color(0xFFFCD34D) : const Color(0xFFA7F3D0),
            ),
          ),
        ),
      ),
    );
  }
}

/// CustomPainter rendering 3 layered organic Siri-style waving aura rings around the orb:
/// emerald (#10B981), cyan (#22D3EE), and mint (#A7F3D0) over dark glass core (#0C0F14).
class _NaraSiriAuraPainter extends CustomPainter {
  final double phase;
  final double amplitude;
  final bool isAmber;

  const _NaraSiriAuraPainter({
    required this.phase,
    required this.amplitude,
    required this.isAmber,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final baseRadius = (math.min(size.width, size.height) / 2) - 8.0;
    final theta = phase * 2 * math.pi;

    final colors = isAmber
        ? const [Color(0xFFF59E0B), Color(0xFFFBBF24), Color(0xFFFDE68A)]
        : const [Color(0xFF10B981), Color(0xFF22D3EE), Color(0xFFA7F3D0)];

    // Soft outer ambient halo
    final haloPaint = Paint()
      ..color = colors[0].withValues(alpha: 0.16 + amplitude * 0.12)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 12);
    canvas.drawCircle(center, baseRadius + 4.0 * amplitude, haloPaint);

    for (int layer = 0; layer < 3; layer++) {
      final path = Path();
      const segments = 48;
      final freq1 = 3 + layer;
      final freq2 = 2 + (layer % 2);
      final dir = layer.isEven ? 1.0 : -1.0;
      final maxWave = (2.8 + layer * 1.1) * amplitude;

      for (int i = 0; i <= segments; i++) {
        final angle = (i / segments) * 2 * math.pi;
        final w1 = math.sin(angle * freq1 + theta * dir * (1.2 + layer * 0.35));
        final w2 = math.cos(angle * freq2 - theta * (0.9 + layer * 0.25));
        final r = baseRadius + (w1 * 0.65 + w2 * 0.35) * maxWave;
        final x = center.dx + r * math.cos(angle);
        final y = center.dy + r * math.sin(angle);
        if (i == 0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }
      path.close();

      final ringPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = layer == 2 ? 1.6 : 2.3
        ..color = colors[layer].withValues(alpha: layer == 0 ? 0.85 : (layer == 1 ? 0.72 : 0.62))
        ..maskFilter = layer < 2 ? const MaskFilter.blur(BlurStyle.normal, 3.0) : null;
      canvas.drawPath(path, ringPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _NaraSiriAuraPainter oldDelegate) {
    return oldDelegate.phase != phase ||
        oldDelegate.amplitude != amplitude ||
        oldDelegate.isAmber != isAmber;
  }
}
