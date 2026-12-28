import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';

import '../core/auto_hide_tab_prefs.dart';
import '../core/jarvis_controller.dart';
import '../screens/nara/nara_chat_sheet.dart';

/// Global Nara Floating Orb Overlay:
/// - `NaraOrbPainter`: 3 organic multi-lobe perimeter wave rings with soft glow + dark glass radial core + 2 breathing aurora blobs.
/// - Idle: stops AnimationController completely (0% CPU/GPU), respects `AutoHideTabController.instance.orbOpacity`, `orbSize`, and `customOrbNormPos`.
/// - Stays strictly inside active 16:9 2nd Monitor `activeVideoBounds` (BOTH active orb AND collapsed edge tab never leak into black bars) and respects punch-hole SafeArea.
/// - Suppresses BOTH floating live text pill AND floating overlay orb whenever `controller.isChatSheetOpen == true` (ZERO duplicate orb!).
/// - Renders ONE sleek live status pill (e.g. `auto_scroll`) with tiny spinner + label + Stop button right above the floating Nara pill (or bottom-center when orb is idle).
/// - Auto-hides smoothly (`viewInsets.bottom > 0`) whenever soft keyboard is open.
class JarvisOverlay extends StatefulWidget {
  final JarvisController controller;
  final GlobalKey<NavigatorState>? navigatorKey;

  const JarvisOverlay({
    super.key,
    required this.controller,
    this.navigatorKey,
  });

  @override
  State<JarvisOverlay> createState() => _JarvisOverlayState();
}

class _JarvisOverlayState extends State<JarvisOverlay> with TickerProviderStateMixin {
  static const double _orbCanvasSize = 104.0;
  static const double _edgeMargin = 0.0;
  static const double _navClearance = 82.0;
  static const double _holdScaleTarget = 1.22;
  static const Cubic _emilEaseOut = Cubic(0.23, 1.0, 0.32, 1.0);
  static const SpringDescription _orbHoldSpring = SpringDescription(
    mass: 1.0,
    stiffness: 360.0,
    damping: 22.0,
  );

  late final AnimationController _snapCtrl;
  late final AnimationController _auraCtrl;
  late final AnimationController _holdFillCtrl;
  late final AnimationController _holdScaleCtrl;
  final ValueNotifier<Offset?> _liveDragPos = ValueNotifier<Offset?>(null);
  Animation<Offset>? _snapAnim;
  bool _isDragging = false;
  bool _idleDimmed = false;
  bool _inlineChatOpen = false;
  bool _lastHoldVisual = false;
  Timer? _idleDimTimer;
  Size _lastViewport = Size.zero;
  EdgeInsets _lastSafePadding = EdgeInsets.zero;

  // Unified pointer state machine for Hold-to-Talk vs Drag vs Tap (zero gesture conflict)
  int? _orbPointerId;
  Offset _orbDownGlobal = Offset.zero;
  Offset _orbLastGlobal = Offset.zero;
  bool _orbHoldStarted = false;
  bool _orbLongPressChatFired = false;
  bool _orbWasHiddenOnDown = false;
  bool _orbWasActiveOnDown = false;
  Timer? _orbHoldTimer;

  // Continuous phase accumulator while active (frozen at 0% CPU when idle)
  double _phaseT = 0.0;
  Duration _lastTick = Duration.zero;

