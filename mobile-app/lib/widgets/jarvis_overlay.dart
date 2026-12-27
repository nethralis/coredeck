import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/jarvis_controller.dart';
import '../screens/nara/nara_chat_sheet.dart';

/// Global Nara Floating Orb Overlay — 100% matched to `nara_orb_preview.html`:
/// - `drawEdgeWaveRing`: 3 organic multi-lobe perimeter wave rings (#10B981, #22D3EE, #A7F3D0)
///   with soft glow + dark glass radial core (#1B2430 -> #0C0F14) + 2 breathing aurora blobs.
/// - Idle: stops AnimationController completely (0% CPU/GPU), shrinks/dims neatly to edge.
/// - Stays strictly inside active 2nd Monitor video display area (never in black bars) and respects punch-hole SafeArea.
/// - Auto-hides smoothly (`viewInsets.bottom > 0`) whenever soft keyboard is open.
class JarvisOverlay extends StatefulWidget {
  final JarvisController controller;

  const JarvisOverlay({super.key, required this.controller});

  @override
  State<JarvisOverlay> createState() => _JarvisOverlayState();
}

class _JarvisOverlayState extends State<JarvisOverlay> with TickerProviderStateMixin {
  static const double _orbCanvasSize = 104.0; // Base canvas size (scales 0.56 idle -> 1.0 listening -> 0.92 speaking)
  static const double _idleVisualSize = 54.0;
  static const double _hiddenStripWidth = 12.0;
  static const double _hiddenStripHeight = 46.0;
  static const double _edgeMargin = 0.0;
  static const double _navClearance = 82.0;

  late final AnimationController _snapCtrl;
  late final AnimationController _auraCtrl;
  final ValueNotifier<Offset?> _liveDragPos = ValueNotifier<Offset?>(null);
  Animation<Offset>? _snapAnim;
  bool _isDragging = false;
  bool _idleDimmed = false;
  bool _inlineChatOpen = false;
  Timer? _idleDimTimer;
  Size _lastViewport = Size.zero;
  EdgeInsets _lastSafePadding = EdgeInsets.zero;

