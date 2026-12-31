import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';

import '../../core/jarvis_controller.dart';
import '../../core/ui_style_prefs.dart';
import '../../widgets/glass_dialog.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/jarvis_overlay.dart';
import '../../widgets/status_badge.dart';
import 'nara_memory_sheet.dart';

/// Opens the Unified Nara Chat Sheet modal and suppresses the global floating overlay orb/pill
/// while open so there is strictly ONE Nara orb on screen.
Future<void> showNaraChatSheet(BuildContext context, JarvisController controller) {
  controller.setChatSheetOpen(true);
  return showSpringModalSheet<void>(
    context: context,
    builder: (ctx) => NaraChatSheet(
      controller: controller,
      onClose: () => Navigator.of(ctx).pop(),
    ),
  ).whenComplete(() {
    controller.setChatSheetOpen(false);
  });
}

/// CoreDeck v0.17.0 Unified Translucent Dark Glass Nara Chat Sheet:
/// - `RepaintBoundary`-wrapped frosted dark glass chrome & static header (120fps locked;
///   ZERO `BackdropFilter` inside scrolling message bubbles).
/// - Clean header (`Nara`, real-state `USB·Xms`/`LAN·Xms` latency badge, active Provider/Model pill,
///   Mute Suara Nara toggle, `ID/EN`, Memory, Clear, `44×44` Close).
/// - Slim live activity strip directly under the header (spinner + label + Stop, zero chat spam).
/// - Smooth multi-stop Top & Bottom `ShaderMask` (`BlendMode.dstIn`) fade over the scrollable chat
///   list so messages melt seamlessly under the header and above the floating orb (ZERO hard edges).
/// - Per-bubble mini provider/model label in the bottom corner of every Nara reply bubble.
/// - Clean compact left `Thinking...` pill (Bug #5: NEVER echoes user text!) and locked assistant
///   bubbles across hold-to-talk barge-in (Bug #6).
/// - Separate centered iPhone-like translucent glass Nara Orb above the standalone bottom pill input,
///   with Hold -> Swipe Up (`↑ Kunci`) / Swipe Down (`↓ Buang`) + haptics (0% idle CPU).
/// - Strict Zero Emoji Policy (monochrome Material icons only).
class NaraChatSheet extends StatefulWidget {
  final JarvisController controller;
  final VoidCallback onClose;

  const NaraChatSheet({
    super.key,
    required this.controller,
    required this.onClose,
  });

  @override
  State<NaraChatSheet> createState() => _NaraChatSheetState();
}

class _NaraChatSheetState extends State<NaraChatSheet> with TickerProviderStateMixin {
  static const double _orbIdleSize = 74.0;
  static const double _orbHoldScale = 1.22;
  static const double _lockSwipeThresholdPx = 48.0; // Drag RIGHT = Kunci / Lock
  static const double _discardSwipeThresholdPx = -48.0; // Drag LEFT = Buang / Discard
  static const double _instantDiscardThresholdPx = -90.0;
  static const Cubic _emilEaseOut = Cubic(0.23, 1.0, 0.32, 1.0);
  static const SpringDescription _orbHoldSpring = SpringDescription(
    mass: 1.0,
    stiffness: 360.0,
    damping: 22.0,
  );
  static const SpringDescription _orbDragReturnSpring = SpringDescription(
    mass: 1.0,
    stiffness: 420.0,
    damping: 26.0,
  );

  final TextEditingController _inputCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();
  final FocusNode _inputFocus = FocusNode();

  int _lastRenderedCount = 0;
  String? _selectedReplyId;
  String? _copiedReplyId;
  Timer? _copiedResetTimer;

  // Direct Hold / Horizontal Swipe gesture state on the centered Nara Orb
  int? _orbPointerId;
  Offset _orbDownGlobal = Offset.zero;
  DateTime _orbDownTime = DateTime.fromMillisecondsSinceEpoch(0);
  double _dragDx = 0.0;
  bool _isOrbHolding = false;
  bool _crossedLockThreshold = false;
  bool _crossedDiscardThreshold = false;
  bool _trashSuckAnimating = false;
  bool _lastHoldVisual = false;
  Timer? _tapModeHoldTimer;

  // Orb wave ring animation (strictly stopped at 0% CPU/GPU when idle)
  late final AnimationController _orbAuraCtrl;
  // Hold-only internal liquid rise + drain controller (strictly 0% idle CPU)
  late final AnimationController _holdFillCtrl;
  // Spring scale-up (1.22x) strictly while holding
  late final AnimationController _orbScaleCtrl;
  // Smooth horizontal spring return controller for Hold Orb drag offset
  late final AnimationController _orbDragXCtrl;
  // Orb shrink-into-trash discard animation
  late final AnimationController _trashCtrl;

  double _phaseT = 0.4;
  Duration _lastTick = Duration.zero;