  @override
  void initState() {
    super.initState();
    _snapCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 300),
    )..addListener(() {
        if (_snapAnim != null) {
          _liveDragPos.value = _snapAnim!.value;
        }
      });

    // Stopped completely when idle so GPU/CPU usage is strictly 0%
    _auraCtrl = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 60),
    )..addListener(() {
        final now = _auraCtrl.lastElapsedDuration ?? Duration.zero;
        final dtSec = ((now - _lastTick).inMicroseconds / 1e6).clamp(0.0, 0.05);
        _lastTick = now;
        final state = widget.controller.visualState;
        final radPerSec = (state == JarvisVisualState.listening || widget.controller.isHoldRecording)
            ? 5.2
            : 3.0;
        _phaseT += radPerSec * dtSec;
      });

    // Hold-only internal liquid rise + drain controller (strictly 0% idle CPU)
    _holdFillCtrl = AnimationController(
      vsync: this,
      value: 0.0,
      duration: const Duration(milliseconds: 360),
      reverseDuration: const Duration(milliseconds: 180),
    )..addStatusListener((status) {
        if (status == AnimationStatus.dismissed) {
          _syncAuraAnimation();
        }
      });

    // Subtle spring scale-up (1.22x) strictly while holding the Nara Orb
    _holdScaleCtrl = AnimationController(
      vsync: this,
      value: 1.0,
      lowerBound: 0.85,
      upperBound: 1.35,
    );

    widget.controller.addListener(_onControllerUpdated);
    widget.controller.activeVideoBounds.addListener(_onBoundsChanged);
    _syncAuraAnimation();
    _armIdleDimTimer();
  }

  @override
  void dispose() {
    _idleDimTimer?.cancel();
    _orbHoldTimer?.cancel();
    widget.controller.removeListener(_onControllerUpdated);
    widget.controller.activeVideoBounds.removeListener(_onBoundsChanged);
    _snapCtrl.dispose();
    _auraCtrl.dispose();
    _holdFillCtrl.dispose();
    _holdScaleCtrl.dispose();
    _liveDragPos.dispose();
    super.dispose();
  }

  static double _safeClamp(double value, double minVal, double maxVal) {
    if (maxVal <= minVal) return minVal;
    return value.clamp(minVal, maxVal);
  }

  void _onBoundsChanged() {
    if (!mounted) return;
    if (_snapCtrl.isAnimating) {
      _snapCtrl.stop();
    }
    if (!_isDragging) {
      _liveDragPos.value = null;
    }
    setState(() {});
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

  void _syncHoldLiquid(bool holding) {
    if (holding == _lastHoldVisual) return;
    _lastHoldVisual = holding;
    if (mounted && MediaQuery.disableAnimationsOf(context)) {
      _holdFillCtrl.value = holding ? 1.0 : 0.0;
      _holdScaleCtrl.value = 1.0;
      return;
    }
    if (holding) {
      _holdFillCtrl.animateTo(
        1.0,
        duration: const Duration(milliseconds: 360),
        curve: const Cubic(0.22, 1.0, 0.36, 1.0),
      );
      _holdScaleCtrl.animateWith(
        SpringSimulation(_orbHoldSpring, _holdScaleCtrl.value, _holdScaleTarget, 0.4),
      );
    } else {
      _holdFillCtrl.animateTo(
        0.0,
        duration: const Duration(milliseconds: 180),
        curve: _emilEaseOut,
      );
      _holdScaleCtrl.animateTo(
        1.0,
        duration: const Duration(milliseconds: 180),
        curve: _emilEaseOut,
      );
    }
  }

  void _syncAuraAnimation() {
    final ctrl = widget.controller;
    final holding = ctrl.isHoldRecording && !ctrl.isChatSheetOpen;
    _syncHoldLiquid(holding);

    final active = (ctrl.isActive || holding || _holdFillCtrl.value > 0.001) &&
        !ctrl.isChatSheetOpen;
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
      if (!ctrl.isChatSheetOpen) {
        _armIdleDimTimer();
      }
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
    final navCtx = widget.navigatorKey?.currentContext;
    if (navCtx != null && Navigator.maybeOf(navCtx) != null) {
      showNaraChatSheet(navCtx, ctrl);
      return;
    }
    if (Navigator.maybeOf(context) != null) {
      showNaraChatSheet(context, ctrl);
      return;
    }
    if (mounted && !_inlineChatOpen) {
      ctrl.setChatSheetOpen(true);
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

  /// Intersects [activeVideoBounds] with the physical safe viewport so display switches
  /// or transient layout frames NEVER produce inverted bounds or leak into black bars.
  Rect? _effectiveVideoRect(Size viewport, EdgeInsets safePadding, double minDim) {
    final raw = widget.controller.activeVideoBounds.value;
    if (raw == null || !raw.isFinite || raw.isEmpty) return null;

    final left = _safeClamp(math.max(raw.left, safePadding.left), 0.0, viewport.width);
    final right = _safeClamp(
      math.min(raw.right, viewport.width - safePadding.right),
      left,
      viewport.width,
    );
    final top = _safeClamp(math.max(raw.top, safePadding.top), 0.0, viewport.height);
    final bottom = _safeClamp(
      math.min(raw.bottom, viewport.height - safePadding.bottom),
      top,
      viewport.height,
    );
    final rect = Rect.fromLTRB(left, top, right, bottom);
    if (rect.width < minDim || rect.height < minDim) return null;
    return rect;
  }

  Rect _dragBounds(Size viewport, EdgeInsets safePadding, double orbSize, Rect? videoRect) {
    final isLandscape = viewport.width > viewport.height;
    final bottomClear = isLandscape ? 6.0 : _navClearance;

    double minX = safePadding.left + _edgeMargin;
    double maxX = math.max(minX, viewport.width - safePadding.right - orbSize - _edgeMargin);
    double minY = safePadding.top + 8.0;
    double maxY = math.max(minY, viewport.height - safePadding.bottom - bottomClear - orbSize);

    // Stay strictly inside the active 16:9 2nd Monitor video display area (never in black bars)
    if (videoRect != null) {
      minX = videoRect.left;
      maxX = math.max(minX, videoRect.right - orbSize);
      minY = videoRect.top;
      maxY = math.max(minY, videoRect.bottom - orbSize);
    }

    return Rect.fromLTRB(minX, minY, maxX, maxY);
  }

  Offset _savedIdleOffset(Rect bounds, AutoHideTabController tabPrefs) {
    final customNorm = tabPrefs.customOrbNormPos;
    final nx = (customNorm?.dx ?? widget.controller.normX).clamp(0.0, 1.0);
    final ny = (customNorm?.dy ?? widget.controller.normY).clamp(0.0, 1.0);
    return Offset(
      bounds.left + nx * bounds.width,
      bounds.top + ny * bounds.height,
    );
  }

  void _snapToEdge(Offset current, Rect bounds, double orbSize) {
    final centerX = current.dx + orbSize / 2.0;
    final snapLeft = centerX < (bounds.left + bounds.right + orbSize) / 2.0;
    final targetX = snapLeft ? bounds.left : bounds.right;
    final targetY = _safeClamp(current.dy, bounds.top, bounds.bottom);
    final target = Offset(targetX, targetY);

    _snapAnim = Tween<Offset>(begin: current, end: target).animate(
      CurvedAnimation(parent: _snapCtrl, curve: const Cubic(0.23, 1.0, 0.32, 1.0)),
    );
    _snapCtrl.forward(from: 0);

    final normX = bounds.width > 0 ? ((target.dx - bounds.left) / bounds.width).clamp(0.0, 1.0) : 0.0;
    final normY = bounds.height > 0 ? ((target.dy - bounds.top) / bounds.height).clamp(0.0, 1.0) : 0.84;
    widget.controller.savePosition(normX, normY);
    if (AutoHideTabController.instance.customOrbNormPos != null) {
      AutoHideTabController.instance.setCustomOrbNormPos(Offset(normX, normY));
    }
    _armIdleDimTimer();
  }

  Widget _buildLiveActivityPill(
    BuildContext context,
    JarvisController ctrl,
    ({String id, String label, bool canStop}) activity,
    Color accent,
  ) {
    return RepaintBoundary(
      child: Material(
        color: Colors.transparent,
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
          decoration: BoxDecoration(
            color: const Color(0xF20F1218),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: accent.withValues(alpha: 0.42),
              width: 1.0,
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.46),
                blurRadius: 16,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 13,
                height: 13,
                child: CircularProgressIndicator(
                  strokeWidth: 1.9,
                  valueColor: AlwaysStoppedAnimation<Color>(accent),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  activity.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Color(0xFFF1F5F9),
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              if (activity.canStop) ...[
                const SizedBox(width: 8),
                InkWell(
                  borderRadius: BorderRadius.circular(999),
                  onTap: () {
                    HapticFeedback.selectionClick();
                    ctrl.stopLiveActivity();
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: const Color(0xFFEF4444).withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: const Color(0xFFEF4444).withValues(alpha: 0.50),
                      ),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.stop_rounded, size: 13, color: Color(0xFFF87171)),
                        SizedBox(width: 4),
                        Text(
                          'Stop',
                          style: TextStyle(
                            color: Color(0xFFFCA5A5),
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tabPrefs = AutoHideTabController.instance;
    final themePrimary = Theme.of(context).colorScheme.primary;
    return AnimatedBuilder(
      animation: Listenable.merge([widget.controller, tabPrefs]),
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
                onTap: () {
                  ctrl.setChatSheetOpen(false);
                  setState(() => _inlineChatOpen = false);
                },
                child: ColoredBox(color: Colors.black.withValues(alpha: 0.52)),
              ),
              NaraChatSheet(
                controller: ctrl,
                onClose: () {
                  ctrl.setChatSheetOpen(false);
                  if (mounted) setState(() => _inlineChatOpen = false);
                },
              ),
            ],
          );
        }

        // Strictly hide BOTH floating live text pill AND floating overlay orb while NaraChatSheet is open!
        if (ctrl.isChatSheetOpen) {
          return const SizedBox.shrink();
        }

        final keyboardOpen = mq.viewInsets.bottom > 0;
        final double orbSize = tabPrefs.orbSize.clamp(
          AutoHideTabController.minOrbSize,
          AutoHideTabController.maxOrbSize,
        );
        final double orbOpacity = tabPrefs.orbOpacity.clamp(
          AutoHideTabController.minOrbOpacity,
          AutoHideTabController.maxOrbOpacity,
        );

        final videoRect = _effectiveVideoRect(viewport, safePad, orbSize + 4.0);
        final bounds = _dragBounds(viewport, safePad, orbSize, videoRect);
        final isLandscape = viewport.width > viewport.height;
        final isActive = ctrl.isActive;
        final state = ctrl.visualState;
        final liveActivity = ctrl.activeLiveActivity;

        final isAmber = state == JarvisVisualState.warning || state == JarvisVisualState.confirming;
        final accent = isAmber
            ? const Color(0xFFF59E0B)
            : (state == JarvisVisualState.speaking || state == JarvisVisualState.success
                ? const Color(0xFF22D3EE)
                : themePrimary);

        // Strictly clamp active orb INSIDE 16:9 videoRect (when present) and SafeArea
        final double activeSize = state == JarvisVisualState.listening
            ? _orbCanvasSize
            : _orbCanvasSize * 0.90;
        final double activeMinLeft = videoRect != null ? videoRect.left : (safePad.left + 8.0);
        final double activeMaxLeft = videoRect != null
            ? math.max(activeMinLeft, videoRect.right - activeSize)
            : math.max(activeMinLeft, viewport.width - activeSize - safePad.right - 8.0);
        final double activeCenterX = videoRect != null ? videoRect.center.dx : (viewport.width / 2.0);
        final double activeLeft = _safeClamp(
          activeCenterX - activeSize / 2.0,
          activeMinLeft,
          activeMaxLeft,
        );

        final double activeMinTop = videoRect != null ? videoRect.top : (safePad.top + 48.0);
        final double activeBottomLimit = videoRect != null
            ? math.min(videoRect.bottom - 6.0, viewport.height - safePad.bottom - 6.0)
            : viewport.height - safePad.bottom - (isLandscape ? 14.0 : 80.0);
        final double activeMaxTop = math.max(activeMinTop, activeBottomLimit - activeSize);
        final double activeTop = _safeClamp(activeBottomLimit - activeSize, activeMinTop, activeMaxTop);

        final double hiddenTabW = tabPrefs.width;
        final double hiddenTabH = tabPrefs.height;
        final double hiddenTabOpacity = tabPrefs.opacity;

        return IgnorePointer(
          ignoring: keyboardOpen,
          child: AnimatedOpacity(
            duration: const Duration(milliseconds: 180),
            opacity: keyboardOpen ? 0.0 : 1.0,
            child: ValueListenableBuilder<Offset?>(
              valueListenable: _liveDragPos,
              builder: (_, dragPos, __) {
                final idlePos = dragPos ?? _savedIdleOffset(bounds, tabPrefs);
                final clampedIdle = Offset(
                  _safeClamp(idlePos.dx, bounds.left, bounds.right),
                  _safeClamp(idlePos.dy, bounds.top, bounds.bottom),
                );

                final bool hiddenToEdgeStrip = !isActive && _idleDimmed && !_isDragging;
                final double effectiveNormX = tabPrefs.customOrbNormPos?.dx ?? ctrl.normX;
                final bool snappedLeft = effectiveNormX < 0.5;

                double hiddenStripLeft = snappedLeft
                    ? bounds.left
                    : (bounds.right + orbSize - hiddenTabW);
                // Strictly lock collapsed Nara edge tab INSIDE the 16:9 video frame (NEVER spill into black bars!)
                if (videoRect != null) {
                  hiddenStripLeft = _safeClamp(
                    hiddenStripLeft,
                    videoRect.left,
                    math.max(videoRect.left, videoRect.right - hiddenTabW),
                  );
                } else {
                  hiddenStripLeft = _safeClamp(
                    hiddenStripLeft,
                    safePad.left,
                    math.max(safePad.left, viewport.width - safePad.right - hiddenTabW),
                  );
                }

                final double hiddenMinTop = videoRect != null ? videoRect.top : bounds.top;
                final double hiddenMaxTop = videoRect != null
                    ? math.max(hiddenMinTop, videoRect.bottom - hiddenTabH)
                    : math.max(bounds.top, bounds.bottom + orbSize - hiddenTabH);
                final double hiddenStripTop = _safeClamp(
                  clampedIdle.dy + (orbSize - hiddenTabH) / 2.0,
                  hiddenMinTop,
                  hiddenMaxTop,
                );

                final double targetLeft = isActive
                    ? activeLeft
                    : (hiddenToEdgeStrip ? hiddenStripLeft : clampedIdle.dx);
                final double targetTop = isActive
                    ? activeTop
                    : (hiddenToEdgeStrip ? hiddenStripTop : clampedIdle.dy);
                final double targetWidth = isActive
                    ? activeSize
                    : (hiddenToEdgeStrip ? hiddenTabW : orbSize);
                final double targetHeight = isActive
                    ? activeSize
                    : (hiddenToEdgeStrip ? hiddenTabH : orbSize);

                // Live transcript & response text for pill
                final String pillPrimaryText = switch (state) {
                  JarvisVisualState.listening => ctrl.liveTranscript.isNotEmpty
                      ? ctrl.liveTranscript
                      : (ctrl.responseText.isNotEmpty
                          ? ctrl.responseText
                          : (ctrl.isHoldRecording
                              ? (ctrl.isEnglish
                                  ? 'Hold & speak · release to send'
                                  : 'Tahan & bicara · lepas untuk kirim')
                              : (ctrl.isEnglish ? 'Listening...' : 'Mendengarkan...'))),
                  JarvisVisualState.thinking => ctrl.liveTranscript.isNotEmpty
                      ? ctrl.liveTranscript
                      : (ctrl.isEnglish ? 'Thinking...' : 'Memproses...'),
                  JarvisVisualState.scanning => ctrl.scanningAppName.isNotEmpty
                      ? 'Scan · ${ctrl.scanningAppName}...'
                      : (ctrl.responseText.isNotEmpty ? ctrl.responseText : 'Scan layar...'),
                  JarvisVisualState.ready => ctrl.responseText.isNotEmpty
                      ? ctrl.responseText
                      : (ctrl.isHoldToTalk
                          ? (ctrl.isEnglish ? 'Hold orb to speak' : 'Tahan orb untuk bicara')
                          : (ctrl.isEnglish ? 'Tap orb to speak' : 'Tap orb untuk bicara')),
                  JarvisVisualState.confirming => ctrl.responseText,
                  JarvisVisualState.speaking || JarvisVisualState.success => ctrl.responseText.isNotEmpty
                      ? ctrl.responseText
                      : (ctrl.isEnglish ? 'Nara is speaking...' : 'Nara menjawab...'),
                  JarvisVisualState.warning => ctrl.responseText,
                  JarvisVisualState.idle => 'Nara',
                };

                final String? pillSubHint = switch (state) {
                  JarvisVisualState.listening when ctrl.isHoldRecording =>
                    '${ctrl.formattedRecordingTime} · ${ctrl.isEnglish ? "Release to send" : "Lepas untuk kirim"}',
                  JarvisVisualState.thinking when ctrl.liveTranscript.isNotEmpty =>
                    ctrl.isEnglish ? 'Nara is thinking...' : 'Nara sedang memproses...',
                  JarvisVisualState.speaking when ctrl.liveTranscript.isNotEmpty =>
                    ctrl.liveTranscript,
                  _ => null,
                };

                final double pillRegionLeft = videoRect != null
                    ? videoRect.left + 10.0
                    : safePad.left + 14.0;
                final double pillRegionRight = videoRect != null
                    ? (viewport.width - videoRect.right + 10.0).clamp(0.0, viewport.width)
                    : safePad.right + 14.0;

                return Stack(
                  fit: StackFit.expand,
                  children: [
                    // Standalone sleek live status pill (when orb is idle but e.g. auto_scroll is active)
                    if (!isActive && liveActivity != null)
                      Positioned(
                        left: pillRegionLeft,
                        right: pillRegionRight,
                        bottom: isLandscape
                            ? (safePad.bottom + 14.0)
                            : (safePad.bottom + _navClearance + 10.0),
                        child: Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 340),
                            child: _buildLiveActivityPill(context, ctrl, liveActivity, themePrimary),
                          ),
                        ),
                      ),

                    // Floating live activity pill (directly above) + Nara response/transcript pill above active orb
                    if (isActive)
                      Positioned(
                        left: pillRegionLeft,
                        right: pillRegionRight,
                        bottom: (viewport.height - targetTop + 8.0).clamp(8.0, viewport.height),
                        child: Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 380),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (liveActivity != null) ...[
                                  _buildLiveActivityPill(context, ctrl, liveActivity, themePrimary),
                                  const SizedBox(height: 6),
                                ],
                                RepaintBoundary(
                                  child: Material(
                                    color: Colors.transparent,
                                    child: AnimatedContainer(
                                      duration: const Duration(milliseconds: 180),
                                      curve: _emilEaseOut,
                                      padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
                                      decoration: BoxDecoration(
                                        color: const Color(0xF50E1117),
                                        borderRadius: BorderRadius.circular(
                                          state == JarvisVisualState.confirming ? 18 : 22,
                                        ),
                                        border: Border.all(
                                          color: isAmber
                                              ? const Color(0xFFF59E0B).withValues(alpha: 0.55)
                                              : Colors.white.withValues(alpha: 0.13),
                                          width: 1.0,
                                        ),
                                        boxShadow: [
                                          BoxShadow(
                                            color: Colors.black.withValues(alpha: 0.52),
                                            blurRadius: 20,
                                            offset: const Offset(0, 8),
                                          ),
                                        ],
                                      ),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            Expanded(
                                              child: InkWell(
                                                borderRadius: BorderRadius.circular(14),
                                                onTap: state == JarvisVisualState.confirming
                                                    ? null
                                                    : () => _openNaraChat(context, ctrl),
                                                child: Padding(
                                                  padding: const EdgeInsets.symmetric(vertical: 6),
                                                  child: Row(
                                                    children: [
                                                      if (state == JarvisVisualState.scanning ||
                                                          state == JarvisVisualState.thinking)
                                                        SizedBox(
                                                          width: 15,
                                                          height: 15,
                                                          child: CircularProgressIndicator(
                                                            strokeWidth: 2,
                                                            valueColor: AlwaysStoppedAnimation<Color>(accent),
                                                          ),
                                                        )
                                                      else
                                                        Icon(
                                                          switch (state) {
                                                            JarvisVisualState.listening => Icons.graphic_eq_rounded,
                                                            JarvisVisualState.ready => Icons.mic_none_rounded,
                                                            JarvisVisualState.confirming ||
                                                            JarvisVisualState.warning =>
                                                              Icons.warning_amber_rounded,
                                                            JarvisVisualState.speaking => Icons.volume_up_rounded,
                                                            JarvisVisualState.success => Icons.check_circle_rounded,
                                                            JarvisVisualState.thinking ||
                                                            JarvisVisualState.scanning ||
                                                            JarvisVisualState.idle =>
                                                              Icons.auto_awesome_rounded,
                                                          },
                                                          size: 16,
                                                          color: accent,
                                                        ),
                                                      const SizedBox(width: 8),
                                                      Expanded(
                                                        child: Column(
                                                          mainAxisSize: MainAxisSize.min,
                                                          crossAxisAlignment: CrossAxisAlignment.start,
                                                          children: [
                                                            if (pillSubHint != null &&
                                                                state == JarvisVisualState.speaking) ...[
                                                              Text(
                                                                pillSubHint,
                                                                maxLines: 1,
                                                                overflow: TextOverflow.ellipsis,
                                                                style: const TextStyle(
                                                                  color: Color(0xFF94A3B8),
                                                                  fontSize: 10.5,
                                                                  fontWeight: FontWeight.w500,
                                                                ),
                                                              ),
                                                              const SizedBox(height: 1),
                                                            ],
                                                            Text(
                                                              pillPrimaryText,
                                                              maxLines: 3,
                                                              overflow: TextOverflow.ellipsis,
                                                              style: const TextStyle(
                                                                color: Colors.white,
                                                                fontSize: 12.5,
                                                                fontWeight: FontWeight.w500,
                                                                height: 1.35,
                                                              ),
                                                            ),
                                                            if (pillSubHint != null &&
                                                                state != JarvisVisualState.speaking) ...[
                                                              const SizedBox(height: 2),
                                                              Text(
                                                                pillSubHint,
                                                                maxLines: 1,
                                                                overflow: TextOverflow.ellipsis,
                                                                style: TextStyle(
                                                                  color: accent.withValues(alpha: 0.85),
                                                                  fontSize: 10.5,
                                                                  fontWeight: FontWeight.w600,
                                                                ),
                                                              ),
                                                            ],
                                                          ],
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              ),
                                            ),
                                            // Chat button (40x44 hitbox)
                                            Tooltip(
                                              message: 'Buka Nara Chat',
                                              child: InkWell(
                                                borderRadius: BorderRadius.circular(22),
                                                onTap: () => _openNaraChat(context, ctrl),
                                                child: const SizedBox(
                                                  width: 40,
                                                  height: 44,
                                                  child: Center(
                                                    child: Icon(
                                                      Icons.chat_bubble_outline_rounded,
                                                      size: 17,
                                                      color: Color(0xFF94A3B8),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                            // Close button (44x44 dp hitbox)
                                            Tooltip(
                                              message: 'Tutup Nara',
                                              child: InkWell(
                                                borderRadius: BorderRadius.circular(22),
                                                onTap: () {
                                                  HapticFeedback.selectionClick();
                                                  ctrl.cancel();
                                                },
                                                child: const SizedBox(
                                                  width: 44,
                                                  height: 44,
                                                  child: Center(
                                                    child: Icon(
                                                      Icons.close_rounded,
                                                      size: 19,
                                                      color: Color(0xFFCBD5E1),
                                                    ),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                        if (state == JarvisVisualState.confirming) ...[
                                          Padding(
                                            padding: const EdgeInsets.fromLTRB(0, 6, 8, 6),
                                            child: Row(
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
                                                        fontWeight: FontWeight.w600,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              ],
                            ),
                          ),
                        ),
                      ),

                    // Nara Floating Orb (strictly inside 16:9 video bounds; customizable size, opacity & edge tab)
                    AnimatedPositioned(
                      duration: _isDragging
                          ? Duration.zero
                          : const Duration(milliseconds: 220),
                      curve: const Cubic(0.23, 1.0, 0.32, 1.0),
                      left: targetLeft,
                      top: targetTop,
                      width: targetWidth,
                      height: targetHeight,
                      child: Material(
                        color: Colors.transparent,
                        child: Listener(
                          key: const ValueKey('nara_orb_pointer_listener'),
                          behavior: HitTestBehavior.opaque,
                          onPointerDown: (e) {
                            if (_orbPointerId != null) return;
                            _orbPointerId = e.pointer;
                            _orbDownGlobal = e.position;
                            _orbLastGlobal = e.position;
                            _orbHoldStarted = false;
                            _orbLongPressChatFired = false;
                            _orbWasHiddenOnDown = hiddenToEdgeStrip;
                            _orbWasActiveOnDown = isActive;
                            _orbHoldTimer?.cancel();

                            if (isActive) {
                              if (ctrl.isHoldToTalk && state != JarvisVisualState.confirming) {
                                _orbHoldStarted = true;
                                ctrl.startHoldToTalk();
                              }
                              return;
                            }

                            if (ctrl.isHoldToTalk) {
                              _orbHoldTimer = Timer(const Duration(milliseconds: 145), () {
                                if (!mounted || _orbPointerId != e.pointer || _isDragging) return;
                                _orbHoldStarted = true;
                                _idleDimTimer?.cancel();
                                if (_idleDimmed) setState(() => _idleDimmed = false);
                                ctrl.startHoldToTalk();
                              });
                            } else {
                              _orbHoldTimer = Timer(const Duration(milliseconds: 480), () {
                                if (!mounted || _orbPointerId != e.pointer || _isDragging) return;
                                _orbLongPressChatFired = true;
                                _openNaraChat(context, ctrl);
                              });
                            }
                          },
                          onPointerMove: (e) {
                            if (e.pointer != _orbPointerId) return;
                            final delta = e.position - _orbLastGlobal;
                            _orbLastGlobal = e.position;

                            if (_orbWasActiveOnDown || _orbHoldStarted || _orbLongPressChatFired) {
                              return;
                            }

                            if (!_isDragging && (e.position - _orbDownGlobal).distance > 12.0) {
                              _orbHoldTimer?.cancel();
                              _snapCtrl.stop();
                              _idleDimTimer?.cancel();
                              HapticFeedback.lightImpact();
                              setState(() {
                                _isDragging = true;
                                _idleDimmed = false;
                              });
                              _liveDragPos.value = clampedIdle;
                              return;
                            }

                            if (_isDragging) {
                              final prev = _liveDragPos.value ?? clampedIdle;
                              final next = Offset(
                                _safeClamp(prev.dx + delta.dx, bounds.left, bounds.right),
                                _safeClamp(prev.dy + delta.dy, bounds.top, bounds.bottom),
                              );
                              _liveDragPos.value = next;
                            }
                          },
                          onPointerUp: (e) {
                            if (e.pointer != _orbPointerId) return;
                            _orbPointerId = null;
                            _orbHoldTimer?.cancel();

                            if (_orbHoldStarted) {
                              _orbHoldStarted = false;
                              ctrl.finishHoldToTalk();
                              return;
                            }
                            if (_orbLongPressChatFired) {
                              _orbLongPressChatFired = false;
                              return;
                            }
                            if (_isDragging) {
                              final cur = _liveDragPos.value ?? clampedIdle;
                              setState(() => _isDragging = false);
                              _snapToEdge(cur, bounds, orbSize);
                              return;
                            }

                            _armIdleDimTimer();
                            if (!_orbWasActiveOnDown) {
                              if (_orbWasHiddenOnDown) {
                                HapticFeedback.selectionClick();
                                if (_idleDimmed && mounted) setState(() => _idleDimmed = false);
                              } else if (ctrl.isHoldToTalk) {
                                ctrl.openReadyPanel();
                              } else {
                                ctrl.startListening();
                              }
                            } else if (!ctrl.isHoldToTalk) {
                              if (state == JarvisVisualState.listening) {
                                if (ctrl.isLiveActive) {
                                  ctrl.nudgeLiveTurnEnd();
                                } else {
                                  ctrl.stopListeningNow();
                                }
                              } else if (state != JarvisVisualState.confirming) {
                                ctrl.startListening();
                              }
                            }
                          },
                          onPointerCancel: (e) {
                            if (e.pointer != _orbPointerId) return;
                            _orbPointerId = null;
                            _orbHoldTimer?.cancel();
                            if (_orbHoldStarted) {
                              _orbHoldStarted = false;
                              ctrl.finishHoldToTalk();
                            }
                            if (_isDragging) {
                              final cur = _liveDragPos.value ?? clampedIdle;
                              setState(() => _isDragging = false);
                              _snapToEdge(cur, bounds, orbSize);
                            }
                          },
                          child: hiddenToEdgeStrip
                              ? AnimatedOpacity(
                                  duration: const Duration(milliseconds: 220),
                                  opacity: hiddenTabOpacity,
                                  child: Align(
                                    alignment: snappedLeft ? Alignment.centerLeft : Alignment.centerRight,
                                    child: Container(
                                      width: hiddenTabW,
                                      height: hiddenTabH,
                                      decoration: BoxDecoration(
                                        color: const Color(0xFF14161B),
                                        borderRadius: snappedLeft
                                            ? BorderRadius.horizontal(right: Radius.circular(hiddenTabW))
                                            : BorderRadius.horizontal(left: Radius.circular(hiddenTabW)),
                                        border: Border(
                                          top: BorderSide(color: themePrimary.withValues(alpha: 0.72), width: 1),
                                          bottom: BorderSide(color: themePrimary.withValues(alpha: 0.72), width: 1),
                                          right: snappedLeft
                                              ? BorderSide(color: themePrimary.withValues(alpha: 0.72), width: 1)
                                              : BorderSide.none,
                                          left: snappedLeft
                                              ? BorderSide.none
                                              : BorderSide(color: themePrimary.withValues(alpha: 0.72), width: 1),
                                        ),
                                      ),
                                      child: Center(
                                        child: Container(
                                          width: (hiddenTabW * 0.24).clamp(2.2, 4.0),
                                          height: (hiddenTabH * 0.44).clamp(14.0, 32.0),
                                          decoration: BoxDecoration(
                                            color: themePrimary,
                                            borderRadius: BorderRadius.circular(999),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                )
                              : AnimatedOpacity(
                                  duration: const Duration(milliseconds: 180),
                                  opacity: isActive || _isDragging ? 1.0 : orbOpacity,
                                  child: AnimatedBuilder(
                                    animation: _holdScaleCtrl,
                                    builder: (_, child) {
                                      final scale = _isDragging
                                          ? 1.12
                                          : _holdScaleCtrl.value;
                                      return Transform.scale(
                                        scale: scale,
                                        alignment: Alignment.center,
                                        child: child,
                                      );
                                    },
                                    child: Stack(
                                      alignment: Alignment.center,
                                      children: [
                                        Positioned.fill(
                                          child: (isActive || _holdFillCtrl.value > 0.001)
                                              ? AnimatedBuilder(
                                                  animation: Listenable.merge([
                                                    _auraCtrl,
                                                    _holdFillCtrl,
                                                  ]),
                                                  builder: (_, __) => _buildOrbCanvas(
                                                    t: _phaseT,
                                                    state: state,
                                                    soundLevel: ctrl.soundLevel,
                                                    holdProgress: _holdFillCtrl.value,
                                                    isAmber: isAmber,
                                                    primaryColor: themePrimary,
                                                  ),
                                                )
                                              : _buildOrbCanvas(
                                                  t: 0.4,
                                                  state: JarvisVisualState.idle,
                                                  soundLevel: 0.0,
                                                  holdProgress: 0.0,
                                                  isAmber: false,
                                                  primaryColor: themePrimary,
                                                ),
                                        ),
                                      ],
                                    ),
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
    required double holdProgress,
    required bool isAmber,
    required Color primaryColor,
  }) {
    final isIdle = state == JarvisVisualState.idle && holdProgress <= 0.001;
    final isListen = state == JarvisVisualState.listening || holdProgress > 0.001;
    final ampScale = isIdle
        ? 0.22
        : (isListen
            ? (0.65 + soundLevel * 0.65 + holdProgress * 0.22).clamp(0.65, 1.48)
            : 0.60);
    final speakPulse = (state == JarvisVisualState.speaking || state == JarvisVisualState.success)
        ? 1.0 + 0.035 * math.sin(t * 2.2)
        : 1.0;

    return Transform.scale(
      scale: speakPulse,
      child: CustomPaint(
        painter: NaraOrbPainter(
          t: t,
          ampScale: ampScale,
          holdProgress: holdProgress,
          soundLevel: soundLevel,
          isIdle: isIdle,
          isAmber: isAmber,
          primaryColor: primaryColor,
        ),
      ),
    );
  }
}

/// Signature Nara Orb painter (shared by `JarvisOverlay` and `NaraChatSheet`):
/// - Soft radial outer halo driven by theme primary
/// - Dark glass center core (#1B2430 -> #0A0D13) with subtle top-lens specular reflection
/// - 2 breathing aurora blobs clipped inside the glass core
/// - **Hold-Only Liquid Wave Core (`holdProgress > 0`)**: dual-crest rising liquid fill
///   with luminous meniscus highlight + breathing outer liquid halo ring (0% CPU when idle!)
/// - 3 organic multi-lobe `drawEdgeWaveRing` perimeter waves (96 steps, glow + crisp stroke)
class NaraOrbPainter extends CustomPainter {
  final double t;
  final double ampScale;
  final double holdProgress;
  final double soundLevel;
  final bool isIdle;
  final bool isAmber;
  final Color primaryColor;

  const NaraOrbPainter({
    required this.t,
    required this.ampScale,
    this.holdProgress = 0.0,
    this.soundLevel = 0.0,
    required this.isIdle,
    required this.isAmber,
    required this.primaryColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final cx = w / 2.0;
    final cy = h / 2.0;
    final s = math.min(w, h) / 128.0;
    final r = 42.0 * s;
    final hold = holdProgress.clamp(0.0, 1.0);

    final c1 = isAmber ? const Color(0xFFF59E0B) : primaryColor;
    final c2 = isAmber
        ? const Color(0xFFFBBF24)
        : Color.lerp(primaryColor, const Color(0xFF22D3EE), 0.38)!;
    final c3 = isAmber
        ? const Color(0xFFFDE68A)
        : Color.lerp(primaryColor, Colors.white, 0.58)!;

    // 1. Outer ambient radial glow (expands organically while actively holding)
    final glowOpacity = isIdle ? 0.32 : (0.92 + 0.16 * hold);
    final glowRadius = (isIdle ? 52.0 : (66.0 + 10.0 * hold)) * s;
    final glowRect = Rect.fromCircle(center: Offset(cx, cy), radius: glowRadius);
    final glowPaint = Paint()
      ..shader = RadialGradient(
        colors: [
          c1.withValues(alpha: (0.28 * glowOpacity).clamp(0.0, 0.45)),
          c2.withValues(alpha: (0.14 * glowOpacity).clamp(0.0, 0.25)),
          Colors.transparent,
        ],
        stops: const [0.0, 0.46, 0.78],
      ).createShader(glowRect);
    canvas.drawCircle(Offset(cx, cy), glowRadius, glowPaint);

    // 2. Soft dark glass center core (#1B2430 -> #0A0D13) + aurora blobs + Hold-Only Rising Liquid
    canvas.save();
    final innerR = r - 2.0 * s;
    final coreRect = Rect.fromCircle(center: Offset(cx, cy), radius: innerR);
    final corePath = Path()..addOval(coreRect);
    canvas.clipPath(corePath);

    final bgShader = RadialGradient(
      center: const Alignment(0.0, -0.26),
      radius: 1.08,
      colors: const [Color(0xFF1D2736), Color(0xFF0A0D13)],
    ).createShader(Rect.fromCircle(center: Offset(cx, cy), radius: r));
    canvas.drawCircle(Offset(cx, cy), r, Paint()..shader = bgShader);

    // Aurora blob 1
    final b1 = Offset(cx + math.cos(t * 0.7) * 12.0 * s, cy + math.sin(t * 0.9) * 10.0 * s);
    final b1Alpha = (0.36 * ampScale + 0.08).clamp(0.0, 0.85);
    canvas.drawCircle(
      b1,
      34.0 * s,
      Paint()
        ..shader = RadialGradient(
          colors: [c1.withValues(alpha: b1Alpha), c1.withValues(alpha: 0.0)],
        ).createShader(Rect.fromCircle(center: b1, radius: 34.0 * s)),
    );

    // Aurora blob 2
    final b2 = Offset(
      cx + math.cos(-t * 0.6 + 2.2) * 14.0 * s,
      cy + math.sin(-t * 0.8 + 1.1) * 10.0 * s,
    );
    final b2Alpha = (0.30 * ampScale + 0.05).clamp(0.0, 0.78);
    canvas.drawCircle(
      b2,
      30.0 * s,
      Paint()
        ..shader = RadialGradient(
          colors: [c2.withValues(alpha: b2Alpha), c2.withValues(alpha: 0.0)],
        ).createShader(Rect.fromCircle(center: b2, radius: 30.0 * s)),
    );

    // Hold-Only Internal Rising Liquid Fill (strictly 0 draw cost when hold == 0)
    if (hold > 0.001) {
      _drawInternalRisingLiquid(
        canvas,
        cx: cx,
        cy: cy,
        innerR: innerR,
        s: s,
        hold: hold,
        c1: c1,
        c2: c2,
        c3: c3,
      );
    }

    // Subtle top-crescent glass lens specular sheen
    final sheenRect = Rect.fromCenter(
      center: Offset(cx, cy - innerR * 0.56),
      width: innerR * 1.38,
      height: innerR * 0.72,
    );
    canvas.drawOval(
      sheenRect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Colors.white.withValues(alpha: isIdle ? 0.12 : 0.18),
            Colors.transparent,
          ],
        ).createShader(sheenRect),
    );
    canvas.restore();

    // 3. Breathing outer liquid halo ring (ONLY while actively holding)
    if (hold > 0.001) {
      final breath = 0.5 + 0.5 * math.sin(t * 2.4);
      _drawEdgeWaveRing(
        canvas,
        cx: cx,
        cy: cy,
        baseR: r + (7.5 + 4.5 * breath) * hold * s,
        phase: -t * 1.7,
        amp: (4.8 + 2.4 * soundLevel) * hold * s,
        lobes: 4,
        color: c2,
        alpha: (0.44 * hold * (0.72 + 0.28 * breath)).clamp(0.0, 0.55),
        lineWidth: 1.8 * s,
        blurSigma: 7.0 * s,
      );
    }

    // 4. 3 organic perimeter wave rings
    _drawEdgeWaveRing(
      canvas,
      cx: cx,
      cy: cy,
      baseR: r + 1.0 * s,
      phase: t * 1.4,
      amp: 5.2 * ampScale * s,
      lobes: 3,
      color: c1,
      alpha: isIdle ? 0.45 : 0.94,
      lineWidth: (2.3 + 0.4 * hold) * s,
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
      alpha: isIdle ? 0.30 : 0.80,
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
      alpha: isIdle ? 0.20 : 0.62,
      lineWidth: 1.4 * s,
      blurSigma: 4.5 * s,
    );
  }

  void _drawInternalRisingLiquid(
    Canvas canvas, {
    required double cx,
    required double cy,
    required double innerR,
    required double s,
    required double hold,
    required Color c1,
    required Color c2,
    required Color c3,
  }) {
    final left = cx - innerR - 2.0 * s;
    final right = cx + innerR + 2.0 * s;
    final bottom = cy + innerR + 2.0 * s;
    final span = right - left;

    // Smoothly rises from bottom edge to ~72% full (+ subtle reactive lift from voice level)
    final fillRatio = (hold * 0.72 + soundLevel * 0.14 * hold).clamp(0.0, 0.88);
    final baseY = (cy + innerR) - (innerR * 2.0) * fillRatio;
    final waveAmp = (3.4 + soundLevel * 3.8) * s * (0.45 + 0.55 * hold);
    const steps = 36;

    // Back translucent liquid wave
    final backPath = Path()..moveTo(left, bottom);
    for (int i = 0; i <= steps; i++) {
      final frac = i / steps;
      final x = left + frac * span;
      final y = baseY -
          1.6 * s +
          math.sin(frac * math.pi * 2.2 - t * 2.3 + 1.1) * (waveAmp * 0.72);
      backPath.lineTo(x, y);
    }
    backPath
      ..lineTo(right, bottom)
      ..close();

    canvas.drawPath(
      backPath,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            c2.withValues(alpha: 0.34 * hold),
            c1.withValues(alpha: 0.18 * hold),
          ],
        ).createShader(Rect.fromLTRB(left, baseY - waveAmp, right, bottom)),
    );

    // Front rich liquid wave + specular meniscus crest
    final frontPath = Path()..moveTo(left, bottom);
    final crestPath = Path();
    for (int i = 0; i <= steps; i++) {
      final frac = i / steps;
      final x = left + frac * span;
      final y = baseY +
          math.sin(frac * math.pi * 2.4 + t * 2.9) * waveAmp +
          math.cos(frac * math.pi * 3.8 - t * 1.9) * (waveAmp * 0.28);
      frontPath.lineTo(x, y);
      if (i == 0) {
        crestPath.moveTo(x, y);
      } else {
        crestPath.lineTo(x, y);
      }
    }
    frontPath
      ..lineTo(right, bottom)
      ..close();

    canvas.drawPath(
      frontPath,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            c1.withValues(alpha: 0.52 * hold),
            c2.withValues(alpha: 0.28 * hold),
          ],
        ).createShader(Rect.fromLTRB(left, baseY - waveAmp, right, bottom)),
    );

    // Crisp luminous meniscus highlight along the rising liquid crest
    canvas.drawPath(
      crestPath,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6 * s
        ..strokeCap = StrokeCap.round
        ..shader = LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: [
            c2.withValues(alpha: 0.15 * hold),
            c3.withValues(alpha: 0.85 * hold),
            Colors.white.withValues(alpha: 0.78 * hold),
            c2.withValues(alpha: 0.20 * hold),
          ],
        ).createShader(Rect.fromLTWH(left, baseY - waveAmp, span, waveAmp * 2 + 2)),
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

    final glowPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = lineWidth + 1.2
      ..color = color.withValues(alpha: alpha * 0.55)
      ..maskFilter = MaskFilter.blur(BlurStyle.normal, blurSigma);
    canvas.drawPath(path, glowPaint);

    final strokePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = lineWidth
      ..color = color.withValues(alpha: alpha);
    canvas.drawPath(path, strokePaint);
  }

  @override
  bool shouldRepaint(covariant NaraOrbPainter oldDelegate) {
    return oldDelegate.t != t ||
        oldDelegate.ampScale != ampScale ||
        oldDelegate.holdProgress != holdProgress ||
        oldDelegate.soundLevel != soundLevel ||
        oldDelegate.isIdle != isIdle ||
        oldDelegate.isAmber != isAmber ||
        oldDelegate.primaryColor != primaryColor;
  }
}
