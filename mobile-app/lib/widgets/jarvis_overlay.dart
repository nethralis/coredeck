import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/auto_hide_tab_prefs.dart';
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
  static const double _orbCanvasSize = 104.0; // Base canvas size (scales 0.56 idle -> 1.0 listening -> 0.92 speaking)
  static const double _idleVisualSize = 54.0;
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

  // Unified pointer state machine for Hold-to-Talk vs Drag vs Tap (zero gesture conflict!)
  int? _orbPointerId;
  Offset _orbDownGlobal = Offset.zero;
  Offset _orbLastGlobal = Offset.zero;
  bool _orbHoldStarted = false;
  bool _orbLongPressChatFired = false;
  bool _orbWasHiddenOnDown = false;
  bool _orbWasActiveOnDown = false;
  Timer? _orbHoldTimer;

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
    _orbHoldTimer?.cancel();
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
                : themePrimary);

        // Center active orb horizontally within video display rect (or screen)
        final videoRect = ctrl.activeVideoBounds.value;
        final activeCenterX = (videoRect != null && videoRect.width > _orbCanvasSize)
            ? videoRect.center.dx
            : viewport.width / 2.0;
        final activeBottomEdge = (videoRect != null && videoRect.height > _orbCanvasSize)
            ? math.min(videoRect.bottom - 10.0, viewport.height - safePad.bottom - 10.0)
            : viewport.height - safePad.bottom - (isLandscape ? 14.0 : 80.0);

        final activeSize = state == JarvisVisualState.listening ? _orbCanvasSize : _orbCanvasSize * 0.90;
        final activeLeft = (activeCenterX - activeSize / 2.0)
            .clamp(safePad.left + 8.0, viewport.width - activeSize - safePad.right - 8.0);
        final activeTop = (activeBottomEdge - activeSize)
            .clamp(safePad.top + 56.0, viewport.height - activeSize - 8.0);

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
                final idlePos = dragPos ?? _savedIdleOffset(bounds);
                final clampedIdle = Offset(
                  idlePos.dx.clamp(bounds.left, bounds.right),
                  idlePos.dy.clamp(bounds.top, bounds.bottom),
                );

                final bool hiddenToEdgeStrip = !isActive && _idleDimmed && !_isDragging;
                final bool snappedLeft = ctrl.normX < 0.5;
                double hiddenStripLeft = snappedLeft
                    ? bounds.left
                    : (bounds.right + _idleVisualSize - hiddenTabW);
                // Strictly lock Nara edge tab INSIDE the 16:9 video frame (NEVER spill into black bars!)
                if (videoRect != null && videoRect.width > hiddenTabW + 8) {
                  hiddenStripLeft = hiddenStripLeft.clamp(
                    videoRect.left,
                    (videoRect.right - hiddenTabW).clamp(videoRect.left, viewport.width),
                  );
                }
                final double hiddenStripTop = (clampedIdle.dy + (_idleVisualSize - hiddenTabH) / 2.0)
                    .clamp(bounds.top, (bounds.bottom + _idleVisualSize - hiddenTabH).clamp(bounds.top, viewport.height));

                final double targetLeft = isActive
                    ? activeLeft
                    : (hiddenToEdgeStrip ? hiddenStripLeft : clampedIdle.dx);
                final double targetTop = isActive
                    ? activeTop
                    : (hiddenToEdgeStrip ? hiddenStripTop : clampedIdle.dy);
                final double targetWidth = isActive
                    ? activeSize
                    : (hiddenToEdgeStrip ? hiddenTabW : _idleVisualSize);
                final double targetHeight = isActive
                    ? activeSize
                    : (hiddenToEdgeStrip ? hiddenTabH : _idleVisualSize);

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

                return Stack(
                  fit: StackFit.expand,
                  children: [
                    // Sleek floating response, live transcript & confirmation pill above the Nara Orb
                    if (isActive)
                      Positioned(
                        left: safePad.left + 14,
                        right: safePad.right + 14,
                        bottom: viewport.height - targetTop + 8,
                        child: Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 380),
                            child: Material(
                              color: Colors.transparent,
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 200),
                                curve: Curves.easeOutCubic,
                                padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
                                decoration: BoxDecoration(
                                  color: const Color(0xF414161B),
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
                                        // Chat button (generous 40x44 hitbox)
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
                                        // Close button: strictly >= 44x44 dp hitbox for effortless 1-tap dismiss!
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
                                                    fontWeight: FontWeight.w700,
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
                        ),
                      ),

                    // Exact Preview-Matched Nara Floating Orb (Auto-Hides to Customizable Flush Edge Tab!)
                    AnimatedPositioned(
                      duration: _isDragging
                          ? Duration.zero
                          : const Duration(milliseconds: 240),
                      curve: Curves.easeOutCubic,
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
                                // Instant 0ms Hold-to-Talk when bottom-center orb is already open!
                                _orbHoldStarted = true;
                                ctrl.startHoldToTalk();
                              }
                              return;
                            }

                            // Idle orb or collapsed edge tab:
                            if (ctrl.isHoldToTalk) {
                              _orbHoldTimer = Timer(const Duration(milliseconds: 145), () {
                                if (!mounted || _orbPointerId != e.pointer || _isDragging) return;
                                _orbHoldStarted = true;
                                _idleDimTimer?.cancel();
                                if (_idleDimmed) setState(() => _idleDimmed = false);
                                ctrl.startHoldToTalk();
                              });
                            } else {
                              // Tap-to-Toggle mode: long press opens Nara Chat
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
                                (prev.dx + delta.dx).clamp(bounds.left, bounds.right),
                                (prev.dy + delta.dy).clamp(bounds.top, bounds.bottom),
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
                              _snapToEdge(cur, bounds);
                              return;
                            }

                            // Clean quick tap:
                            _armIdleDimTimer();
                            if (!_orbWasActiveOnDown) {
                              if (_orbWasHiddenOnDown) {
                                // Wake flat edge tab back to visible orb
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
                              _snapToEdge(cur, bounds);
                            }
                          },
                          child: hiddenToEdgeStrip
                              ? AnimatedOpacity(
                                  duration: const Duration(milliseconds: 260),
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
                              : AnimatedScale(
                                  scale: _isDragging ? 1.12 : (ctrl.isHoldRecording ? 1.06 : 1.0),
                                  duration: const Duration(milliseconds: 180),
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
                                                  primaryColor: themePrimary,
                                                ),
                                              )
                                            : _buildOrbCanvas(
                                                t: 0.4,
                                                state: JarvisVisualState.idle,
                                                soundLevel: 0.0,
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
    required Color primaryColor,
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
          primaryColor: primaryColor,
        ),
      ),
    );
  }
}

/// 1:1 Flutter translation of `nara_orb_preview.html`:
/// - Soft radial outer halo driven by theme primary (#10B981 on Dark)
/// - Dark glass center core (#1B2430 -> #0C0F14)
/// - 2 breathing aurora blobs clipped inside the glass core
/// - 3 organic multi-lobe `drawEdgeWaveRing` perimeter waves (96 steps, glow + crisp stroke)
class _NaraPreviewOrbPainter extends CustomPainter {
  final double t;
  final double ampScale;
  final bool isIdle;
  final bool isAmber;
  final Color primaryColor;

  const _NaraPreviewOrbPainter({
    required this.t,
    required this.ampScale,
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
    final s = math.min(w, h) / 128.0; // Exact 128px preview coordinate scale
    final r = 42.0 * s;

    final c1 = isAmber ? const Color(0xFFF59E0B) : primaryColor;
    final c2 = isAmber ? const Color(0xFFFBBF24) : Color.lerp(primaryColor, const Color(0xFF22D3EE), 0.35)!;
    final c3 = isAmber ? const Color(0xFFFDE68A) : Color.lerp(primaryColor, Colors.white, 0.55)!;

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
