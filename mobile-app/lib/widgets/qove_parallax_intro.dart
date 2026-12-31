import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Lightweight 3-Plane Z-Depth Parallax Intro on App Open (Qove SVG v21 vector emblem):
/// - Pure GPU vector painter (~950ms total), tap anywhere to skip, skips immediately
///   if Reduced Motion is enabled, and disposes cleanly to 0% CPU once finished.
/// - z-scene (0.35x): Warm Charcoal #1C1B1A + radial Champagne Amber depth glow + thin concentric ring.
/// - z-mid   (1.00x): Exact vector Qove v21 dual-screen Q (#8F887E back, #EDE6DA cutout front, #D9A773 Q-tail).
/// - z-near  (1.65x): Monumental QOVE wordmark + quiet `by Qeifry` signature drifting in opposing depth.
class QoveParallaxIntro extends StatefulWidget {
  final VoidCallback onFinished;

  const QoveParallaxIntro({
    super.key,
    required this.onFinished,
  });

  @override
  State<QoveParallaxIntro> createState() => _QoveParallaxIntroState();
}

class _QoveParallaxIntroState extends State<QoveParallaxIntro>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  bool _dismissed = false;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1120),
    )..addStatusListener((status) {
        if (status == AnimationStatus.completed) {
          _finish();
        }
      });

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (MediaQuery.disableAnimationsOf(context)) {
        _finish();
      } else {
        _ctrl.forward();
      }
    });
  }

  void _finish() {
    if (_dismissed) return;
    _dismissed = true;
    widget.onFinished();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const easeOut = Cubic(0.22, 1.0, 0.36, 1.0);

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _finish,
      child: AnimatedBuilder(
        animation: _ctrl,
        builder: (context, _) {
          final t = _ctrl.value;
          // 0.0..0.64 enter & settle, 0.64..0.78 brief poise, 0.78..1.0 lift & dissolve
          final enter = easeOut.transform((t / 0.64).clamp(0.0, 1.0));
          final exit = easeOut.transform(((t - 0.78) / 0.22).clamp(0.0, 1.0));
          final masterOpacity = (1.0 - exit).clamp(0.0, 1.0);

          final sceneDy = ((1.0 - enter) * 26.0 - exit * 18.0) * 0.35;
          final midDy = (1.0 - enter) * 30.0 - exit * 34.0;
          final nearDy = ((1.0 - enter) * 34.0 - exit * 44.0) * 1.65;

          return Opacity(
            opacity: masterOpacity,
            child: ColoredBox(
              color: const Color(0xFF1C1B1A),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // z-scene (back plane — 0.35x drift)
                  Transform.translate(
                    offset: Offset(0, sceneDy),
                    child: Transform.scale(
                      scale: 0.94 + enter * 0.06 + exit * 0.04,
                      child: CustomPaint(
                        painter: _QoveSceneBackdropPainter(progress: enter),
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ),

                  // z-mid + z-near center lockup
                  Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // z-mid (emblem plane — 1.0x drift)
                        Transform.translate(
                          offset: Offset(0, midDy),
                          child: Transform.scale(
                            scale: 0.86 + enter * 0.14 + exit * 0.06,
                            child: Opacity(
                              opacity: (enter * 1.4).clamp(0.0, 1.0),
                              child: SizedBox(
                                width: 108,
                                height: 108,
                                child: CustomPaint(
                                  painter: _QoveEmblemPainter(progress: enter),
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 18),
                        // z-near (foreground typography — 1.65x drift)
                        Transform.translate(
                          offset: Offset(0, nearDy),
                          child: Opacity(
                            opacity: ((enter - 0.12) / 0.88).clamp(0.0, 1.0),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Text(
                                  'QOVE',
                                  style: TextStyle(
                                    color: Color(0xFFEDE6DA),
                                    fontSize: 24,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 6.4,
                                    decoration: TextDecoration.none,
                                  ),
                                ),
                                const SizedBox(height: 5),
                                Text(
                                  'by Qeifry',
                                  style: TextStyle(
                                    color: const Color(0xFFD9A773).withValues(alpha: 0.88),
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w500,
                                    letterSpacing: 1.4,
                                    decoration: TextDecoration.none,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _QoveSceneBackdropPainter extends CustomPainter {
  final double progress;
  const _QoveSceneBackdropPainter({required this.progress});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width * 0.5, size.height * 0.46);
    final minDim = math.min(size.width, size.height);
    final glowR = minDim * 0.62;

    canvas.drawCircle(
      center,
      glowR,
      Paint()
        ..shader = RadialGradient(
          colors: [
            const Color(0xFFD9A773).withValues(alpha: 0.14 * progress),
            const Color(0xFF8F887E).withValues(alpha: 0.04 * progress),
            Colors.transparent,
          ],
          stops: const [0.0, 0.55, 1.0],
        ).createShader(Rect.fromCircle(center: center, radius: glowR)),
    );

    canvas.drawCircle(
      center,
      minDim * 0.34,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..color = const Color(0xFFEDE6DA).withValues(alpha: 0.055 * progress),
    );
    canvas.drawCircle(
      center,
      minDim * 0.43,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.8
        ..color = const Color(0xFFD9A773).withValues(alpha: 0.07 * progress),
    );
  }

  @override
  bool shouldRepaint(covariant _QoveSceneBackdropPainter oldDelegate) =>
      oldDelegate.progress != progress;
}

/// Exact vector rendering of Qove Dual-Screen Q (v21 final):
/// Masked back screen (#8F887E) + front screen with diagonal cutout gap (#EDE6DA) + warm Champagne Amber Q-tail (#D9A773).
class _QoveEmblemPainter extends CustomPainter {
  final double progress;
  const _QoveEmblemPainter({required this.progress});

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width / 512.0;
    final rect = Offset.zero & size;

    final backRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(74.0 * s, 74.0 * s, 272.0 * s, 232.0 * s),
      Radius.circular(50.0 * s),
    );
    final frontRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(148.0 * s, 148.0 * s, 272.0 * s, 256.0 * s),
      Radius.circular(56.0 * s),
    );

    // 1. Back screen (warm taupe) masked by front screen interior
    canvas.saveLayer(rect, Paint());
    canvas.drawRRect(
      backRect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 38.0 * s
        ..color = const Color(0xFF8F887E),
    );
    canvas.drawRRect(
      frontRect,
      Paint()
        ..style = PaintingStyle.fill
        ..blendMode = BlendMode.clear,
    );
    canvas.restore();

    // 2. Front screen (warm parchment cream) with clean diagonal cutout gap
    canvas.saveLayer(rect, Paint());
    canvas.drawRRect(
      frontRect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 42.0 * s
        ..color = const Color(0xFFEDE6DA),
    );
    canvas.drawLine(
      Offset(296.0 * s, 296.0 * s),
      Offset(466.0 * s, 466.0 * s),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 84.0 * s
        ..strokeCap = StrokeCap.butt
        ..blendMode = BlendMode.clear,
    );
    canvas.restore();

    // 3. Warm Champagne Amber Q-tail tucked symmetrically inside the cutout gap
    final tailEnd = 322.0 + (418.0 - 322.0) * progress;
    final tailPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 48.0 * s
      ..strokeCap = StrokeCap.round
      ..color = const Color(0xFFD9A773);
    canvas.drawLine(
      Offset(322.0 * s, 322.0 * s),
      Offset(tailEnd * s, tailEnd * s),
      tailPaint,
    );
  }

  @override
  bool shouldRepaint(covariant _QoveEmblemPainter oldDelegate) =>
      oldDelegate.progress != progress;
}