  // Continuous phase accumulator matching preview's `t += speed` while active (frozen at 0% CPU when idle!)
  double _phaseT = 0.0;
  Duration _lastTick = Duration.zero;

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
      duration: const Duration(seconds: 60),
    )..addListener(() {
        final now = _auraCtrl.lastElapsedDuration ?? Duration.zero;
        final dtSec = ((now - _lastTick).inMicroseconds / 1e6).clamp(0.0, 0.05);
        _lastTick = now;
        final state = widget.controller.visualState;
        // Match preview speeds: listen = 0.085/frame (~5.1 rad/s), active/speaking = 0.05/frame (~3.0 rad/s)
        final radPerSec = state == JarvisVisualState.listening ? 5.1 : 3.0;
        _phaseT += radPerSec * dtSec;
      });

    widget.controller.addListener(_onControllerUpdated);
    widget.controller.activeVideoBounds.addListener(_onBoundsChanged);
    _syncAuraAnimation();
    _armIdleDimTimer();
  }

  @override
  void dispose() {
    _idleDimTimer?.cancel();
    widget.controller.removeListener(_onControllerUpdated);
    widget.controller.activeVideoBounds.removeListener(_onBoundsChanged);
    _snapCtrl.dispose();
    _auraCtrl.dispose();
    _liveDragPos.dispose();
    super.dispose();
  }

  void _onBoundsChanged() {
    if (mounted && !_isDragging) {
      _liveDragPos.value = null;
      setState(() {});
    }
  }

  void _armIdleDimTimer() {
    _idleDimTimer?.cancel();
    if (_idleDimmed && mounted) {
      setState(() => _idleDimmed = false);
    }
    _idleDimTimer = Timer(const Duration(milliseconds: 4500), () {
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
        _lastTick = Duration.zero;
        _auraCtrl.repeat();
      }
    } else {
      if (_auraCtrl.isAnimating) {
        _auraCtrl.stop();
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

  void _openNaraChat(BuildContext context, JarvisController ctrl) {
    HapticFeedback.selectionClick();
    _armIdleDimTimer();
    if (Navigator.maybeOf(context) != null) {
      showNaraChatSheet(context, ctrl);
      return;
    }
    if (mounted && !_inlineChatOpen) {
      setState(() => _inlineChatOpen = true);
    }
  }

  EdgeInsets _effectiveSafePadding(MediaQueryData mq) {
    return EdgeInsets.fromLTRB(
      math.max(mq.padding.left, mq.viewPadding.left),
      math.max(mq.padding.top, mq.viewPadding.top),
      math.max(mq.padding.right, mq.viewPadding.right),
      math.max(mq.padding.bottom, mq.viewPadding.bottom),
    );
  }

  Rect _dragBounds(Size viewport, EdgeInsets safePadding) {
    final isLandscape = viewport.width > viewport.height;
    final bottomClear = isLandscape ? 6.0 : _navClearance;

    double minX = safePadding.left + _edgeMargin;
    double maxX = (viewport.width - safePadding.right - _idleVisualSize - _edgeMargin)
        .clamp(minX, viewport.width);
    double minY = safePadding.top + 8.0;
    double maxY = (viewport.height - safePadding.bottom - bottomClear - _idleVisualSize)
        .clamp(minY, viewport.height);

    // Stay strictly inside the active 2nd Monitor video display area (never in black bars),
    // docked FLUSH right against the video edges (respecting punch-hole safePadding).
    final videoRect = widget.controller.activeVideoBounds.value;
    if (videoRect != null && videoRect.width > _idleVisualSize + 12 && videoRect.height > _idleVisualSize + 12) {
      minX = math.max(minX, videoRect.left);
      maxX = math.min(maxX, videoRect.right - _idleVisualSize).clamp(minX, viewport.width);
      minY = math.max(minY, videoRect.top);
      maxY = math.min(maxY, videoRect.bottom - _idleVisualSize).clamp(minY, viewport.height);
    }

    return Rect.fromLTRB(minX, minY, maxX, maxY);
  }

  Offset _savedIdleOffset(Rect bounds) {
    return Offset(
      bounds.left + widget.controller.normX * bounds.width,
      bounds.top + widget.controller.normY * bounds.height,
    );
  }

  void _snapToEdge(Offset current, Rect bounds) {
    final centerX = current.dx + _idleVisualSize / 2;
    final snapLeft = centerX < (bounds.left + bounds.right + _idleVisualSize) / 2;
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
        final safePad = _effectiveSafePadding(mq);
        if ((viewport != _lastViewport || safePad != _lastSafePadding) && !_isDragging) {
          _liveDragPos.value = null;
        }
        _lastViewport = viewport;
        _lastSafePadding = safePad;

        if (_inlineChatOpen) {
          return Stack(
            fit: StackFit.expand,
            children: [
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => setState(() => _inlineChatOpen = false),
                child: ColoredBox(color: Colors.black.withValues(alpha: 0.52)),
              ),
              NaraChatSheet(
                controller: ctrl,
                onClose: () {
                  if (mounted) setState(() => _inlineChatOpen = false);
                },
              ),
            ],
          );
        }

        final keyboardOpen = mq.viewInsets.bottom > 0;
        final bounds = _dragBounds(viewport, safePad);
        final isLandscape = viewport.width > viewport.height;
        final isActive = ctrl.isActive;
        final state = ctrl.visualState;

        final isAmber = state == JarvisVisualState.warning || state == JarvisVisualState.confirming;
        final accent = isAmber
            ? const Color(0xFFF59E0B)
            : (state == JarvisVisualState.speaking || state == JarvisVisualState.success
                ? const Color(0xFF22D3EE)
                : const Color(0xFF10B981));

        // Center active orb horizontally within video display rect (or screen)
        final videoRect = ctrl.activeVideoBounds.value;
        final activeCenterX = (videoRect != null && videoRect.width > _orbCanvasSize)
            ? videoRect.center.dx
            : viewport.width / 2.0;
        final activeBottomEdge = (videoRect != null && videoRect.height > _orbCanvasSize)
            ? math.min(videoRect.bottom - 10.0, viewport.height - safePad.bottom - 10.0)
            : viewport.height - safePad.bottom - (isLandscape ? 14.0 : 80.0);

        final activeSize = state == JarvisVisualState.listening ? _orbCanvasSize : _orbCanvasSize * 0.92;
        final activeLeft = (activeCenterX - activeSize / 2.0)
            .clamp(safePad.left + 8.0, viewport.width - activeSize - safePad.right - 8.0);
        final activeTop = (activeBottomEdge - activeSize)
            .clamp(safePad.top + 56.0, viewport.height - activeSize - 8.0);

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

                final bool hiddenToEdgeStrip = !isActive && _idleDimmed && !_isDragging;
                final bool snappedLeft = ctrl.normX < 0.5;
                final double hiddenStripLeft = snappedLeft
                    ? bounds.left
                    : (bounds.right + _idleVisualSize - _hiddenStripWidth);
                final double hiddenStripTop = (clampedIdle.dy + (_idleVisualSize - _hiddenStripHeight) / 2.0)
                    .clamp(bounds.top, (bounds.bottom + _idleVisualSize - _hiddenStripHeight).clamp(bounds.top, viewport.height));

                final double targetLeft = isActive
                    ? activeLeft
                    : (hiddenToEdgeStrip ? hiddenStripLeft : clampedIdle.dx);
                final double targetTop = isActive
                    ? activeTop
                    : (hiddenToEdgeStrip ? hiddenStripTop : clampedIdle.dy);
                final double targetWidth = isActive
                    ? activeSize
                    : (hiddenToEdgeStrip ? _hiddenStripWidth : _idleVisualSize);
                final double targetHeight = isActive
                    ? activeSize
                    : (hiddenToEdgeStrip ? _hiddenStripHeight : _idleVisualSize);

                return Stack(
                  fit: StackFit.expand,
                  children: [
                    // Sleek floating response & confirmation pill above the Nara Orb (zero emojis / checkmarks)
                    if (isActive)
                      Positioned(
                        left: safePad.left + 18,
                        right: safePad.right + 18,
                        bottom: viewport.height - targetTop + 8,
                        child: Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 356),
                            child: Material(
                              color: Colors.transparent,
                              child: InkWell(
                                borderRadius: BorderRadius.circular(
                                  state == JarvisVisualState.confirming ? 16 : 22,
                                ),
                                onTap: state == JarvisVisualState.confirming
                                    ? null
                                    : () => _openNaraChat(context, ctrl),
                                child: AnimatedContainer(
                                  duration: const Duration(milliseconds: 220),
                                  curve: Curves.easeOutCubic,
                                  padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
                                  decoration: BoxDecoration(
                                    color: const Color(0xF214161B),
                                    borderRadius: BorderRadius.circular(
                                      state == JarvisVisualState.confirming ? 16 : 22,
                                    ),
                                    border: Border.all(
                                      color: isAmber
                                          ? const Color(0xFFF59E0B).withValues(alpha: 0.6)
                                          : accent.withValues(alpha: 0.35),
                                      width: 1.1,
                                    ),
                                    boxShadow: [
                                      BoxShadow(
                                        color: Colors.black.withValues(alpha: 0.50),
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
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          if (state == JarvisVisualState.scanning)
                                            SizedBox(
                                              width: 14,
                                              height: 14,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                                valueColor: AlwaysStoppedAnimation<Color>(accent),
                                              ),
                                            )
                                          else
                                            Icon(
                                              switch (state) {
                                                JarvisVisualState.listening => Icons.graphic_eq_rounded,
                                                JarvisVisualState.thinking => Icons.auto_awesome_rounded,
                                                JarvisVisualState.scanning => Icons.document_scanner_rounded,
                                                JarvisVisualState.confirming ||
                                                JarvisVisualState.warning =>
                                                  Icons.warning_amber_rounded,
                                                JarvisVisualState.speaking ||
                                                JarvisVisualState.success =>
                                                  Icons.check_circle_rounded,
                                                JarvisVisualState.idle => Icons.auto_awesome_rounded,
                                              },
                                              size: 16,
                                              color: accent,
                                            ),
                                          const SizedBox(width: 8),
                                          Expanded(
                                            child: Text(
                                              switch (state) {
                                                JarvisVisualState.listening =>
                                                  ctrl.liveTranscript.isEmpty
                                                      ? (ctrl.isEnglish
                                                          ? 'Listening...'
                                                          : 'Mendengarkan...')
                                                      : ctrl.liveTranscript,
                                                JarvisVisualState.thinking =>
                                                  ctrl.isEnglish ? 'Thinking...' : 'Memproses...',
                                                JarvisVisualState.scanning =>
                                                  ctrl.scanningAppName.isNotEmpty
                                                      ? 'Scan · ${ctrl.scanningAppName}...'
                                                      : (ctrl.responseText.isNotEmpty
                                                          ? ctrl.responseText
                                                          : 'Scan layar...'),
                                                JarvisVisualState.confirming => ctrl.responseText,
                                                JarvisVisualState.speaking ||
                                                JarvisVisualState.success =>
                                                  ctrl.responseText,
                                                JarvisVisualState.warning => ctrl.responseText,
                                                JarvisVisualState.idle => 'Nara',
                                              },
                                              maxLines: 3,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                color: Colors.white,
                                                fontSize: 12.5,
                                                fontWeight: FontWeight.w500,
                                                height: 1.35,
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 6),
                                          Tooltip(
                                            message: 'Buka Nara Chat',
                                            child: GestureDetector(
                                              onTap: () => _openNaraChat(context, ctrl),
                                              child: const Padding(
                                                padding: EdgeInsets.all(2),
                                                child: Icon(
                                                  Icons.chat_bubble_outline_rounded,
                                                  size: 15,
                                                  color: Color(0xFF94A3B8),
                                                ),
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 6),
                                          GestureDetector(
                                            onTap: ctrl.cancel,
                                            child: const Padding(
                                              padding: EdgeInsets.all(2),
                                              child: Icon(
                                                Icons.close_rounded,
                                                size: 16,
                                                color: Color(0xFF94A3B8),
                                              ),
                                            ),
                                          ),
                                        ],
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
                      ),

                    // Exact Preview-Matched Nara Floating Orb (Auto-Hides to Dim Edge Strip when Idle!)
                    AnimatedPositioned(
                      duration: _isDragging
                          ? Duration.zero
                          : const Duration(milliseconds: 280),
                      curve: Curves.easeOutCubic,
                      left: targetLeft,
                      top: targetTop,
                      width: targetWidth,
                      height: targetHeight,
                      child: Material(
                        color: Colors.transparent,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () {
                            _armIdleDimTimer();
                            if (state == JarvisVisualState.idle) {
                              ctrl.startListening();
                            } else if (state == JarvisVisualState.listening) {
                              // Only finalize if user already spoke; otherwise keep listening!
                              if (ctrl.liveTranscript.trim().isNotEmpty) {
                                ctrl.stopListeningNow();
                              }
                            } else if (state != JarvisVisualState.confirming) {
                              // Tapping the open bottom-center orb ALWAYS starts/continues listening
                              // (never closes! Close only via 'x', saying "udah/cukup", or timeout).
                              ctrl.startListening();
                            }
                          },
                          onLongPress: state == JarvisVisualState.idle
                              ? () => _openNaraChat(context, ctrl)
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
                          child: hiddenToEdgeStrip
                              ? AnimatedOpacity(
                                  duration: const Duration(milliseconds: 300),
                                  opacity: 0.32,
                                  child: Align(
                                    alignment: snappedLeft ? Alignment.centerLeft : Alignment.centerRight,
                                    child: Container(
                                      width: 8,
                                      height: _hiddenStripHeight,
                                      decoration: BoxDecoration(
                                        color: const Color(0xFF14161B),
                                        borderRadius: snappedLeft
                                            ? const BorderRadius.horizontal(right: Radius.circular(8))
                                            : const BorderRadius.horizontal(left: Radius.circular(8)),
                                        border: Border.all(
                                          color: const Color(0xFF10B981).withValues(alpha: 0.55),
                                          width: 1,
                                        ),
                                      ),
                                      child: Center(
                                        child: Container(
                                          width: 2.5,
                                          height: 20,
                                          decoration: BoxDecoration(
                                            color: const Color(0xFF10B981),
                                            borderRadius: BorderRadius.circular(999),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                )
                              : AnimatedScale(
                                  scale: _isDragging ? 1.12 : 1.0,
                                  duration: const Duration(milliseconds: 220),
                                  curve: Curves.easeOutCubic,
                                  child: Stack(
                                    alignment: Alignment.center,
                                    children: [
                                      Positioned.fill(
                                        child: isActive
                                            ? AnimatedBuilder(
                                                animation: _auraCtrl,
                                                builder: (_, __) => _buildOrbCanvas(
                                                  t: _phaseT,
                                                  state: state,
                                                  soundLevel: ctrl.soundLevel,
                                                  isAmber: isAmber,
                                                ),
                                              )
                                            : _buildOrbCanvas(
                                                t: 0.4,
                                                state: JarvisVisualState.idle,
                                                soundLevel: 0.0,
                                                isAmber: false,
                                              ),
                                      ),
                                      if (state == JarvisVisualState.scanning)
                                        SizedBox(
                                          width: 22,
                                          height: 22,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2.2,
                                            valueColor: AlwaysStoppedAnimation<Color>(accent),
                                          ),
                                        ),
                                    ],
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

  Widget _buildOrbCanvas({
    required double t,
    required JarvisVisualState state,
    required double soundLevel,
    required bool isAmber,
  }) {
    final isIdle = state == JarvisVisualState.idle;
    final isListen = state == JarvisVisualState.listening;
    final ampScale = isIdle
        ? 0.22
        : (isListen ? (0.65 + soundLevel * 0.65).clamp(0.65, 1.35) : 0.60);
    final speakPulse = (state == JarvisVisualState.speaking || state == JarvisVisualState.success)
        ? 1.0 + 0.035 * math.sin(t * 2.2)
        : 1.0;

    return Transform.scale(
      scale: speakPulse,
      child: CustomPaint(
        painter: _NaraPreviewOrbPainter(
          t: t,
          ampScale: ampScale,
          isIdle: isIdle,
          isAmber: isAmber,
        ),
      ),
    );
  }
}

/// 1:1 Flutter translation of `nara_orb_preview.html`:
/// - Soft radial outer halo (#10B981 28% -> #22D3EE 12% -> transparent 72%)
/// - Dark glass center core (#1B2430 -> #0C0F14)
/// - 2 breathing aurora blobs clipped inside the glass core
/// - 3 organic multi-lobe `drawEdgeWaveRing` perimeter waves (96 steps, glow + crisp stroke)
class _NaraPreviewOrbPainter extends CustomPainter {
  final double t;
  final double ampScale;
  final bool isIdle;
  final bool isAmber;

  const _NaraPreviewOrbPainter({
    required this.t,
    required this.ampScale,
    required this.isIdle,
    required this.isAmber,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final cx = w / 2.0;
    final cy = h / 2.0;
    final s = math.min(w, h) / 128.0; // Exact 128px preview coordinate scale
    final r = 42.0 * s;

    final c1 = isAmber ? const Color(0xFFF59E0B) : const Color(0xFF10B981);
    final c2 = isAmber ? const Color(0xFFFBBF24) : const Color(0xFF22D3EE);
    final c3 = isAmber ? const Color(0xFFFDE68A) : const Color(0xFFA7F3D0);

    // 1. Outer ambient radial glow (matches #orb-glow)
    final glowOpacity = isIdle ? 0.35 : 1.0;
    final glowRect = Rect.fromCircle(center: Offset(cx, cy), radius: (isIdle ? 52.0 : 68.0) * s);
    final glowPaint = Paint()
      ..shader = RadialGradient(
        colors: [
          c1.withValues(alpha: 0.28 * glowOpacity),
          c2.withValues(alpha: 0.12 * glowOpacity),
          Colors.transparent,
        ],
        stops: const [0.0, 0.45, 0.72],
      ).createShader(glowRect);
    canvas.drawCircle(Offset(cx, cy), (isIdle ? 52.0 : 68.0) * s, glowPaint);

    // 2. Soft dark glass center core (#1B2430 -> #0C0F14) + 2 breathing aurora blobs
    canvas.save();
    final corePath = Path()..addOval(Rect.fromCircle(center: Offset(cx, cy), radius: r - 2.0 * s));
    canvas.clipPath(corePath);

    final bgShader = RadialGradient(
      center: const Alignment(0.0, -0.24),
      radius: 1.05,
      colors: const [Color(0xFF1B2430), Color(0xFF0C0F14)],
    ).createShader(Rect.fromCircle(center: Offset(cx, cy), radius: r));
    canvas.drawCircle(Offset(cx, cy), r, Paint()..shader = bgShader);

    // Aurora blob 1 (emerald)
    final b1 = Offset(cx + math.cos(t * 0.7) * 12.0 * s, cy + math.sin(t * 0.9) * 10.0 * s);
    final b1Alpha = (0.38 * ampScale + 0.08).clamp(0.0, 0.85);
    canvas.drawCircle(
      b1,
      34.0 * s,
      Paint()
        ..shader = RadialGradient(
          colors: [c1.withValues(alpha: b1Alpha), c1.withValues(alpha: 0.0)],
        ).createShader(Rect.fromCircle(center: b1, radius: 34.0 * s)),
    );

    // Aurora blob 2 (cyan)
    final b2 = Offset(cx + math.cos(-t * 0.6 + 2.2) * 14.0 * s, cy + math.sin(-t * 0.8 + 1.1) * 10.0 * s);
    final b2Alpha = (0.32 * ampScale + 0.05).clamp(0.0, 0.80);
    canvas.drawCircle(
      b2,
      30.0 * s,
      Paint()
        ..shader = RadialGradient(
          colors: [c2.withValues(alpha: b2Alpha), c2.withValues(alpha: 0.0)],
        ).createShader(Rect.fromCircle(center: b2, radius: 30.0 * s)),
    );
    canvas.restore();

    // 3. Exact `drawEdgeWaveRing` x 3 layers around the perimeter
    _drawEdgeWaveRing(
      canvas,
      cx: cx,
      cy: cy,
      baseR: r + 1.0 * s,
      phase: t * 1.4,
      amp: 5.2 * ampScale * s,
      lobes: 3,
      color: c1,
      alpha: isIdle ? 0.45 : 0.92,
      lineWidth: 2.4 * s,
      blurSigma: 6.0 * s,
    );
    _drawEdgeWaveRing(
      canvas,
      cx: cx,
      cy: cy,
      baseR: r + 2.0 * s,
      phase: -t * 1.1 + 1.6,
      amp: 4.4 * ampScale * s,
      lobes: 4,
      color: c2,
      alpha: isIdle ? 0.30 : 0.78,
      lineWidth: 2.0 * s,
      blurSigma: 5.5 * s,
    );
    _drawEdgeWaveRing(
      canvas,
      cx: cx,
      cy: cy,
      baseR: r,
      phase: t * 0.9 + 3.1,
      amp: 3.0 * ampScale * s,
      lobes: 5,
      color: c3,
      alpha: isIdle ? 0.20 : 0.60,
      lineWidth: 1.4 * s,
      blurSigma: 4.5 * s,
    );
  }

  void _drawEdgeWaveRing(
    Canvas canvas, {
    required double cx,
    required double cy,
    required double baseR,
    required double phase,
    required double amp,
    required int lobes,
    required Color color,
    required double alpha,
    required double lineWidth,
    required double blurSigma,
  }) {
    const steps = 96;
    final path = Path();
    for (int i = 0; i <= steps; i++) {
      final a = (i / steps) * math.pi * 2.0;
      final wobble = math.sin(a * lobes + phase) * amp +
          math.sin(a * (lobes + 2) - phase * 1.35) * (amp * 0.45);
      final rr = baseR + wobble;
      final x = cx + math.cos(a) * rr;
      final y = cy + math.sin(a) * rr;
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    path.close();

    // Soft glow pass (matches canvas shadowColor + shadowBlur: 12)
    final glowPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = lineWidth + 1.2
      ..color = color.withValues(alpha: alpha * 0.55)
      ..maskFilter = MaskFilter.blur(BlurStyle.normal, blurSigma);
    canvas.drawPath(path, glowPaint);

    // Crisp organic perimeter wave stroke
    final strokePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = lineWidth
      ..color = color.withValues(alpha: alpha);
    canvas.drawPath(path, strokePaint);
  }

  @override
  bool shouldRepaint(covariant _NaraPreviewOrbPainter oldDelegate) {
    return oldDelegate.t != t ||
        oldDelegate.ampScale != ampScale ||
        oldDelegate.isIdle != isIdle ||
        oldDelegate.isAmber != isAmber;
  }
}
