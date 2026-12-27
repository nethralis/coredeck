import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/jarvis_controller.dart';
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

/// Unified Dark Glass Nara Chat Sheet:
/// - Clean header (`Nara`, mini `USB·Xms`/`LAN·Xms` badge, `ID/EN`, Memory, Clear, `44×44` Close).
/// - Slim live activity bar right under header (spinner + label + Stop, zero chat spam).
/// - Message list lifted above the floating orb (User RIGHT, Nara LEFT) with quick Copy & Retry
///   actions on tap/long-press of any Nara reply bubble.
/// - Separate Large Floating Nara Orb centered above the text input (NOT inside input container,
///   NO floating text pill overlay) with direct Hold gesture:
///   • Hold -> scales up smoothly with live audio wave rings
///   • Swipe UP (`↑ Kunci`) -> locks hands-free recording with glowing lock + Stop/Send controls
///   • Swipe DOWN (`↓ Buang`) -> shrinks into animated trash bin below and discards cleanly
/// - Standalone clean rounded pill text input at the very bottom (NO left/right icons inside pill).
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
  static const double _orbIdleSize = 72.0;
  static const double _lockSwipeThresholdPx = -52.0;
  static const double _discardSwipeThresholdPx = 52.0;
  static const double _instantDiscardThresholdPx = 92.0;

  final TextEditingController _inputCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();
  final FocusNode _inputFocus = FocusNode();

  int _lastRenderedCount = 0;
  String? _selectedReplyId;
  String? _copiedReplyId;
  Timer? _copiedResetTimer;

  // Direct Hold / Vertical Swipe gesture state on the centered Nara Orb
  int? _orbPointerId;
  Offset _orbDownGlobal = Offset.zero;
  DateTime _orbDownTime = DateTime.fromMillisecondsSinceEpoch(0);
  double _dragDy = 0.0;
  bool _isOrbHolding = false;
  bool _crossedLockThreshold = false;
  bool _crossedDiscardThreshold = false;
  bool _trashSuckAnimating = false;
  Timer? _tapModeHoldTimer;

  // Orb wave ring animation (0% CPU/GPU when idle)
  late final AnimationController _orbAuraCtrl;
  double _phaseT = 0.4;
  Duration _lastTick = Duration.zero;

  // Orb shrink-into-trash discard animation
  late final AnimationController _trashCtrl;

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

    _trashCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 300),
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

  void _syncOrbAnimation() {
    final ctrl = widget.controller;
    final shouldAnimate = ctrl.isActive || ctrl.isHoldRecording || _isOrbHolding;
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
        curve: const Cubic(0.23, 1.0, 0.32, 1.0),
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

  Future<void> _triggerTrashDiscardAnimation() async {
    _tapModeHoldTimer?.cancel();
    setState(() {
      _trashSuckAnimating = true;
      _isOrbHolding = false;
      _dragDy = 0.0;
    });
    HapticFeedback.mediumImpact();
    _trashCtrl.forward(from: 0);
    await widget.controller.cancelHoldToTalk();
    await Future<void>.delayed(const Duration(milliseconds: 280));
    if (mounted) {
      setState(() {
        _trashSuckAnimating = false;
        _crossedDiscardThreshold = false;
        _crossedLockThreshold = false;
      });
    }
  }

  void _onOrbPointerDown(PointerDownEvent e, JarvisController ctrl) {
    if (_orbPointerId != null || _trashSuckAnimating || ctrl.isHoldLocked) return;
    if (_inputFocus.hasFocus) _inputFocus.unfocus();

    _orbPointerId = e.pointer;
    _orbDownGlobal = e.position;
    _orbDownTime = DateTime.now();
    _tapModeHoldTimer?.cancel();

    setState(() {
      _dragDy = 0.0;
      _crossedLockThreshold = false;
      _crossedDiscardThreshold = false;
    });

    if (ctrl.isHoldToTalk) {
      // Instant 0ms Hold-to-Talk
      HapticFeedback.mediumImpact();
      setState(() => _isOrbHolding = true);
      _syncOrbAnimation();
      ctrl.startHoldToTalk(skipHaptic: true);
    } else {
      // Tap-to-Toggle mode: holding >=160ms also engages direct hold + swipe-up/down gestures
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

    final rawDy = e.position.dy - _orbDownGlobal.dy;
    final clampedDy = rawDy.clamp(-100.0, 108.0);
    final nowLock = clampedDy <= _lockSwipeThresholdPx;
    final nowDiscard = clampedDy >= _discardSwipeThresholdPx;

    if (nowLock && !_crossedLockThreshold) {
      HapticFeedback.heavyImpact();
      _orbPointerId = null;
      _tapModeHoldTimer?.cancel();
      setState(() {
        _isOrbHolding = false;
        _dragDy = 0.0;
        _crossedLockThreshold = false;
        _crossedDiscardThreshold = false;
      });
      ctrl.lockHoldToTalk();
      return;
    }

    if (nowDiscard && !_crossedDiscardThreshold) {
      HapticFeedback.mediumImpact();
    }

    if (clampedDy >= _instantDiscardThresholdPx) {
      _orbPointerId = null;
      _triggerTrashDiscardAnimation();
      return;
    }

    setState(() {
      _dragDy = clampedDy;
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
      setState(() {
        _isOrbHolding = false;
        _dragDy = 0.0;
        _crossedLockThreshold = false;
        _crossedDiscardThreshold = false;
      });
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
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final mq = MediaQuery.of(context);
    final isLandscape = mq.size.width > mq.size.height;
    final keyboardOpen = mq.viewInsets.bottom > 40;
    final sheetHeight = isLandscape ? mq.size.height * 0.94 : mq.size.height * 0.88;
    // Hide the floating orb zone only when tight landscape keyboard leaves minimal vertical room
    final hideOrbForTightKeyboard = isLandscape && keyboardOpen;

    return PopScope(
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
          final isThinking = state == JarvisVisualState.thinking;
          final isSpeaking = state == JarvisVisualState.speaking;
          final isConfirming = state == JarvisVisualState.confirming;
          final hasLiveBubble = isListening || isThinking || isSpeaking || isConfirming;

          final dotColor = switch (state) {
            JarvisVisualState.warning || JarvisVisualState.confirming => const Color(0xFFF59E0B),
            JarvisVisualState.speaking || JarvisVisualState.success => const Color(0xFF22D3EE),
            JarvisVisualState.listening || JarvisVisualState.thinking => cs.primary,
            _ => online ? cs.primary : cs.secondary,
          };

          return Padding(
            padding: EdgeInsets.only(bottom: mq.viewInsets.bottom),
            child: Align(
              alignment: Alignment.bottomCenter,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 640,
                  maxHeight: sheetHeight,
                ),
                child: GlassSurface(
                  enableBlur: true,
                  borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
                  child: SafeArea(
                    top: false,
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onTap: () {
                        if (_selectedReplyId != null) {
                          setState(() => _selectedReplyId = null);
                        }
                      },
                      child: Column(
                        children: [
                          // 1. Clean Header (drag handle + status dot + Nara + USB/LAN latency + ID/EN + Memory + Clear + 44x44 Close)
                          _buildHeader(
                            context,
                            ctrl: ctrl,
                            online: online,
                            modeLabel: connStatus.compactModeLabel,
                            latencyMs: ms,
                            latColor: latColor,
                            dotColor: dotColor,
                            hasMessages: messages.isNotEmpty,
                          ),
                          Divider(height: 1, thickness: 1, color: theme.dividerColor),

                          // 2. Slim Live Activity Bar right under the Nara header (ONLY when activeLiveActivity != null)
                          AnimatedSize(
                            duration: const Duration(milliseconds: 180),
                            curve: const Cubic(0.23, 1.0, 0.32, 1.0),
                            child: liveActivity == null
                                ? const SizedBox.shrink()
                                : _buildLiveActivityBar(context, ctrl, liveActivity),
                          ),

                          // 3. Message List lifted safely above the separate floating Nara Orb
                          Expanded(
                            child: messages.isEmpty && !hasLiveBubble
                                ? _buildEmptyState(context, ctrl)
                                : ListView.builder(
                                    controller: _scrollCtrl,
                                    padding: const EdgeInsets.fromLTRB(14, 14, 14, 10),
                                    itemCount: messages.length + (hasLiveBubble ? 1 : 0),
                                    itemBuilder: (context, index) {
                                      if (index < messages.length) {
                                        return _buildMessageBubble(
                                          context,
                                          ctrl,
                                          messages,
                                          index,
                                        );
                                      }
                                      return _buildLiveTurnBubble(context, ctrl);
                                    },
                                  ),
                          ),

                          // 4. Separate Large Floating Nara Orb centered above the text input
                          if (!hideOrbForTightKeyboard)
                            _buildCenteredFloatingOrbZone(context, ctrl, isDark: isDark),

                          // 5. Standalone Clean Text Input at the very bottom (NO left/right icons inside pill)
                          _buildStandaloneTextInput(context, ctrl, isDark: isDark),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildHeader(
    BuildContext context, {
    required JarvisController ctrl,
    required bool online,
    required String modeLabel,
    required int? latencyMs,
    required Color latColor,
    required Color dotColor,
    required bool hasMessages,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 6, 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 36,
            height: 4,
            margin: const EdgeInsets.only(bottom: 8),
            decoration: BoxDecoration(
              color: theme.dividerColor,
              borderRadius: BorderRadius.circular(999),
            ),
          ),
          Row(
            children: [
              // Status dot + Nara + mini latency badge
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
                    fontSize: 15,
                    letterSpacing: -0.2,
                  ),
                ),
              ),
              if (online) ...[
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: latColor.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: latColor.withValues(alpha: 0.32)),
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
              ],
              const Spacer(),

              // ID/EN toggle pill
              InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () {
                  HapticFeedback.selectionClick();
                  ctrl.toggleLocale();
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: cs.surface,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: theme.dividerColor),
                  ),
                  child: Text(
                    ctrl.isEnglish ? 'EN' : 'ID',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurface,
                    ),
                  ),
                ),
              ),

              // Memory shortcut
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: 'Nara Memory',
                onPressed: () => showNaraMemorySheet(
                  context,
                  ctrl.connectionManager,
                  jarvisController: ctrl,
                ),
                icon: Icon(Icons.psychology_alt_outlined, size: 19, color: cs.primary),
              ),

              // Clear chat history
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: ctrl.isEnglish ? 'Clear chat' : 'Hapus riwayat',
                onPressed: !hasMessages
                    ? null
                    : () {
                        HapticFeedback.selectionClick();
                        setState(() => _selectedReplyId = null);
                        ctrl.clearHistory();
                      },
                icon: const Icon(Icons.delete_outline_rounded, size: 18),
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

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 7, 12, 7),
      decoration: BoxDecoration(
        color: cs.primary.withValues(alpha: 0.10),
        border: Border(bottom: BorderSide(color: theme.dividerColor, width: 1)),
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
                  color: const Color(0xFFEF4444).withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: const Color(0xFFEF4444).withValues(alpha: 0.55),
                  ),
                ),
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.stop_rounded, size: 13, color: Color(0xFFF87171)),
                    SizedBox(width: 3),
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
    final isActive = ctrl.isActive || isHolding || isLocked;

    final timerColor = ctrl.isRecordingNearLimit
        ? const Color(0xFFF59E0B)
        : const Color(0xFF22D3EE);

    // Smooth vertical drag damping (friction at boundaries)
    final double orbDragOffsetY = isHolding ? (_dragDy * 0.42).clamp(-26.0, 28.0) : 0.0;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: AnimatedBuilder(
        animation: _trashCtrl,
        builder: (context, _) {
          final suck = _trashSuckAnimating ? Curves.easeOutCubic.transform(_trashCtrl.value) : 0.0;
          final trashHighlighted = _crossedDiscardThreshold || _trashSuckAnimating;
          final lockHighlighted = _crossedLockThreshold || _dragDy < -24.0;

          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Top cue row: Swipe UP to Lock (while holding) OR Live Timer (when locked)
              SizedBox(
                height: isHolding || isLocked ? 28 : 4,
                child: isHolding
                    ? AnimatedOpacity(
                        duration: const Duration(milliseconds: 160),
                        opacity: 1.0,
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 150),
                          curve: const Cubic(0.23, 1.0, 0.32, 1.0),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          decoration: BoxDecoration(
                            color: lockHighlighted
                                ? const Color(0xFF22D3EE).withValues(alpha: 0.18)
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: lockHighlighted
                                  ? const Color(0xFF22D3EE).withValues(alpha: 0.65)
                                  : theme.dividerColor.withValues(alpha: 0.7),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                lockHighlighted ? Icons.lock_rounded : Icons.keyboard_arrow_up_rounded,
                                size: 14,
                                color: lockHighlighted ? const Color(0xFF22D3EE) : cs.secondary,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                ctrl.isEnglish ? '↑ Lock' : '↑ Kunci',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: lockHighlighted ? const Color(0xFF22D3EE) : cs.secondary,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                ctrl.formattedRecordingTime,
                                style: TextStyle(
                                  fontSize: 11,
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
                    : (isLocked
                        ? Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                            decoration: BoxDecoration(
                              color: const Color(0xFF22D3EE).withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(
                                color: const Color(0xFF22D3EE).withValues(alpha: 0.55),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.lock_rounded, size: 13, color: Color(0xFF22D3EE)),
                                const SizedBox(width: 5),
                                Text(
                                  ctrl.formattedRecordingTime,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w700,
                                    fontFamily: 'monospace',
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                    color: timerColor,
                                  ),
                                ),
                              ],
                            ),
                          )
                        : const SizedBox.shrink()),
              ),

              const SizedBox(height: 6),

              // Center Floating Nara Orb (flanked by Discard / Send ONLY when hands-free locked)
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (isLocked) ...[
                    // Discard button (44x44)
                    Tooltip(
                      message: ctrl.isEnglish ? 'Discard' : 'Buang',
                      child: InkWell(
                        borderRadius: BorderRadius.circular(22),
                        onTap: _triggerTrashDiscardAnimation,
                        child: Container(
                          width: 44,
                          height: 44,
                          decoration: BoxDecoration(
                            color: const Color(0xFFEF4444).withValues(alpha: 0.14),
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: const Color(0xFFEF4444).withValues(alpha: 0.45),
                            ),
                          ),
                          child: const Icon(
                            Icons.delete_outline_rounded,
                            size: 20,
                            color: Color(0xFFF87171),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 22),
                  ],

                  // Separate Large Floating Nara Orb with Direct Hold + Vertical Swipe Gestures
                  Listener(
                    key: const ValueKey('nara_chat_centered_orb'),
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: (e) => _onOrbPointerDown(e, ctrl),
                    onPointerMove: (e) => _onOrbPointerMove(e, ctrl),
                    onPointerUp: (e) => _onOrbPointerUp(e, ctrl),
                    onPointerCancel: (e) => _onOrbPointerUp(e, ctrl),
                    child: Transform.translate(
                      offset: Offset(0, orbDragOffsetY + suck * 34.0),
                      child: Opacity(
                        opacity: (1.0 - suck).clamp(0.0, 1.0),
                        child: AnimatedScale(
                          scale: _trashSuckAnimating
                              ? (1.0 - suck * 0.85).clamp(0.15, 1.0)
                              : (isHolding
                                  ? (_crossedDiscardThreshold ? 0.88 : 1.24)
                                  : (isLocked ? 1.16 : 1.0)),
                          duration: _trashSuckAnimating
                              ? Duration.zero
                              : const Duration(milliseconds: 180),
                          curve: const Cubic(0.23, 1.0, 0.32, 1.0),
                          child: SizedBox(
                            width: _orbIdleSize,
                            height: _orbIdleSize,
                            child: isActive
                                ? AnimatedBuilder(
                                    animation: _orbAuraCtrl,
                                    builder: (_, __) => _buildOrbCanvas(
                                      t: _phaseT,
                                      state: isHolding || isLocked
                                          ? JarvisVisualState.listening
                                          : state,
                                      soundLevel: ctrl.soundLevel,
                                      isAmber: isAmber || _crossedDiscardThreshold,
                                      primaryColor: _crossedDiscardThreshold
                                          ? const Color(0xFFEF4444)
                                          : (isLocked ? const Color(0xFF22D3EE) : cs.primary),
                                    ),
                                  )
                                : _buildOrbCanvas(
                                    t: 0.4,
                                    state: JarvisVisualState.idle,
                                    soundLevel: 0.0,
                                    isAmber: false,
                                    primaryColor: cs.primary,
                                  ),
                          ),
                        ),
                      ),
                    ),
                  ),

                  if (isLocked) ...[
                    const SizedBox(width: 22),
                    // Stop / Send locked recording button (44x44)
                    Tooltip(
                      message: ctrl.isEnglish ? 'Send' : 'Kirim',
                      child: InkWell(
                        borderRadius: BorderRadius.circular(22),
                        onTap: () {
                          HapticFeedback.mediumImpact();
                          ctrl.finishHoldToTalk();
                        },
                        child: Container(
                          width: 44,
                          height: 44,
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
                            size: 21,
                            color: cs.onPrimary,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),

              // Bottom cue row: Swipe DOWN (`↓ Buang`) + animated trash bin icon below orb
              AnimatedSize(
                duration: const Duration(milliseconds: 160),
                curve: const Cubic(0.23, 1.0, 0.32, 1.0),
                child: (isHolding || _trashSuckAnimating)
                    ? Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Transform.scale(
                          scale: trashHighlighted
                              ? (1.16 + 0.16 * math.sin(suck * math.pi))
                              : 1.0,
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                            decoration: BoxDecoration(
                              color: trashHighlighted
                                  ? const Color(0xFFEF4444).withValues(alpha: 0.18)
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(
                                color: trashHighlighted
                                    ? const Color(0xFFEF4444).withValues(alpha: 0.65)
                                    : theme.dividerColor.withValues(alpha: 0.7),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  trashHighlighted
                                      ? Icons.delete_rounded
                                      : Icons.delete_outline_rounded,
                                  size: 15,
                                  color: trashHighlighted
                                      ? const Color(0xFFF87171)
                                      : (isDark ? const Color(0xFF94A3B8) : cs.secondary),
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  ctrl.isEnglish ? '↓ Discard' : '↓ Buang',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: trashHighlighted
                                        ? const Color(0xFFF87171)
                                        : cs.secondary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      )
                    : const SizedBox(height: 2),
              ),
            ],
          );
        },
      ),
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
        ? 0.28
        : (isListen ? (0.68 + soundLevel * 0.68).clamp(0.68, 1.38) : 0.60);
    final speakPulse = (state == JarvisVisualState.speaking || state == JarvisVisualState.success)
        ? 1.0 + 0.035 * math.sin(t * 2.2)
        : 1.0;

    return Transform.scale(
      scale: speakPulse,
      child: CustomPaint(
        painter: NaraOrbPainter(
          t: t,
          ampScale: ampScale,
          isIdle: isIdle,
          isAmber: isAmber,
          primaryColor: primaryColor,
        ),
      ),
    );
  }

  /// Standalone clean rounded pill text input at the very bottom:
  /// NO left/right icons inside the pill; submits cleanly on keyboard Send.
  Widget _buildStandaloneTextInput(
    BuildContext context,
    JarvisController ctrl, {
    required bool isDark,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isHolding = _isOrbHolding || ctrl.isHoldRecording;
    final bool centeredHint = _inputCtrl.text.isEmpty && !_inputFocus.hasFocus;

    final String hint = isHolding
        ? (ctrl.isEnglish
            ? 'Listening... release to send'
            : 'Mendengarkan... lepas untuk kirim')
        : (ctrl.isEnglish
            ? 'Type a command for Nara...'
            : 'Ketik perintah untuk Nara...');

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
      child: TextField(
        controller: _inputCtrl,
        focusNode: _inputFocus,
        enabled: !isHolding,
        textAlign: centeredHint ? TextAlign.center : TextAlign.start,
        textInputAction: TextInputAction.send,
        style: TextStyle(fontSize: 13.5, color: cs.onSurface),
        decoration: InputDecoration(
          hintText: hint,
          hintStyle: TextStyle(
            color: isHolding ? cs.primary.withValues(alpha: 0.85) : cs.secondary,
            fontSize: 13,
          ),
          filled: true,
          fillColor: isDark ? const Color(0xFF161922) : cs.surface,
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(999),
            borderSide: BorderSide(color: theme.dividerColor),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(999),
            borderSide: BorderSide(color: theme.dividerColor),
          ),
          disabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(999),
            borderSide: BorderSide(color: cs.primary.withValues(alpha: 0.35)),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(999),
            borderSide: BorderSide(color: cs.primary, width: 1.2),
          ),
        ),
        onChanged: (_) => setState(() {}),
        onSubmitted: (_) => _submitText(),
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context, JarvisController ctrl) {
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
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              ctrl.isEnglish ? 'Hold Nara to speak or type below' : 'Tahan Nara untuk bicara atau ketik di bawah',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.secondary,
                fontSize: 12.5,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                for (final chip in quickChips)
                  ActionChip(
                    avatar: Icon(chip.$2, size: 15, color: cs.primary),
                    label: Text(chip.$1, style: const TextStyle(fontSize: 12)),
                    backgroundColor: cs.surface,
                    side: BorderSide(color: theme.dividerColor),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    onPressed: () => _submitText(chip.$3),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMessageBubble(
    BuildContext context,
    JarvisController ctrl,
    List<NaraChatMessage> messages,
    int index,
  ) {
    final msg = messages[index];
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final isUser = msg.role == NaraMessageRole.user;

    final bubbleColor = isUser
        ? (isDark ? const Color(0xFFE2E8F0) : cs.primary)
        : cs.surface;
    final textColor = isUser
        ? (isDark ? const Color(0xFF0A0B0E) : cs.onPrimary)
        : cs.onSurface;
    final borderColor = isUser
        ? Colors.transparent
        : (msg.isError ? const Color(0xFFF59E0B).withValues(alpha: 0.55) : theme.dividerColor);

    final isSelected = !isUser && _selectedReplyId == msg.id;
    final isCopied = !isUser && _copiedReplyId == msg.id;
    final precedingPrompt = !isUser ? _findPrecedingUserPrompt(messages, index) : null;

    final bubbleContent = Container(
      constraints: const BoxConstraints(maxWidth: 320),
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
      decoration: BoxDecoration(
        color: bubbleColor,
        borderRadius: BorderRadius.only(
          topLeft: Radius.circular(isUser ? 16 : 6),
          topRight: Radius.circular(isUser ? 6 : 16),
          bottomLeft: const Radius.circular(16),
          bottomRight: const Radius.circular(16),
        ),
        border: Border.all(
          color: isSelected ? cs.primary.withValues(alpha: 0.55) : borderColor,
          width: 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!isUser && msg.actionsSummary != null && msg.actionsSummary!.isNotEmpty) ...[
            Container(
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
              decoration: BoxDecoration(
                color: cs.primary.withValues(alpha: 0.12),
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
            msg.text,
            style: TextStyle(
              color: textColor,
              fontSize: 13.5,
              fontWeight: isUser ? FontWeight.w500 : FontWeight.w400,
              height: 1.38,
            ),
          ),
          const SizedBox(height: 4),
          Align(
            alignment: Alignment.bottomRight,
            child: Text(
              _formatTime(msg.timestamp),
              style: TextStyle(
                fontSize: 10,
                color: isUser
                    ? textColor.withValues(alpha: 0.62)
                    : cs.secondary,
              ),
            ),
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
              curve: const Cubic(0.23, 1.0, 0.32, 1.0),
              child: !isSelected
                  ? const SizedBox.shrink()
                  : Padding(
                      padding: const EdgeInsets.only(top: 5, left: 2),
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
    final cs = Theme.of(context).colorScheme;
    final state = ctrl.visualState;

    if (state == JarvisVisualState.confirming) {
      return Container(
        margin: const EdgeInsets.only(top: 4, bottom: 10),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: cs.surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: const Color(0xFFF59E0B).withValues(alpha: 0.6)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.warning_amber_rounded, size: 17, color: Color(0xFFF59E0B)),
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
            const SizedBox(height: 10),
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
                      backgroundColor: const Color(0xFFF59E0B),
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
    final liveText = isSpeaking
        ? (ctrl.responseText.isEmpty
            ? (ctrl.isEnglish ? 'Nara is speaking...' : 'Nara menjawab...')
            : ctrl.responseText)
        : (isListening
            ? (ctrl.liveTranscript.isEmpty
                ? (ctrl.isEnglish ? 'Listening...' : 'Mendengarkan...')
                : ctrl.liveTranscript)
            : (ctrl.liveTranscript.isNotEmpty
                ? ctrl.liveTranscript
                : (ctrl.isEnglish ? 'Nara is thinking...' : 'Nara sedang memproses...')));

    return Align(
      alignment: isListening ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: 10),
        constraints: const BoxConstraints(maxWidth: 320),
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
        decoration: BoxDecoration(
          color: isListening ? cs.primary.withValues(alpha: 0.14) : cs.surface,
          borderRadius: BorderRadius.only(
            topLeft: Radius.circular(isListening ? 16 : 6),
            topRight: Radius.circular(isListening ? 6 : 16),
            bottomLeft: const Radius.circular(16),
            bottomRight: const Radius.circular(16),
          ),
          border: Border.all(color: cs.primary.withValues(alpha: 0.42)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (isListening)
              Icon(Icons.graphic_eq_rounded, size: 15, color: cs.primary)
            else if (isSpeaking)
              Icon(Icons.volume_up_rounded, size: 15, color: cs.primary)
            else
              SizedBox(
                width: 13,
                height: 13,
                child: CircularProgressIndicator(strokeWidth: 2, color: cs.primary),
              ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                liveText,
                style: TextStyle(fontSize: 13, color: cs.onSurface),
              ),
            ),
          ],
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
    final fg = highlight ? cs.primary : cs.secondary;

    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(
          color: highlight ? cs.primary.withValues(alpha: 0.12) : cs.surface,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: highlight ? cs.primary.withValues(alpha: 0.45) : theme.dividerColor,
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