  @override
  void initState() {
    super.initState();
    _lastRenderedCount = widget.controller.messages.length;
    widget.controller.addListener(_onControllerChanged);
    _inputFocus.addListener(_onInputFocusChanged);

    _orbAuraCtrl = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 60),
    )..addListener(() {
        final now = _orbAuraCtrl.lastElapsedDuration ?? Duration.zero;
        final dtSec = ((now - _lastTick).inMicroseconds / 1e6).clamp(0.0, 0.05);
        _lastTick = now;
        final state = widget.controller.visualState;
        final radPerSec =
            (state == JarvisVisualState.listening || _isOrbHolding) ? 5.2 : 3.0;
        _phaseT += radPerSec * dtSec;
      });

    _holdFillCtrl = AnimationController(
      vsync: this,
      value: 0.0,
      duration: const Duration(milliseconds: 360),
      reverseDuration: const Duration(milliseconds: 180),
    )..addStatusListener((status) {
        if (status == AnimationStatus.dismissed) {
          _syncOrbAnimation();
        }
      });

    _orbScaleCtrl = AnimationController(
      vsync: this,
      value: 1.0,
      lowerBound: 0.80,
      upperBound: 1.36,
    );

    _orbDragXCtrl = AnimationController.unbounded(
      vsync: this,
      value: 0.0,
    );

    _trashCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 280),
    );

    _syncOrbAnimation();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        widget.controller.setChatSheetOpen(true);
        _scrollToBottom(jump: true);
      }
    });
  }

  @override
  void dispose() {
    _copiedResetTimer?.cancel();
    _tapModeHoldTimer?.cancel();
    widget.controller.removeListener(_onControllerChanged);
    _inputFocus.removeListener(_onInputFocusChanged);
    _orbAuraCtrl.dispose();
    _holdFillCtrl.dispose();
    _orbScaleCtrl.dispose();
    _orbDragXCtrl.dispose();
    _trashCtrl.dispose();
    _inputCtrl.dispose();
    _scrollCtrl.dispose();
    _inputFocus.dispose();
    scheduleMicrotask(() {
      widget.controller.setChatSheetOpen(false);
    });
    super.dispose();
  }

  void _onInputFocusChanged() {
    if (mounted) setState(() {});
  }

  void _syncHoldLiquid(bool holding) {
    if (holding == _lastHoldVisual) return;
    _lastHoldVisual = holding;
    if (mounted && MediaQuery.disableAnimationsOf(context)) {
      _holdFillCtrl.value = holding ? 1.0 : 0.0;
      _orbScaleCtrl.value = 1.0;
      return;
    }
    if (holding) {
      _holdFillCtrl.animateTo(
        1.0,
        duration: const Duration(milliseconds: 360),
        curve: const Cubic(0.22, 1.0, 0.36, 1.0),
      );
      _orbScaleCtrl.animateWith(
        SpringSimulation(_orbHoldSpring, _orbScaleCtrl.value, _orbHoldScale, 0.45),
      );
    } else {
      _holdFillCtrl.animateTo(
        0.0,
        duration: const Duration(milliseconds: 180),
        curve: _emilEaseOut,
      );
      final restScale = widget.controller.isHoldLocked ? 1.12 : 1.0;
      _orbScaleCtrl.animateTo(
        restScale,
        duration: const Duration(milliseconds: 180),
        curve: _emilEaseOut,
      );
    }
  }

  void _syncOrbAnimation() {
    final ctrl = widget.controller;
    final holding = (_isOrbHolding || ctrl.isHoldRecording) && !ctrl.isHoldLocked;
    _syncHoldLiquid(holding);

    final shouldAnimate =
        ctrl.isActive || holding || ctrl.isHoldLocked || _holdFillCtrl.value > 0.001;
    if (shouldAnimate) {
      if (!_orbAuraCtrl.isAnimating) {
        _lastTick = Duration.zero;
        _orbAuraCtrl.repeat();
      }
    } else if (_orbAuraCtrl.isAnimating) {
      _orbAuraCtrl.stop();
    }
  }

  void _onControllerChanged() {
    _syncOrbAnimation();
    final count = widget.controller.messages.length;
    if (count != _lastRenderedCount) {
      _lastRenderedCount = count;
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom());
    }
  }

  void _scrollToBottom({bool jump = false}) {
    if (!_scrollCtrl.hasClients) return;
    final target = _scrollCtrl.position.maxScrollExtent;
    if (jump) {
      _scrollCtrl.jumpTo(target);
    } else {
      _scrollCtrl.animateTo(
        target,
        duration: const Duration(milliseconds: 220),
        curve: _emilEaseOut,
      );
    }
  }

  void _submitText([String? overrideText]) {
    final raw = (overrideText ?? _inputCtrl.text).trim();
    if (raw.isEmpty) return;
    HapticFeedback.selectionClick();
    if (overrideText == null) {
      _inputCtrl.clear();
    }
    if (_selectedReplyId != null) {
      setState(() => _selectedReplyId = null);
    }
    widget.controller.sendTextCommand(raw);
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom());
  }

  String? _findPrecedingUserPrompt(List<NaraChatMessage> messages, int replyIndex) {
    for (int i = replyIndex - 1; i >= 0; i--) {
      if (messages[i].role == NaraMessageRole.user) {
        final t = messages[i].text.trim();
        if (t.isNotEmpty) return t;
      }
    }
    return null;
  }

  Future<void> _copyReply(NaraChatMessage msg) async {
    await Clipboard.setData(ClipboardData(text: msg.text));
    HapticFeedback.lightImpact();
    _copiedResetTimer?.cancel();
    if (!mounted) return;
    setState(() => _copiedReplyId = msg.id);
    _copiedResetTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) {
        setState(() {
          if (_copiedReplyId == msg.id) _copiedReplyId = null;
          if (_selectedReplyId == msg.id) _selectedReplyId = null;
        });
      }
    });
  }

  void _retryPrompt(String prompt) {
    HapticFeedback.selectionClick();
    setState(() => _selectedReplyId = null);
    widget.controller.sendTextCommand(prompt);
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom());
  }

  void _springOrbDragBackToCenter() {
    if (mounted && MediaQuery.disableAnimationsOf(context)) {
      _orbDragXCtrl.value = 0.0;
      return;
    }
    _orbDragXCtrl.animateWith(
      SpringSimulation(_orbDragReturnSpring, _orbDragXCtrl.value, 0.0, 0.0),
    );
  }

  Future<void> _triggerTrashDiscardAnimation() async {
    _tapModeHoldTimer?.cancel();
    setState(() {
      _trashSuckAnimating = true;
      _isOrbHolding = false;
      _dragDx = 0.0;
    });
    _orbDragXCtrl.value = 0.0;
    _syncOrbAnimation();
    HapticFeedback.mediumImpact();
    _trashCtrl.forward(from: 0);
    unawaited(widget.controller.cancelHoldToTalk());
    await Future<void>.delayed(const Duration(milliseconds: 260));
    if (mounted) {
      setState(() {
        _trashSuckAnimating = false;
        _crossedDiscardThreshold = false;
        _crossedLockThreshold = false;
      });
      _syncOrbAnimation();
    }
  }

  void _onOrbPointerDown(PointerDownEvent e, JarvisController ctrl) {
    if (_orbPointerId != null || _trashSuckAnimating || ctrl.isHoldLocked) return;
    if (_inputFocus.hasFocus) _inputFocus.unfocus();

    _orbPointerId = e.pointer;
    _orbDownGlobal = e.position;
    _orbDownTime = DateTime.now();
    _tapModeHoldTimer?.cancel();
    _orbDragXCtrl.stop();
    _orbDragXCtrl.value = 0.0;

    setState(() {
      _dragDx = 0.0;
      _crossedLockThreshold = false;
      _crossedDiscardThreshold = false;
    });

    if (ctrl.isHoldToTalk) {
      HapticFeedback.mediumImpact();
      setState(() => _isOrbHolding = true);
      _syncOrbAnimation();
      ctrl.startHoldToTalk(skipHaptic: true);
    } else {
      _tapModeHoldTimer = Timer(const Duration(milliseconds: 160), () {
        if (!mounted || _orbPointerId != e.pointer || ctrl.isHoldLocked) return;
        HapticFeedback.mediumImpact();
        setState(() => _isOrbHolding = true);
        _syncOrbAnimation();
        ctrl.startHoldToTalk(skipHaptic: true);
      });
    }
  }

  void _onOrbPointerMove(PointerMoveEvent e, JarvisController ctrl) {
    if (e.pointer != _orbPointerId || ctrl.isHoldLocked) return;
    if (!_isOrbHolding && !ctrl.isHoldRecording) return;

    final rawDx = e.position.dx - _orbDownGlobal.dx;
    final clampedDx = rawDx.clamp(-108.0, 108.0);
    final nowLock = clampedDx >= _lockSwipeThresholdPx;
    final nowDiscard = clampedDx <= _discardSwipeThresholdPx;

    if (nowLock && !_crossedLockThreshold) {
      HapticFeedback.lightImpact();
      _orbPointerId = null;
      _tapModeHoldTimer?.cancel();
      _springOrbDragBackToCenter();
      setState(() {
        _isOrbHolding = false;
        _dragDx = 0.0;
        _crossedLockThreshold = false;
        _crossedDiscardThreshold = false;
      });
      ctrl.lockHoldToTalk();
      _syncOrbAnimation();
      return;
    }

    if (nowDiscard && !_crossedDiscardThreshold) {
      HapticFeedback.lightImpact();
    }

    if (clampedDx <= _instantDiscardThresholdPx) {
      _orbPointerId = null;
      _triggerTrashDiscardAnimation();
      return;
    }

    _orbDragXCtrl.value = (clampedDx * 0.42).clamp(-32.0, 32.0);
    setState(() {
      _dragDx = clampedDx;
      _crossedLockThreshold = nowLock;
      _crossedDiscardThreshold = nowDiscard;
    });
  }

  void _onOrbPointerUp(PointerEvent e, JarvisController ctrl) {
    if (e.pointer != _orbPointerId) return;
    _orbPointerId = null;
    _tapModeHoldTimer?.cancel();

    if (ctrl.isHoldLocked) return;

    if (_isOrbHolding || ctrl.isHoldRecording) {
      if (_crossedDiscardThreshold) {
        _triggerTrashDiscardAnimation();
        return;
      }
      _springOrbDragBackToCenter();
      setState(() {
        _isOrbHolding = false;
        _dragDx = 0.0;
        _crossedLockThreshold = false;
        _crossedDiscardThreshold = false;
      });
      _syncOrbAnimation();
      ctrl.finishHoldToTalk();
      return;
    }

    // Quick tap in Tap-to-Toggle mode
    final elapsed = DateTime.now().difference(_orbDownTime).inMilliseconds;
    if (!ctrl.isHoldToTalk && elapsed < 300) {
      HapticFeedback.selectionClick();
      if (ctrl.visualState == JarvisVisualState.listening) {
        if (ctrl.isLiveActive) {
          ctrl.nudgeLiveTurnEnd();
        } else {
          ctrl.stopListeningNow();
        }
      } else if (ctrl.visualState != JarvisVisualState.confirming) {
        ctrl.startListening();
      }
    }
  }

  String _formatTime(DateTime dt) {
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '$hh:$mm';
  }

  @override
  Widget build(BuildContext context) {
    final overlayTheme = GlassDialogTokens.darkOverlayTheme(context);
    final cs = overlayTheme.colorScheme;
    const isDark = true;
    final mq = MediaQuery.of(context);
    final isLandscape = mq.size.width > mq.size.height;
    final useSplitLandscape = isLandscape && mq.size.width >= 560;
    final keyboardOpen = mq.viewInsets.bottom > 40;
    final sheetHeight = isLandscape ? mq.size.height * 0.94 : mq.size.height * 0.88;
    final hideOrbForTightKeyboard = isLandscape && keyboardOpen;

    return Theme(
      data: overlayTheme,
      child: PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) widget.onClose();
      },
      child: AnimatedBuilder(
        animation: Listenable.merge([widget.controller, widget.controller.connectionManager]),
        builder: (context, _) {
          final ctrl = widget.controller;
          final connStatus = ctrl.connectionManager.status;
          final online = connStatus.isOnline;
          final ms = connStatus.latencyMs;
          final latColor = ms != null ? StatusBadge.latencyColorFor(ms) : cs.primary;
          final state = ctrl.visualState;
          final liveActivity = ctrl.activeLiveActivity;
          final messages = ctrl.messages;

          final isListening = state == JarvisVisualState.listening;
          final isThinking = state == JarvisVisualState.thinking || state == JarvisVisualState.scanning;
          final isSpeaking = state == JarvisVisualState.speaking;
          final isConfirming = state == JarvisVisualState.confirming;
          final lastMsgMatchesSpoken = messages.isNotEmpty &&
              messages.last.role == NaraMessageRole.assistant &&
              messages.last.text == ctrl.responseText.trim();
          final showLiveSpeakingBubble =
              isSpeaking && (ctrl.liveOutputText.isNotEmpty || !lastMsgMatchesSpoken);
          final hasLiveBubble = isListening || isThinking || isConfirming || showLiveSpeakingBubble;

          final dotColor = switch (state) {
            JarvisVisualState.warning || JarvisVisualState.confirming => const Color(0xFFD9A773),
            JarvisVisualState.speaking || JarvisVisualState.success => const Color(0xFF7FA1C3),
            JarvisVisualState.listening || JarvisVisualState.thinking => cs.primary,
            _ => online ? cs.primary : cs.secondary,
          };

          final sheetRadius = isLandscape
              ? BorderRadius.circular(26)
              : const BorderRadius.vertical(top: Radius.circular(26));
          final innerSheetRadius = isLandscape
              ? BorderRadius.circular(21.5)
              : const BorderRadius.vertical(top: Radius.circular(21.5));

          return Padding(
            padding: EdgeInsets.only(
              left: isLandscape ? 12 : 0,
              right: isLandscape ? 12 : 0,
              top: isLandscape ? 10 : 0,
              bottom: mq.viewInsets.bottom + (isLandscape ? 10 : 0),
            ),
            child: Align(
              alignment: isLandscape ? Alignment.center : Alignment.bottomCenter,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: isLandscape ? 720 : 640,
                  maxHeight: sheetHeight,
                ),
                // Unified Double-Bezel Warm Charcoal Matte Sheet wrapped in RepaintBoundary (120fps)
                child: RepaintBoundary(
                  child: Container(
                    padding: isLandscape
                        ? const EdgeInsets.all(4.5)
                        : const EdgeInsets.fromLTRB(4.5, 4.5, 4.5, 0),
                    decoration: BoxDecoration(
                      color: GlassDialogTokens.bezelWell,
                      borderRadius: sheetRadius,
                      border: Border.all(
                        color: GlassDialogTokens.outerRim,
                        width: 1.0,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.58),
                          blurRadius: 34,
                          spreadRadius: -4,
                          offset: const Offset(0, -6),
                        ),
                      ],
                    ),
                    child: ClipRRect(
                      borderRadius: innerSheetRadius,
                      child: Material(
                        type: MaterialType.transparency,
                        child: Container(
                          decoration: BoxDecoration(
                            color: GlassDialogTokens.sheetBase,
                            gradient: const LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [
                                GlassDialogTokens.surfaceTop,
                                GlassDialogTokens.sheetBase,
                                GlassDialogTokens.surfaceBottom,
                              ],
                              stops: [0.0, 0.42, 1.0],
                            ),
                            borderRadius: innerSheetRadius,
                            border: Border.all(
                              color: const Color(0xFFFFF7EB).withValues(alpha: 0.14),
                              width: 1.0,
                            ),
                          ),
                          child: SafeArea(
                            top: false,
                            child: GestureDetector(
                              behavior: HitTestBehavior.translucent,
                              onTap: () {
                                if (_selectedReplyId != null) {
                                  setState(() => _selectedReplyId = null);
                                }
                              },
                                child: useSplitLandscape
                                    ? _buildLandscapeSplitLayout(
                                        context,
                                        ctrl: ctrl,
                                        isDark: isDark,
                                        online: online,
                                        modeLabel: connStatus.compactModeLabel,
                                        latencyMs: ms,
                                        latColor: latColor,
                                        dotColor: dotColor,
                                        messages: messages,
                                        hasLiveBubble: hasLiveBubble,
                                        isSpeaking: isSpeaking,
                                        showLiveSpeakingBubble: showLiveSpeakingBubble,
                                        lastMsgMatchesSpoken: lastMsgMatchesSpoken,
                                        liveActivity: liveActivity,
                                        hideOrbForTightKeyboard: hideOrbForTightKeyboard,
                                      )
                                    : _buildPortraitFeatheredLayout(
                                        context,
                                        ctrl: ctrl,
                                        isDark: isDark,
                                        online: online,
                                        modeLabel: connStatus.compactModeLabel,
                                        latencyMs: ms,
                                        latColor: latColor,
                                        dotColor: dotColor,
                                        messages: messages,
                                        hasLiveBubble: hasLiveBubble,
                                        isSpeaking: isSpeaking,
                                        showLiveSpeakingBubble: showLiveSpeakingBubble,
                                        lastMsgMatchesSpoken: lastMsgMatchesSpoken,
                                        liveActivity: liveActivity,
                                        hideOrbForTightKeyboard: hideOrbForTightKeyboard,
                                      ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          );
        },
      ),
      ),
    );
  }

  /// Portrait full-bleed Stack with seamless Top & Bottom feathered blur curtains
  /// (ZERO hard 1px Divider & ZERO `h <= 96` ShaderMask kill-switch so Hold Orb growth
  /// never creates a sharp cutoff line or clips bubbles).
  Widget _buildPortraitFeatheredLayout(
    BuildContext context, {
    required JarvisController ctrl,
    required bool isDark,
    required bool online,
    required String modeLabel,
    required int? latencyMs,
    required Color latColor,
    required Color dotColor,
    required List<NaraChatMessage> messages,
    required bool hasLiveBubble,
    required bool isSpeaking,
    required bool showLiveSpeakingBubble,
    required bool lastMsgMatchesSpoken,
    required ({String id, String label, bool canStop})? liveActivity,
    required bool hideOrbForTightKeyboard,
  }) {
    final topPad = (ctrl.activeProviderLabel != null ? 96.0 : 72.0) +
        (liveActivity != null ? 38.0 : 0.0);
    final bottomPad = hideOrbForTightKeyboard ? 84.0 : 252.0;

    return Stack(
      children: [
        // Full-bleed scrollable chat underneath top & bottom feathered blur curtains
        Positioned.fill(
          child: messages.isEmpty && !hasLiveBubble
              ? Padding(
                  padding: EdgeInsets.only(top: topPad, bottom: bottomPad),
                  child: _buildEmptyState(context, ctrl, isDark: isDark),
                )
              : _buildFeatheredChatList(
                  context,
                  ctrl: ctrl,
                  messages: messages,
                  hasLiveBubble: hasLiveBubble,
                  isSpeaking: isSpeaking,
                  showLiveSpeakingBubble: showLiveSpeakingBubble,
                  lastMsgMatchesSpoken: lastMsgMatchesSpoken,
                  padding: EdgeInsets.fromLTRB(16, topPad + 8, 16, bottomPad),
                ),
        ),

        // Seamless Top Feathered Blur Curtain + Static Header (NO hard Divider!)
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Stack(
                children: [
                  Positioned.fill(
                    child: IgnorePointer(
                      child: _buildSheetEdgeBlurCurtain(fromTop: true),
                    ),
                  ),
                  RepaintBoundary(
                    child: _buildHeader(
                      context,
                      ctrl: ctrl,
                      isDark: isDark,
                      online: online,
                      modeLabel: modeLabel,
                      latencyMs: latencyMs,
                      latColor: latColor,
                      dotColor: dotColor,
                      hasMessages: messages.isNotEmpty,
                    ),
                  ),
                ],
              ),
              AnimatedSize(
                duration: const Duration(milliseconds: 180),
                curve: _emilEaseOut,
                child: liveActivity == null
                    ? const SizedBox.shrink()
                    : _buildLiveActivityBar(context, ctrl, liveActivity),
              ),
            ],
          ),
        ),

        // Seamless Bottom Feathered Blur Curtain + 1-Tap Mode Pill + Orb + Input
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned.fill(
                child: IgnorePointer(
                  child: _buildSheetEdgeBlurCurtain(fromTop: false),
                ),
              ),
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (!hideOrbForTightKeyboard) ...[
                    _buildHandsFreeModeBar(context, ctrl),
                    const SizedBox(height: 6),
                    _buildCenteredFloatingOrbZone(context, ctrl, isDark: isDark),
                  ],
                  _buildStandaloneTextInput(context, ctrl, isDark: isDark),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// Landscape / Monitor Mode 2-Column Split Layout (~68% Spacious Chat Left + ~32% Orb Stage Right).
  Widget _buildLandscapeSplitLayout(
    BuildContext context, {
    required JarvisController ctrl,
    required bool isDark,
    required bool online,
    required String modeLabel,
    required int? latencyMs,
    required Color latColor,
    required Color dotColor,
    required List<NaraChatMessage> messages,
    required bool hasLiveBubble,
    required bool isSpeaking,
    required bool showLiveSpeakingBubble,
    required bool lastMsgMatchesSpoken,
    required ({String id, String label, bool canStop})? liveActivity,
    required bool hideOrbForTightKeyboard,
  }) {
    final cs = Theme.of(context).colorScheme;
    final providerLabel = ctrl.activeProviderLabel;
    final isLiveBadge = (providerLabel ?? '').toLowerCase().contains('live');
    final mutedVoice = ctrl.muteNaraVoice;

    return Row(
      key: const ValueKey('nara_chat_landscape_split'),
      children: [
        // LEFT COLUMN (~68%): Spacious full-bleed chat with top+bottom feathered blur shade
        Expanded(
          flex: 68,
          child: Stack(
            children: [
              Positioned.fill(
                child: messages.isEmpty && !hasLiveBubble
                    ? Padding(
                        padding: const EdgeInsets.fromLTRB(12, 66, 12, 62),
                        child: _buildEmptyState(context, ctrl, isDark: isDark),
                      )
                    : _buildFeatheredChatList(
                        context,
                        ctrl: ctrl,
                        messages: messages,
                        hasLiveBubble: hasLiveBubble,
                        isSpeaking: isSpeaking,
                        showLiveSpeakingBubble: showLiveSpeakingBubble,
                        lastMsgMatchesSpoken: lastMsgMatchesSpoken,
                        topFadePx: 76.0,
                        padding: EdgeInsets.fromLTRB(
                          14,
                          liveActivity != null ? 100 : 70,
                          14,
                          68,
                        ),
                      ),
              ),

              // Compact single-row floating header over feathered top blur shade (NO Divider!)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Stack(
                      children: [
                        Positioned.fill(
                          child: IgnorePointer(
                            child: _buildSheetEdgeBlurCurtain(fromTop: true),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(14, 10, 10, 8),
                          child: Row(
                            children: [
                              Container(
                                width: 8,
                                height: 8,
                                decoration: BoxDecoration(
                                  color: dotColor,
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 7),
                              const Text(
                                'Nara',
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  color: GlassDialogTokens.textPrimary,
                                ),
                              ),
                              if (online) ...[
                                const SizedBox(width: 7),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: latColor.withValues(alpha: 0.14),
                                    borderRadius: BorderRadius.circular(999),
                                    border: Border.all(color: latColor.withValues(alpha: 0.34)),
                                  ),
                                  child: Text(
                                    latencyMs != null ? '$modeLabel·${latencyMs}ms' : modeLabel,
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w600,
                                      fontFamily: 'monospace',
                                      color: latColor,
                                    ),
                                  ),
                                ),
                              ],
                              if (providerLabel != null) ...[
                                const SizedBox(width: 6),
                                Flexible(
                                  child: Container(
                                    key: const ValueKey('nara_header_provider_badge'),
                                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: isLiveBadge
                                          ? cs.primary.withValues(alpha: 0.14)
                                          : GlassDialogTokens.cardFill,
                                      borderRadius: BorderRadius.circular(999),
                                      border: Border.all(
                                        color: isLiveBadge
                                            ? cs.primary.withValues(alpha: 0.38)
                                            : GlassDialogTokens.hairline,
                                      ),
                                    ),
                                    child: Text(
                                      providerLabel,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 10,
                                        fontWeight: FontWeight.w600,
                                        color: isLiveBadge
                                            ? cs.primary
                                            : GlassDialogTokens.textPrimary,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                              const Spacer(),
                              InkWell(
                                borderRadius: BorderRadius.circular(8),
                                onTap: () {
                                  HapticFeedback.selectionClick();
                                  ctrl.toggleLocale();
                                },
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
                                  decoration: BoxDecoration(
                                    color: GlassDialogTokens.cardFill,
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(color: GlassDialogTokens.hairline),
                                  ),
                                  child: Text(
                                    ctrl.isEnglish ? 'EN' : 'ID',
                                    style: const TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w600,
                                      color: GlassDialogTokens.textPrimary,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              InkWell(
                                borderRadius: BorderRadius.circular(8),
                                onTap: () {
                                  HapticFeedback.selectionClick();
                                  ctrl.setMuteNaraVoice(!mutedVoice);
                                },
                                child: Container(
                                  padding: const EdgeInsets.all(5),
                                  decoration: BoxDecoration(
                                    color: mutedVoice
                                        ? const Color(0xFFD9A773).withValues(alpha: 0.16)
                                        : GlassDialogTokens.cardFill,
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(
                                      color: mutedVoice
                                          ? const Color(0xFFD9A773).withValues(alpha: 0.45)
                                          : GlassDialogTokens.hairline,
                                    ),
                                  ),
                                  child: Icon(
                                    mutedVoice ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                                    size: 14.5,
                                    color: mutedVoice
                                        ? const Color(0xFFD9A773)
                                        : GlassDialogTokens.textPrimary,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    if (liveActivity != null) _buildLiveActivityBar(context, ctrl, liveActivity),
                  ],
                ),
              ),

              // Floating bottom translucent text input over feathered bottom curtain
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: IgnorePointer(
                        child: _buildSheetEdgeBlurCurtain(fromTop: false),
                      ),
                    ),
                    _buildStandaloneTextInput(context, ctrl, isDark: isDark, compact: true),
                  ],
                ),
              ),
            ],
          ),
        ),

        // Soft vertical gradient hairline divider
        Container(
          width: 1,
          margin: const EdgeInsets.symmetric(vertical: 14),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Colors.transparent,
                Colors.white.withValues(alpha: 0.12),
                Colors.transparent,
              ],
            ),
          ),
        ),

        // RIGHT COLUMN (~32%): Dedicated Orb + Hands-Free/Hold 1-Tap Stage
        SizedBox(
          width: (MediaQuery.sizeOf(context).width * 0.30).clamp(180.0, 212.0),
          child: Container(
            color: Colors.white.withValues(alpha: 0.02),
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                // Top: 1-Tap Mode Toggle Pill + Close button
                Row(
                  children: [
                    Expanded(
                      child: _buildModeToggleChip(context, ctrl, compact: true),
                    ),
                    const SizedBox(width: 6),
                    InkWell(
                      borderRadius: BorderRadius.circular(999),
                      onTap: widget.onClose,
                      child: Container(
                        width: 30,
                        height: 30,
                        decoration: BoxDecoration(
                          color: GlassDialogTokens.cardFill,
                          shape: BoxShape.circle,
                          border: Border.all(color: GlassDialogTokens.hairline),
                        ),
                        child: const Icon(
                          Icons.close_rounded,
                          size: 16,
                          color: GlassDialogTokens.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),

                // Middle: Orb + Live Status + Compact dB Meter (when Hands-Free)
                if (!hideOrbForTightKeyboard)
                  Flexible(
                    child: SingleChildScrollView(
                      physics: const ClampingScrollPhysics(),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _buildCenteredFloatingOrbZone(context, ctrl, isDark: isDark),
                          Text(
                            ctrl.isHandsFreeMode
                                ? (ctrl.handsFreeQuickMuted
                                    ? 'Mic Hands-Free muted'
                                    : (ctrl.isHandsFreeActiveTurn
                                        ? 'Mendengarkan...'
                                        : 'Hands-Free siaga'))
                                : (ctrl.isHoldRecording
                                    ? 'Lepas untuk kirim'
                                    : 'Tahan orb untuk bicara'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w500,
                              color: GlassDialogTokens.textPrimary,
                            ),
                          ),
                          if (ctrl.isHandsFreeMode) ...[
                            const SizedBox(height: 3),
                            Text(
                              'Barge-in aktif · ${ctrl.liveMicDb.toStringAsFixed(0)} dB',
                              style: const TextStyle(
                                fontSize: 10,
                                color: GlassDialogTokens.textMuted,
                              ),
                            ),
                            const SizedBox(height: 6),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(999),
                              child: SizedBox(
                                width: 140,
                                height: 5,
                                child: LinearProgressIndicator(
                                  value: ctrl.handsFreeQuickMuted
                                      ? 0.0
                                      : JarvisController.dbToMeterFraction(ctrl.liveMicDb),
                                  backgroundColor: Colors.white.withValues(alpha: 0.10),
                                  valueColor: AlwaysStoppedAnimation<Color>(cs.primary),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),

                // Bottom: Mute Mic + Clear Quick Buttons
                Row(
                  children: [
                    Expanded(
                      child: InkWell(
                        borderRadius: BorderRadius.circular(11),
                        onTap: () {
                          HapticFeedback.selectionClick();
                          if (ctrl.isHandsFreeMode) {
                            ctrl.setHandsFreeQuickMuted(!ctrl.handsFreeQuickMuted);
                          } else {
                            ctrl.toggleHandsFreeQuick();
                          }
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(vertical: 7),
                          decoration: BoxDecoration(
                            color: ctrl.isHandsFreeMode && ctrl.handsFreeQuickMuted
                                ? const Color(0xFFD9A773).withValues(alpha: 0.16)
                                : GlassDialogTokens.cardFill,
                            borderRadius: BorderRadius.circular(11),
                            border: Border.all(
                              color: ctrl.isHandsFreeMode && ctrl.handsFreeQuickMuted
                                  ? const Color(0xFFD9A773).withValues(alpha: 0.45)
                                  : GlassDialogTokens.hairline,
                            ),
                          ),
                          alignment: Alignment.center,
                          child: Text(
                            ctrl.isHandsFreeMode
                                ? (ctrl.handsFreeQuickMuted ? 'Unmute' : 'Mute Mic')
                                : 'Hands-Free',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w500,
                              color: GlassDialogTokens.textPrimary,
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: InkWell(
                        borderRadius: BorderRadius.circular(11),
                        onTap: messages.isNotEmpty
                            ? () {
                                HapticFeedback.selectionClick();
                                ctrl.clearHistory();
                              }
                            : null,
                        child: Container(
                          padding: const EdgeInsets.symmetric(vertical: 7),
                          decoration: BoxDecoration(
                            color: GlassDialogTokens.cardFill,
                            borderRadius: BorderRadius.circular(11),
                            border: Border.all(color: GlassDialogTokens.hairline),
                          ),
                          alignment: Alignment.center,
                          child: Text(
                            'Clear',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w500,
                              color: messages.isNotEmpty
                                  ? GlassDialogTokens.textPrimary
                                  : GlassDialogTokens.textMuted,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  /// Smooth feathered top/bottom edge blur curtain (rich dark base + sigma 22 on top
  /// so scrolled bubbles never bleed into "Nara", "LAN", or "Gemini Live").
  Widget _buildSheetEdgeBlurCurtain({required bool fromTop}) {
    return ShaderMask(
      blendMode: BlendMode.dstIn,
      shaderCallback: (Rect bounds) => LinearGradient(
        begin: fromTop ? Alignment.topCenter : Alignment.bottomCenter,
        end: fromTop ? Alignment.bottomCenter : Alignment.topCenter,
        colors: fromTop
            ? const [
                Colors.white,
                Color(0xFAFFFFFF),
                Color(0x9EFFFFFF),
                Colors.transparent,
              ]
            : const [
                Colors.white,
                Color(0xF2FFFFFF),
                Color(0x73FFFFFF),
                Colors.transparent,
              ],
        stops: fromTop
            ? const [0.0, 0.72, 0.90, 1.0]
            : const [0.0, 0.58, 0.86, 1.0],
      ).createShader(bounds),
      child: ClipRect(
        child: UiStyleController.instance.isGlass
            ? BackdropFilter(
                filter: ImageFilter.blur(
                  sigmaX: fromTop ? 22 : 16,
                  sigmaY: fromTop ? 22 : 16,
                ),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: fromTop ? Alignment.topCenter : Alignment.bottomCenter,
                      end: fromTop ? Alignment.bottomCenter : Alignment.topCenter,
                      colors: fromTop
                          ? [
                              GlassDialogTokens.surfaceTop.withValues(alpha: 0.98),
                              GlassDialogTokens.sheetBase.withValues(alpha: 0.92),
                              GlassDialogTokens.sheetBase.withValues(alpha: 0.62),
                              GlassDialogTokens.sheetBase.withValues(alpha: 0.0),
                            ]
                          : [
                              GlassDialogTokens.surfaceBottom.withValues(alpha: 0.94),
                              GlassDialogTokens.surfaceBottom.withValues(alpha: 0.60),
                              GlassDialogTokens.surfaceBottom.withValues(alpha: 0.0),
                            ],
                      stops: fromTop
                          ? const [0.0, 0.58, 0.84, 1.0]
                          : const [0.0, 0.56, 1.0],
                    ),
                  ),
                ),
              )
            : DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: fromTop ? Alignment.topCenter : Alignment.bottomCenter,
                    end: fromTop ? Alignment.bottomCenter : Alignment.topCenter,
                    colors: fromTop
                        ? [
                            GlassDialogTokens.surfaceTop.withValues(alpha: 0.98),
                            GlassDialogTokens.sheetBase.withValues(alpha: 0.92),
                            GlassDialogTokens.sheetBase.withValues(alpha: 0.62),
                            GlassDialogTokens.sheetBase.withValues(alpha: 0.0),
                          ]
                        : [
                            GlassDialogTokens.surfaceBottom.withValues(alpha: 0.94),
                            GlassDialogTokens.surfaceBottom.withValues(alpha: 0.60),
                            GlassDialogTokens.surfaceBottom.withValues(alpha: 0.0),
                          ],
                    stops: fromTop
                        ? const [0.0, 0.58, 0.84, 1.0]
                        : const [0.0, 0.56, 1.0],
                  ),
                ),
              ),
      ),
    );
  }

  /// Always-on smooth top+bottom feathered chat list (removed `if (h <= 96)` cutoff bug!).
  Widget _buildFeatheredChatList(
    BuildContext context, {
    required JarvisController ctrl,
    required List<NaraChatMessage> messages,
    required bool hasLiveBubble,
    required bool isSpeaking,
    required bool showLiveSpeakingBubble,
    required bool lastMsgMatchesSpoken,
    required EdgeInsets padding,
    double topFadePx = 64.0,
  }) {
    return ShaderMask(
      key: const ValueKey('nara_chat_scroll_shader_mask'),
      blendMode: BlendMode.dstIn,
      shaderCallback: (Rect bounds) {
        final h = math.max(1.0, bounds.height);
        final topFade = (topFadePx / h).clamp(0.10, 0.26);
        final bottomFade = (72.0 / h).clamp(0.10, 0.26);
        return LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: const [
            Colors.transparent,
            Color(0x99FFFFFF),
            Colors.white,
            Colors.white,
            Color(0x99FFFFFF),
            Colors.transparent,
          ],
          stops: [
            0.0,
            topFade * 0.48,
            topFade,
            1.0 - bottomFade,
            1.0 - bottomFade * 0.48,
            1.0,
          ],
        ).createShader(bounds);
      },
      child: ListView.builder(
        controller: _scrollCtrl,
        physics: const BouncingScrollPhysics(
          parent: AlwaysScrollableScrollPhysics(),
        ),
        padding: padding,
        itemCount: messages.length + (hasLiveBubble ? 1 : 0),
        itemBuilder: (context, index) {
          if (index < messages.length) {
            return _buildMessageBubble(
              context,
              ctrl,
              messages,
              index,
              isSpeakingThisBubble: isSpeaking &&
                  !showLiveSpeakingBubble &&
                  index == messages.length - 1 &&
                  lastMsgMatchesSpoken,
            );
          }
          return _buildLiveTurnBubble(context, ctrl);
        },
      ),
    );
  }

  /// 1-Tap Hands-Free <-> Hold toggle chip (overflow-proof via Flexible).
  Widget _buildModeToggleChip(
    BuildContext context,
    JarvisController ctrl, {
    bool compact = false,
  }) {
    final cs = Theme.of(context).colorScheme;
    final hf = ctrl.isHandsFreeMode;
    final label = hf
        ? (compact
            ? 'Hands-Free'
            : 'Hands-Free · ${ctrl.liveMicDb.toStringAsFixed(0)} dB (Tap -> Hold)')
        : (compact ? 'Hold Mode' : 'Mode Hold · Tap -> Hands-Free');

    return InkWell(
      key: const ValueKey('nara_chat_mode_toggle_pill'),
      borderRadius: BorderRadius.circular(999),
      onTap: () => ctrl.toggleHandsFreeQuick(),
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: compact ? 9 : 11, vertical: 5),
        decoration: BoxDecoration(
          color: hf ? cs.primary.withValues(alpha: 0.15) : GlassDialogTokens.cardFill,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: hf ? cs.primary.withValues(alpha: 0.42) : GlassDialogTokens.hairline,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              hf ? Icons.hearing_rounded : Icons.touch_app_rounded,
              size: 13.5,
              color: hf ? cs.primary : GlassDialogTokens.textMuted,
            ),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: hf ? cs.primary : GlassDialogTokens.textPrimary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHandsFreeModeBar(BuildContext context, JarvisController ctrl) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Flexible(child: _buildModeToggleChip(context, ctrl)),
          if (ctrl.isHandsFreeMode) ...[
            const SizedBox(width: 6),
            Tooltip(
              message: ctrl.handsFreeQuickMuted ? 'Unmute Mic' : 'Mute Mic Cepat',
              child: InkWell(
                key: const ValueKey('nara_chat_hf_mute_btn'),
                borderRadius: BorderRadius.circular(999),
                onTap: () {
                  HapticFeedback.selectionClick();
                  ctrl.setHandsFreeQuickMuted(!ctrl.handsFreeQuickMuted);
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                  decoration: BoxDecoration(
                    color: ctrl.handsFreeQuickMuted
                        ? const Color(0xFFD9A773).withValues(alpha: 0.18)
                        : GlassDialogTokens.cardFill,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: ctrl.handsFreeQuickMuted
                          ? const Color(0xFFD9A773).withValues(alpha: 0.55)
                          : GlassDialogTokens.hairline,
                    ),
                  ),
                  child: Icon(
                    ctrl.handsFreeQuickMuted ? Icons.mic_off_rounded : Icons.mic_rounded,
                    size: 13.5,
                    color: ctrl.handsFreeQuickMuted
                        ? const Color(0xFFD9A773)
                        : GlassDialogTokens.textPrimary,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  IconData _providerIconFor(String label) {
    final lower = label.toLowerCase();
    if (lower.contains('live')) return Icons.graphic_eq_rounded;
    if (lower.contains('groq') || lower == 'local') return Icons.bolt_rounded;
    return Icons.hub_outlined;
  }

  Widget _buildHeader(
    BuildContext context, {
    required JarvisController ctrl,
    required bool isDark,
    required bool online,
    required String modeLabel,
    required int? latencyMs,
    required Color latColor,
    required Color dotColor,
    required bool hasMessages,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final mutedVoice = ctrl.muteNaraVoice;
    final providerLabel = ctrl.activeProviderLabel;
    final isLiveBadge = (providerLabel ?? '').toLowerCase().contains('live');

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 6, 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 36,
            height: 4,
            margin: const EdgeInsets.only(bottom: 10),
            decoration: BoxDecoration(
              color: isDark
                  ? Colors.white.withValues(alpha: 0.16)
                  : theme.dividerColor,
              borderRadius: BorderRadius.circular(999),
            ),
          ),
          Row(
            children: [
              // Real-state status dot + Nara title + live latency pill (strictly overflow-proof)
              Expanded(
                child: Row(
                  children: [
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: dotColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        'Nara',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                          fontSize: 15.5,
                          letterSpacing: -0.25,
                        ),
                      ),
                    ),
                    if (online) ...[
                      const SizedBox(width: 8),
                      Flexible(
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: latColor.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(color: latColor.withValues(alpha: 0.30)),
                          ),
                          child: Text(
                            latencyMs != null ? '$modeLabel·${latencyMs}ms' : modeLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              fontFamily: 'monospace',
                              fontFeatures: const [FontFeature.tabularFigures()],
                              color: latColor,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 4),

              // Mute Suara Nara quick toggle
              _HeaderIconButton(
                tooltip: mutedVoice
                    ? (ctrl.isEnglish ? 'Unmute Nara voice' : 'Aktifkan suara Nara')
                    : (ctrl.isEnglish ? 'Mute Nara voice' : 'Bisukan suara Nara'),
                icon: mutedVoice ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                color: mutedVoice ? const Color(0xFFD9A773) : cs.secondary,
                highlight: mutedVoice,
                highlightColor: const Color(0xFFD9A773),
                onPressed: () {
                  HapticFeedback.selectionClick();
                  ctrl.setMuteNaraVoice(!mutedVoice);
                },
              ),
              const SizedBox(width: 2),

              // ID/EN toggle pill
              InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () {
                  HapticFeedback.selectionClick();
                  ctrl.toggleLocale();
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                  decoration: BoxDecoration(
                    color: isDark
                        ? Colors.white.withValues(alpha: 0.06)
                        : cs.surface,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: isDark
                          ? Colors.white.withValues(alpha: 0.10)
                          : theme.dividerColor,
                    ),
                  ),
                  child: Text(
                    ctrl.isEnglish ? 'EN' : 'ID',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurface,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 2),

              // Memory shortcut
              _HeaderIconButton(
                tooltip: 'Nara Memory',
                icon: Icons.psychology_alt_outlined,
                color: cs.primary,
                onPressed: () => showNaraMemorySheet(
                  context,
                  ctrl.connectionManager,
                  jarvisController: ctrl,
                ),
              ),

              // Clear chat history
              _HeaderIconButton(
                tooltip: ctrl.isEnglish ? 'Clear chat' : 'Hapus riwayat',
                icon: Icons.delete_outline_rounded,
                color: hasMessages ? cs.secondary : cs.secondary.withValues(alpha: 0.35),
                onPressed: !hasMessages
                    ? null
                    : () {
                        HapticFeedback.selectionClick();
                        setState(() => _selectedReplyId = null);
                        ctrl.clearHistory();
                      },
              ),

              // 44x44 Close button
              SizedBox(
                width: 44,
                height: 44,
                child: IconButton(
                  tooltip: ctrl.isEnglish ? 'Close' : 'Tutup',
                  onPressed: widget.onClose,
                  icon: const Icon(Icons.close_rounded, size: 20),
                ),
              ),
            ],
          ),
          // Active Provider / Model Badge (bound to real live/REST provider state, overflow-proof)
          if (providerLabel != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(0, 2, 10, 2),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Container(
                  key: const ValueKey('nara_header_provider_badge'),
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: isLiveBadge
                        ? cs.primary.withValues(alpha: isDark ? 0.14 : 0.10)
                        : (isDark
                            ? Colors.white.withValues(alpha: 0.06)
                            : Colors.black.withValues(alpha: 0.045)),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: isLiveBadge
                          ? cs.primary.withValues(alpha: 0.36)
                          : (isDark
                              ? Colors.white.withValues(alpha: 0.11)
                              : theme.dividerColor),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _providerIconFor(providerLabel),
                        size: 11.5,
                        color: isLiveBadge ? cs.primary : cs.secondary,
                      ),
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(
                          providerLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.1,
                            color: isLiveBadge
                                ? cs.primary
                                : (isDark
                                    ? Colors.white.withValues(alpha: 0.78)
                                    : cs.onSurface.withValues(alpha: 0.78)),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildLiveActivityBar(
    BuildContext context,
    JarvisController ctrl,
    ({String id, String label, bool canStop}) activity,
  ) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;

    final barChild = Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
      decoration: BoxDecoration(
        color: GlassDialogTokens.sheetBase,
        gradient: LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: [
            Color.alphaBlend(
              cs.primary.withValues(alpha: isDark ? 0.12 : 0.10),
              GlassDialogTokens.sheetBase,
            ),
            GlassDialogTokens.sheetBase,
          ],
        ),
        border: const Border(
          top: BorderSide(
            color: GlassDialogTokens.outerRim,
            width: 0.8,
          ),
          bottom: BorderSide(
            color: GlassDialogTokens.hairline,
            width: 1,
          ),
        ),
      ),
            child: Row(
              children: [
                SizedBox(
                  width: 13,
                  height: 13,
                  child: CircularProgressIndicator(
                    strokeWidth: 1.9,
                    valueColor: AlwaysStoppedAnimation<Color>(cs.primary),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    activity.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: cs.onSurface,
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
                        color: const Color(0xFFD16969).withValues(alpha: 0.18),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: const Color(0xFFD16969).withValues(alpha: 0.52),
                        ),
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.stop_rounded, size: 13, color: Color(0xFFD16969)),
                          SizedBox(width: 4),
                          Text(
                            'Stop',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFFFCA5A5),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
    );
    return RepaintBoundary(
      key: const ValueKey('nara_chat_live_activity_bar'),
      child: UiStyleController.instance.isGlass
          ? ClipRect(
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                child: barChild,
              ),
            )
          : barChild,
    );
  }

  Widget _buildCenteredFloatingOrbZone(
    BuildContext context,
    JarvisController ctrl, {
    required bool isDark,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final state = ctrl.visualState;
    final isLocked = ctrl.isHoldLocked;
    final isHolding = (_isOrbHolding || ctrl.isHoldRecording) && !isLocked;
    final isAmber = state == JarvisVisualState.warning || state == JarvisVisualState.confirming;
    final isActive = ctrl.isActive || isHolding || isLocked || _holdFillCtrl.value > 0.001;

    final timerColor = ctrl.isRecordingNearLimit
        ? const Color(0xFFD9A773)
        : const Color(0xFF7FA1C3);

    return LayoutBuilder(
      builder: (context, constraints) {
        final availW = constraints.maxWidth.isFinite ? constraints.maxWidth : 340.0;
        final bool isTightColumn = availW < 235.0;
        final double orbSize = isTightColumn ? 62.0 : _orbIdleSize;
        final double sideGap = isTightColumn ? 6.0 : 16.0;
        final double maxVisualOffset = isTightColumn ? 18.0 : 28.0;

        return Padding(
          padding: EdgeInsets.fromLTRB(isTightColumn ? 2 : 6, 0, isTightColumn ? 2 : 6, 8),
          child: AnimatedBuilder(
            animation: Listenable.merge([_trashCtrl, _orbDragXCtrl]),
            builder: (context, _) {
              final suck = _trashSuckAnimating ? Curves.easeOutCubic.transform(_trashCtrl.value) : 0.0;
              final trashHighlighted = _crossedDiscardThreshold || _trashSuckAnimating || _dragDx < -22.0;
              final lockHighlighted = _crossedLockThreshold || _dragDx > 22.0;
              final double orbDragOffsetX = _orbDragXCtrl.value.clamp(-maxVisualOffset, maxVisualOffset);

              Widget buildHorizontalHoldCue({
                required Key key,
                required IconData icon,
                required String label,
                required bool highlighted,
                required Color activeColor,
              }) {
                final bgColor = highlighted
                    ? activeColor.withValues(alpha: 0.18)
                    : (isDark
                        ? Colors.white.withValues(alpha: 0.05)
                        : Colors.black.withValues(alpha: 0.04));
                final borderColor = highlighted
                    ? activeColor.withValues(alpha: 0.65)
                    : (isDark ? Colors.white.withValues(alpha: 0.12) : theme.dividerColor);
                final fgColor = highlighted ? activeColor : cs.secondary;

                if (isTightColumn) {
                  return Transform.scale(
                    scale: highlighted ? 1.10 : 1.0,
                    child: Container(
                      key: key,
                      width: 46,
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
                      decoration: BoxDecoration(
                        color: bgColor,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: borderColor),
                      ),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(icon, size: 15, color: fgColor),
                            const SizedBox(height: 2),
                            Text(
                              label,
                              maxLines: 1,
                              style: TextStyle(
                                fontSize: 9.5,
                                fontWeight: FontWeight.w600,
                                color: fgColor,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                }

                return Transform.scale(
                  scale: highlighted
                      ? (1.08 + (_trashSuckAnimating ? 0.12 * math.sin(suck * math.pi) : 0.0))
                      : 1.0,
                  child: AnimatedContainer(
                    key: key,
                    duration: const Duration(milliseconds: 150),
                    curve: _emilEaseOut,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: bgColor,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: borderColor),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(icon, size: 15, color: fgColor),
                        const SizedBox(width: 4),
                        Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: fgColor,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              }

              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Top compact timer pill while holding or hands-free locked
                  SizedBox(
                    height: isHolding || isLocked ? 28 : 4,
                    child: isHolding || isLocked
                        ? FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Container(
                              key: const ValueKey('nara_hold_timer_pill'),
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                              decoration: BoxDecoration(
                                color: isLocked
                                    ? const Color(0xFF7FA1C3).withValues(alpha: 0.14)
                                    : (isDark
                                        ? Colors.white.withValues(alpha: 0.06)
                                        : Colors.black.withValues(alpha: 0.04)),
                                borderRadius: BorderRadius.circular(999),
                                border: Border.all(
                                  color: isLocked
                                      ? const Color(0xFF7FA1C3).withValues(alpha: 0.50)
                                      : (isDark
                                          ? Colors.white.withValues(alpha: 0.12)
                                          : theme.dividerColor),
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    isLocked ? Icons.lock_rounded : Icons.fiber_manual_record_rounded,
                                    size: isLocked ? 13 : 9,
                                    color: isLocked ? const Color(0xFF7FA1C3) : timerColor,
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    ctrl.formattedRecordingTime,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                      fontFamily: 'monospace',
                                      fontFeatures: const [FontFeature.tabularFigures()],
                                      color: timerColor,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),

                  const SizedBox(height: 6),

                  // Horizontal Hold Row: [LEFT Discard/Buang] -- [Orb] -- [RIGHT Lock/Kunci]
                  // (or [Discard] -- [Orb] -- [Send] when locked)
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (isLocked) ...[
                        Tooltip(
                          message: ctrl.isEnglish ? 'Discard' : 'Buang',
                          child: InkWell(
                            borderRadius: BorderRadius.circular(22),
                            onTap: _triggerTrashDiscardAnimation,
                            child: Container(
                              width: isTightColumn ? 38 : 44,
                              height: isTightColumn ? 38 : 44,
                              decoration: BoxDecoration(
                                color: const Color(0xFFD16969).withValues(alpha: 0.14),
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: const Color(0xFFD16969).withValues(alpha: 0.45),
                                ),
                              ),
                              child: const Icon(
                                Icons.delete_outline_rounded,
                                size: 19,
                                color: Color(0xFFD16969),
                              ),
                            ),
                          ),
                        ),
                        SizedBox(width: isTightColumn ? 10 : 22),
                      ] else if (isHolding || _trashSuckAnimating) ...[
                        Flexible(
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: buildHorizontalHoldCue(
                              key: const ValueKey('nara_hold_discard_zone'),
                              icon: trashHighlighted
                                  ? Icons.delete_rounded
                                  : Icons.delete_outline_rounded,
                              label: ctrl.isEnglish ? 'Discard' : 'Buang',
                              highlighted: trashHighlighted,
                              activeColor: const Color(0xFFD16969),
                            ),
                          ),
                        ),
                        SizedBox(width: sideGap),
                      ],

                      // Separate Large Floating Nara Orb with Direct Hold + Liquid Wave + Horizontal Swipe
                      Listener(
                        key: const ValueKey('nara_chat_centered_orb'),
                        behavior: HitTestBehavior.opaque,
                        onPointerDown: (e) => _onOrbPointerDown(e, ctrl),
                        onPointerMove: (e) => _onOrbPointerMove(e, ctrl),
                        onPointerUp: (e) => _onOrbPointerUp(e, ctrl),
                        onPointerCancel: (e) => _onOrbPointerUp(e, ctrl),
                        child: Transform.translate(
                          offset: Offset(orbDragOffsetX - suck * 34.0, 0),
                          child: Opacity(
                            opacity: (1.0 - suck).clamp(0.0, 1.0),
                            child: AnimatedBuilder(
                              animation: _orbScaleCtrl,
                              builder: (_, child) {
                                final double effectiveScale;
                                if (_trashSuckAnimating) {
                                  effectiveScale = (1.0 - suck * 0.85).clamp(0.15, 1.0);
                                } else if (isHolding && _crossedDiscardThreshold) {
                                  effectiveScale = 0.88;
                                } else {
                                  effectiveScale = _orbScaleCtrl.value;
                                }
                                return Transform.scale(
                                  scale: effectiveScale,
                                  alignment: Alignment.center,
                                  child: child,
                                );
                              },
                              child: SizedBox(
                                width: orbSize,
                                height: orbSize,
                                child: isActive
                                    ? AnimatedBuilder(
                                        animation: Listenable.merge([
                                          _orbAuraCtrl,
                                          _holdFillCtrl,
                                        ]),
                                        builder: (_, __) => _buildOrbCanvas(
                                          t: _phaseT,
                                          state: isHolding || isLocked
                                              ? JarvisVisualState.listening
                                              : state,
                                          soundLevel: ctrl.soundLevel,
                                          holdProgress: _holdFillCtrl.value,
                                          isAmber: isAmber && !_crossedDiscardThreshold,
                                          primaryColor: _crossedDiscardThreshold
                                              ? const Color(0xFFD16969)
                                              : (isLocked ? const Color(0xFF7FA1C3) : cs.primary),
                                        ),
                                      )
                                    : _buildOrbCanvas(
                                        t: 0.4,
                                        state: JarvisVisualState.idle,
                                        soundLevel: 0.0,
                                        holdProgress: 0.0,
                                        isAmber: false,
                                        primaryColor: cs.primary,
                                      ),
                              ),
                            ),
                          ),
                        ),
                      ),

                      if (isLocked) ...[
                        SizedBox(width: isTightColumn ? 10 : 22),
                        Tooltip(
                          message: ctrl.isEnglish ? 'Send' : 'Kirim',
                          child: InkWell(
                            borderRadius: BorderRadius.circular(22),
                            onTap: () {
                              HapticFeedback.mediumImpact();
                              ctrl.finishHoldToTalk();
                            },
                            child: Container(
                              width: isTightColumn ? 38 : 44,
                              height: isTightColumn ? 38 : 44,
                              decoration: BoxDecoration(
                                color: cs.primary,
                                shape: BoxShape.circle,
                                boxShadow: [
                                  BoxShadow(
                                    color: cs.primary.withValues(alpha: 0.35),
                                    blurRadius: 12,
                                  ),
                                ],
                              ),
                              child: Icon(
                                Icons.arrow_upward_rounded,
                                size: 20,
                                color: cs.onPrimary,
                              ),
                            ),
                          ),
                        ),
                      ] else if (isHolding || _trashSuckAnimating) ...[
                        SizedBox(width: sideGap),
                        Flexible(
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: buildHorizontalHoldCue(
                              key: const ValueKey('nara_hold_lock_zone'),
                              icon: lockHighlighted
                                  ? Icons.lock_rounded
                                  : Icons.lock_open_rounded,
                              label: ctrl.isEnglish ? 'Lock' : 'Kunci',
                              highlighted: lockHighlighted,
                              activeColor: const Color(0xFF7FA1C3),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              );
            },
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
            ? (0.68 + soundLevel * 0.68 + holdProgress * 0.22).clamp(0.68, 1.50)
            : 0.60);
    final speakPulse = (state == JarvisVisualState.speaking || state == JarvisVisualState.success)
        ? 1.0 + 0.035 * math.sin(t * 2.2)
        : 1.0;

    return NaraGlassOrb(
      t: t,
      ampScale: ampScale,
      holdProgress: holdProgress,
      soundLevel: soundLevel,
      isIdle: isIdle,
      isAmber: isAmber,
      primaryColor: primaryColor,
      speakPulse: speakPulse,
    );
  }

  /// Translucent frosted pill text input (`GlassDialogTokens.fieldFill`) with inline Send button when text is typed.
  Widget _buildStandaloneTextInput(
    BuildContext context,
    JarvisController ctrl, {
    required bool isDark,
    bool compact = false,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isHolding = _isOrbHolding || ctrl.isHoldRecording;
    final hasText = _inputCtrl.text.trim().isNotEmpty;
    final bool centeredHint = !hasText && !_inputFocus.hasFocus && !compact;

    final String hint = isHolding
        ? (ctrl.isEnglish
            ? 'Listening... release to send'
            : 'Mendengarkan... lepas untuk kirim')
        : (ctrl.isEnglish
            ? 'Type a command for Nara...'
            : 'Ketik perintah buat Nara...');

    final borderIdle = isDark ? GlassDialogTokens.hairline : theme.dividerColor;

    return Padding(
      padding: compact
          ? const EdgeInsets.fromLTRB(12, 6, 12, 10)
          : const EdgeInsets.fromLTRB(16, 4, 16, 14),
      child: TextField(
        controller: _inputCtrl,
        focusNode: _inputFocus,
        enabled: !isHolding,
        textAlign: centeredHint ? TextAlign.center : TextAlign.start,
        textInputAction: TextInputAction.send,
        style: TextStyle(fontSize: compact ? 13 : 13.5, color: cs.onSurface),
        decoration: InputDecoration(
          hintText: hint,
          hintStyle: TextStyle(
            color: isHolding ? cs.primary.withValues(alpha: 0.85) : cs.secondary,
            fontSize: compact ? 12.5 : 13,
          ),
          filled: true,
          fillColor: isDark ? GlassDialogTokens.fieldFill : cs.surface,
          isDense: true,
          contentPadding: EdgeInsets.symmetric(
            horizontal: compact ? 16 : 20,
            vertical: compact ? 10 : 13,
          ),
          suffixIcon: hasText
              ? Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(999),
                    onTap: _submitText,
                    child: Container(
                      width: 30,
                      height: 30,
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      decoration: BoxDecoration(
                        color: cs.primary.withValues(alpha: 0.24),
                        shape: BoxShape.circle,
                        border: Border.all(color: cs.primary.withValues(alpha: 0.55)),
                      ),
                      child: Icon(
                        Icons.arrow_upward_rounded,
                        size: 16,
                        color: cs.primary,
                      ),
                    ),
                  ),
                )
              : null,
          suffixIconConstraints: const BoxConstraints(minWidth: 38, minHeight: 34),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(999),
            borderSide: BorderSide(color: borderIdle),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(999),
            borderSide: BorderSide(color: borderIdle),
          ),
          disabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(999),
            borderSide: BorderSide(color: cs.primary.withValues(alpha: 0.35)),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(999),
            borderSide: BorderSide(color: cs.primary.withValues(alpha: 0.85), width: 1.25),
          ),
        ),
        onChanged: (_) => setState(() {}),
        onSubmitted: (_) => _submitText(),
      ),
    );
  }

  Widget _buildEmptyState(
    BuildContext context,
    JarvisController ctrl, {
    required bool isDark,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    const quickChips = [
      ('Mute Mic', Icons.mic_off_rounded, 'mute mic'),
      ('F11', Icons.fullscreen_rounded, 'F11'),
      ('Mode Gaming', Icons.sports_esports_rounded, 'mode gaming'),
      ('Scan Layar', Icons.document_scanner_rounded, 'scan layar'),
    ];

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              ctrl.isEnglish
                  ? 'Hold Nara to speak or type below'
                  : 'Tahan Nara untuk bicara atau ketik di bawah',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.secondary,
                fontSize: 13,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                for (final chip in quickChips)
                  InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () => _submitText(chip.$3),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      decoration: BoxDecoration(
                        color: isDark
                            ? Colors.white.withValues(alpha: 0.055)
                            : cs.surface,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: isDark
                              ? Colors.white.withValues(alpha: 0.11)
                              : theme.dividerColor,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(chip.$2, size: 15, color: cs.primary),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              chip.$1,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                                color: cs.onSurface,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// Scrolling message bubble (strictly ZERO `BackdropFilter` inside scrolling list for 120fps!).
  Widget _buildMessageBubble(
    BuildContext context,
    JarvisController ctrl,
    List<NaraChatMessage> messages,
    int index, {
    bool isSpeakingThisBubble = false,
  }) {
    final msg = messages[index];
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final isUser = msg.role == NaraMessageRole.user;

    final bubbleColor = isUser
        ? (isDark ? const Color(0xFFE8EEF6) : cs.primary)
        : (isDark
            ? Color.lerp(cs.surface, const Color(0xFF1A2230), 0.36)!
                .withValues(alpha: 0.88)
            : cs.surface);
    final textColor = isUser
        ? (isDark ? const Color(0xFF0A0D12) : cs.onPrimary)
        : cs.onSurface;
    final borderColor = isUser
        ? Colors.transparent
        : (msg.isError
            ? const Color(0xFFD9A773).withValues(alpha: 0.55)
            : (isDark ? Colors.white.withValues(alpha: 0.10) : theme.dividerColor));

    final isSelected = !isUser && _selectedReplyId == msg.id;
    final isCopied = !isUser && _copiedReplyId == msg.id;
    final precedingPrompt = !isUser ? _findPrecedingUserPrompt(messages, index) : null;
    final bubbleProviderLabel = !isUser ? msg.providerBadgeLabel : null;

    final bubbleContent = Container(
      constraints: const BoxConstraints(maxWidth: 324),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: bubbleColor,
        borderRadius: BorderRadius.only(
          topLeft: Radius.circular(isUser ? 18 : 6),
          topRight: Radius.circular(isUser ? 6 : 18),
          bottomLeft: const Radius.circular(18),
          bottomRight: const Radius.circular(18),
        ),
        border: Border.all(
          color: isSelected
              ? cs.primary.withValues(alpha: 0.60)
              : (isSpeakingThisBubble ? cs.primary.withValues(alpha: 0.45) : borderColor),
          width: 1,
        ),
        boxShadow: isDark
            ? [
                BoxShadow(
                  color: Colors.black.withValues(alpha: isUser ? 0.22 : 0.26),
                  blurRadius: 10,
                  offset: const Offset(0, 3),
                ),
              ]
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!isUser && msg.actionsSummary != null && msg.actionsSummary!.isNotEmpty) ...[
            Container(
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: cs.primary.withValues(alpha: 0.13),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.bolt_rounded, size: 12, color: cs.primary),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      msg.actionsSummary!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: cs.primary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          Text(
            JarvisController.sanitizeVisibleText(msg.text).trim(),
            style: TextStyle(
              color: textColor,
              fontSize: 13.5,
              fontWeight: isUser ? FontWeight.w500 : FontWeight.w400,
              height: 1.42,
            ),
          ),
          const SizedBox(height: 5),
          if (isUser)
            Align(
              alignment: Alignment.bottomRight,
              child: Text(
                _formatTime(msg.timestamp),
                style: TextStyle(
                  fontSize: 10,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: textColor.withValues(alpha: 0.60),
                ),
              ),
            )
          else
            Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                if (isSpeakingThisBubble) ...[
                  Icon(Icons.volume_up_rounded, size: 12.5, color: cs.primary),
                  const SizedBox(width: 5),
                ],
                if (bubbleProviderLabel != null) ...[
                  Flexible(
                    child: Text(
                      bubbleProviderLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w500,
                        letterSpacing: 0.15,
                        color: cs.secondary.withValues(alpha: 0.78),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                ],
                Text(
                  _formatTime(msg.timestamp),
                  style: TextStyle(
                    fontSize: 10,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: cs.secondary.withValues(alpha: 0.85),
                  ),
                ),
              ],
            ),
        ],
      ),
    );

    if (isUser) {
      return Align(
        alignment: Alignment.centerRight,
        child: Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: bubbleContent,
        ),
      );
    }

    // Nara reply bubble (LEFT-aligned) with tap / long-press quick Copy & Retry actions
    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            GestureDetector(
              onTap: () {
                HapticFeedback.selectionClick();
                setState(() {
                  _selectedReplyId = isSelected ? null : msg.id;
                });
              },
              onLongPress: () {
                HapticFeedback.mediumImpact();
                setState(() => _selectedReplyId = msg.id);
              },
              child: bubbleContent,
            ),
            AnimatedSize(
              duration: const Duration(milliseconds: 160),
              curve: _emilEaseOut,
              child: !isSelected
                  ? const SizedBox.shrink()
                  : Padding(
                      padding: const EdgeInsets.only(top: 6, left: 2),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          _QuickReplyActionChip(
                            icon: isCopied ? Icons.check_rounded : Icons.copy_rounded,
                            label: isCopied
                                ? (ctrl.isEnglish ? 'Copied' : 'Tersalin')
                                : (ctrl.isEnglish ? 'Copy' : 'Salin'),
                            highlight: isCopied,
                            onTap: () => _copyReply(msg),
                          ),
                          if (precedingPrompt != null) ...[
                            const SizedBox(width: 6),
                            _QuickReplyActionChip(
                              icon: Icons.refresh_rounded,
                              label: ctrl.isEnglish ? 'Retry' : 'Ulangi',
                              onTap: () => _retryPrompt(precedingPrompt),
                            ),
                          ],
                        ],
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLiveTurnBubble(BuildContext context, JarvisController ctrl) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final state = ctrl.visualState;

    if (state == JarvisVisualState.confirming) {
      return Container(
        margin: const EdgeInsets.only(top: 4, bottom: 10),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: isDark
              ? Color.lerp(cs.surface, const Color(0xFF1A2230), 0.36)!.withValues(alpha: 0.90)
              : cs.surface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: const Color(0xFFD9A773).withValues(alpha: 0.55)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.warning_amber_rounded, size: 17, color: Color(0xFFD9A773)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    ctrl.responseText,
                    style: TextStyle(
                      color: cs.onSurface,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: ctrl.cancelPendingCommand,
                    child: const Text('Batal'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFFD9A773),
                      foregroundColor: Colors.black,
                    ),
                    onPressed: ctrl.confirmPendingCommand,
                    child: Text('Ya (${ctrl.confirmCountdownSec}s)'),
                  ),
                ),
              ],
            ),
          ],
        ),
      );
    }

    final isListening = state == JarvisVisualState.listening;
    final isSpeaking = state == JarvisVisualState.speaking;
    final isScanning = state == JarvisVisualState.scanning;

    // 1. Clean compact left Thinking/Scanning pill (Bug #5: NEVER echoes user transcript!)
    if (!isListening && !isSpeaking) {
      final thinkingLabel = isScanning && ctrl.scanningAppName.isNotEmpty
          ? (ctrl.isEnglish
              ? 'Scanning ${ctrl.scanningAppName}...'
              : 'Memindai ${ctrl.scanningAppName}...')
          : (ctrl.isEnglish ? 'Thinking...' : 'Memproses...');

      return Align(
        alignment: Alignment.centerLeft,
        child: Container(
          key: const ValueKey('nara_thinking_pill'),
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          decoration: BoxDecoration(
            color: isDark
                ? Color.lerp(cs.surface, const Color(0xFF1A2230), 0.36)!.withValues(alpha: 0.88)
                : cs.surface,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: isDark ? Colors.white.withValues(alpha: 0.12) : theme.dividerColor,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 13,
                height: 13,
                child: CircularProgressIndicator(
                  strokeWidth: 1.8,
                  color: cs.primary,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                thinkingLabel,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: cs.secondary,
                ),
              ),
            ],
          ),
        ),
      );
    }

    // 2. Right-aligned live user speech bubble while actively listening
    if (isListening) {
      final userLiveText = ctrl.liveTranscript.isEmpty
          ? (ctrl.isEnglish ? 'Listening...' : 'Mendengarkan...')
          : ctrl.liveTranscript;

      return Align(
        alignment: Alignment.centerRight,
        child: Container(
          key: const ValueKey('nara_listening_bubble'),
          margin: const EdgeInsets.only(bottom: 10),
          constraints: const BoxConstraints(maxWidth: 324),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: cs.primary.withValues(alpha: 0.14),
            borderRadius: const BorderRadius.only(
              topLeft: Radius.circular(18),
              topRight: Radius.circular(6),
              bottomLeft: Radius.circular(18),
              bottomRight: Radius.circular(18),
            ),
            border: Border.all(color: cs.primary.withValues(alpha: 0.42)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.graphic_eq_rounded, size: 15, color: cs.primary),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  userLiveText,
                  style: TextStyle(fontSize: 13, color: cs.onSurface, height: 1.38),
                ),
              ),
            ],
          ),
        ),
      );
    }

    // 3. Left-aligned streaming live Nara reply bubble (locked permanently into history on barge-in!)
    final liveReplyText = JarvisController.sanitizeVisibleText(ctrl.liveOutputText).trim().isNotEmpty
        ? JarvisController.sanitizeVisibleText(ctrl.liveOutputText).trim()
        : (ctrl.isEnglish ? 'Speaking...' : 'Berbicara...');
    final liveProviderLabel = ctrl.activeProviderLabel ?? 'Gemini Live';

    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        key: const ValueKey('nara_speaking_live_bubble'),
        margin: const EdgeInsets.only(bottom: 10),
        constraints: const BoxConstraints(maxWidth: 324),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: isDark
              ? Color.lerp(cs.surface, const Color(0xFF1A2230), 0.36)!.withValues(alpha: 0.88)
              : cs.surface,
          borderRadius: const BorderRadius.only(
            topLeft: Radius.circular(6),
            topRight: Radius.circular(18),
            bottomLeft: Radius.circular(18),
            bottomRight: Radius.circular(18),
          ),
          border: Border.all(color: cs.primary.withValues(alpha: 0.42)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Icon(Icons.volume_up_rounded, size: 15, color: cs.primary),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    liveReplyText,
                    style: TextStyle(fontSize: 13.5, color: cs.onSurface, height: 1.42),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 5),
            Text(
              liveProviderLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 9.5,
                fontWeight: FontWeight.w500,
                letterSpacing: 0.15,
                color: cs.secondary.withValues(alpha: 0.78),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HeaderIconButton extends StatelessWidget {
  final String tooltip;
  final IconData icon;
  final Color color;
  final bool highlight;
  final Color? highlightColor;
  final VoidCallback? onPressed;

  const _HeaderIconButton({
    required this.tooltip,
    required this.icon,
    required this.color,
    this.highlight = false,
    this.highlightColor,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final activeColor = highlightColor ?? Theme.of(context).colorScheme.primary;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onPressed,
        child: Container(
          width: 34,
          height: 34,
          decoration: highlight
              ? BoxDecoration(
                  color: activeColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: activeColor.withValues(alpha: 0.42)),
                )
              : null,
          child: Icon(icon, size: 18, color: color),
        ),
      ),
    );
  }
}

class _QuickReplyActionChip extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool highlight;

  const _QuickReplyActionChip({
    required this.icon,
    required this.label,
    required this.onTap,
    this.highlight = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final fg = highlight ? cs.primary : cs.secondary;

    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: highlight
              ? cs.primary.withValues(alpha: 0.13)
              : (isDark ? Colors.white.withValues(alpha: 0.06) : cs.surface),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: highlight
                ? cs.primary.withValues(alpha: 0.45)
                : (isDark ? Colors.white.withValues(alpha: 0.11) : theme.dividerColor),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: fg),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: fg,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
