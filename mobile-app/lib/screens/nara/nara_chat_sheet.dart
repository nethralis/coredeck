import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/jarvis_controller.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/status_badge.dart';
import 'nara_memory_sheet.dart';

/// Opens the dedicated Nara Chat Sheet modal (full-height bottom sheet with spring curve).
Future<void> showNaraChatSheet(BuildContext context, JarvisController controller) {
  return showSpringModalSheet<void>(
    context: context,
    builder: (ctx) => NaraChatSheet(
      controller: controller,
      onClose: () => Navigator.of(ctx).pop(),
    ),
  );
}

/// Dedicated Dark Glass Nara Chat UI with:
/// - Zero grey-box ErrorWidget during Hold-to-Talk recording (no Tooltip conflict, strict Stack/Expanded bounds)
/// - WhatsApp-style Hold-to-Talk gestures:
///   • Slide Left (<- Batal) -> animated trash-bin discard + haptic tick
///   • Slide Up (^ Kunci) -> hands-free locked recording + glowing padlock + haptic snap
/// - Thin live audio waveform + recording timer (0:03, warning amber at 0:25)
/// - Quick voice chips (Mute Mic, F11, Mode Gaming, Scan Layar) + mini USB/LAN latency badge
/// - Global PopScope back button closes cleanly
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

class _NaraChatSheetState extends State<NaraChatSheet> with SingleTickerProviderStateMixin {
  final TextEditingController _inputCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();
  final FocusNode _inputFocus = FocusNode();
  int _lastRenderedCount = 0;

  // Hold-to-Talk slide-left (Cancel -> Trash Bin) & slide-up (Lock) gesture state
  int? _micPointerId;
  Offset _micDownGlobal = Offset.zero;
  double _dragDx = 0.0;
  double _dragDy = 0.0;
  bool _crossedCancelThreshold = false;
  bool _crossedLockThreshold = false;
  bool _trashSuckAnimating = false;

  static const double _cancelThresholdPx = -86.0;
  static const double _lockThresholdPx = -64.0;

  late final AnimationController _trashCtrl;

  @override
  void initState() {
    super.initState();
    _lastRenderedCount = widget.controller.messages.length;
    widget.controller.addListener(_onControllerChanged);
    _trashCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 320),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom(jump: true));
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    _trashCtrl.dispose();
    _inputCtrl.dispose();
    _scrollCtrl.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  void _onControllerChanged() {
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
    widget.controller.sendTextCommand(raw);
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom());
  }

  Future<void> _triggerTrashDiscardAnimation() async {
    setState(() {
      _trashSuckAnimating = true;
      _dragDx = 0;
      _dragDy = 0;
    });
    _trashCtrl.forward(from: 0);
    await widget.controller.cancelHoldToTalk();
    await Future<void>.delayed(const Duration(milliseconds: 280));
    if (mounted) {
      setState(() {
        _trashSuckAnimating = false;
        _crossedCancelThreshold = false;
        _crossedLockThreshold = false;
      });
    }
  }

  void _onMicPointerDown(PointerDownEvent e, JarvisController ctrl) {
    if (!ctrl.isHoldToTalk || ctrl.isHoldLocked) return;
    _micPointerId = e.pointer;
    _micDownGlobal = e.position;
    setState(() {
      _dragDx = 0;
      _dragDy = 0;
      _crossedCancelThreshold = false;
      _crossedLockThreshold = false;
    });
    ctrl.startHoldToTalk();
  }

  void _onMicPointerMove(PointerMoveEvent e, JarvisController ctrl) {
    if (e.pointer != _micPointerId || !ctrl.isHoldRecording || ctrl.isHoldLocked) return;
    final dx = (e.position.dx - _micDownGlobal.dx).clamp(-130.0, 12.0);
    final dy = (e.position.dy - _micDownGlobal.dy).clamp(-96.0, 12.0);

    final nowCancel = dx <= _cancelThresholdPx;
    final nowLock = dy <= _lockThresholdPx && dx > -42.0;

    if (nowCancel && !_crossedCancelThreshold) {
      HapticFeedback.mediumImpact();
    }
    if (nowLock && !_crossedLockThreshold) {
      HapticFeedback.heavyImpact();
      _micPointerId = null;
      setState(() {
        _dragDx = 0;
        _dragDy = 0;
        _crossedLockThreshold = false;
        _crossedCancelThreshold = false;
      });
      ctrl.lockHoldToTalk();
      return;
    }

    setState(() {
      _dragDx = dx;
      _dragDy = dy;
      _crossedCancelThreshold = nowCancel;
      _crossedLockThreshold = nowLock;
    });
  }

  void _onMicPointerUp(PointerEvent e, JarvisController ctrl) {
    if (e.pointer != _micPointerId) return;
    _micPointerId = null;
    if (ctrl.isHoldLocked) return;
    if (_crossedCancelThreshold) {
      _triggerTrashDiscardAnimation();
      return;
    }
    setState(() {
      _dragDx = 0;
      _dragDy = 0;
      _crossedCancelThreshold = false;
      _crossedLockThreshold = false;
    });
    ctrl.finishHoldToTalk();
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
    final mq = MediaQuery.of(context);
    final isLandscape = mq.size.width > mq.size.height;
    final sheetHeight = isLandscape ? mq.size.height * 0.92 : mq.size.height * 0.85;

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
          final isListening = state == JarvisVisualState.listening;
          final isThinking = state == JarvisVisualState.thinking;
          final isSpeaking = state == JarvisVisualState.speaking;
          final isConfirming = state == JarvisVisualState.confirming;
          final hasLiveActivity = isListening || isThinking || isSpeaking || isConfirming;
          final messages = ctrl.messages;

          final statusLabel = switch (state) {
            JarvisVisualState.listening => ctrl.isHoldLocked
                ? (ctrl.isEnglish ? 'Locked recording' : 'Rekaman terkunci')
                : (ctrl.isHoldRecording
                    ? (ctrl.isEnglish ? 'Recording · release to send' : 'Merekam · lepas untuk kirim')
                    : (ctrl.isEnglish ? 'Listening...' : 'Mendengarkan...')),
            JarvisVisualState.thinking => ctrl.isEnglish ? 'Thinking...' : 'Memproses...',
            JarvisVisualState.speaking => ctrl.isEnglish ? 'Speaking...' : 'Berbicara...',
            JarvisVisualState.confirming => ctrl.isEnglish ? 'Needs confirmation' : 'Perlu konfirmasi',
            _ => online
                ? (ctrl.isEnglish ? 'Online · Ready' : 'Online · Siap')
                : 'PC Offline',
          };

          final statusColor = switch (state) {
            JarvisVisualState.warning || JarvisVisualState.confirming => const Color(0xFFF59E0B),
            JarvisVisualState.listening || JarvisVisualState.thinking || JarvisVisualState.speaking => cs.primary,
            _ => online ? cs.primary : cs.secondary,
          };

          return Padding(
            padding: EdgeInsets.only(bottom: mq.viewInsets.bottom),
            child: Align(
              alignment: Alignment.bottomCenter,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 680,
                  maxHeight: sheetHeight,
                ),
                child: GlassSurface(
                  enableBlur: true,
                  borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
                  child: SafeArea(
                    top: false,
                    child: Column(
                      children: [
                        // Drag handle
                        Padding(
                          padding: const EdgeInsets.only(top: 10, bottom: 4),
                          child: Container(
                            width: 36,
                            height: 4,
                            decoration: BoxDecoration(
                              color: theme.dividerColor,
                              borderRadius: BorderRadius.circular(999),
                            ),
                          ),
                        ),

                        // Header with mini USB/LAN latency badge + Memory shortcut
                        Padding(
                          padding: const EdgeInsets.fromLTRB(14, 4, 6, 10),
                          child: Row(
                            children: [
                              Container(
                                width: 34,
                                height: 34,
                                decoration: BoxDecoration(
                                  color: cs.primary.withValues(alpha: 0.14),
                                  shape: BoxShape.circle,
                                  border: Border.all(color: cs.primary.withValues(alpha: 0.35)),
                                ),
                                child: Icon(Icons.graphic_eq_rounded, size: 17, color: cs.primary),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Row(
                                      children: [
                                        Flexible(
                                          child: Text(
                                            'Nara',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: theme.textTheme.titleMedium?.copyWith(
                                              fontWeight: FontWeight.w700,
                                              letterSpacing: -0.2,
                                            ),
                                          ),
                                        ),
                                        if (online) ...[
                                          const SizedBox(width: 7),
                                          Container(
                                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                            decoration: BoxDecoration(
                                              color: latColor.withValues(alpha: 0.12),
                                              borderRadius: BorderRadius.circular(999),
                                              border: Border.all(color: latColor.withValues(alpha: 0.35)),
                                            ),
                                            child: Text(
                                              ms != null
                                                  ? '${connStatus.compactModeLabel}·${ms}ms'
                                                  : connStatus.compactModeLabel,
                                              style: TextStyle(
                                                fontSize: 9.5,
                                                fontWeight: FontWeight.w700,
                                                fontFamily: 'monospace',
                                                color: latColor,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                    const SizedBox(height: 1),
                                    Row(
                                      children: [
                                        Container(
                                          width: 6.5,
                                          height: 6.5,
                                          decoration: BoxDecoration(
                                            color: statusColor,
                                            shape: BoxShape.circle,
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        Expanded(
                                          child: Text(
                                            statusLabel,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: theme.textTheme.bodySmall?.copyWith(
                                              color: cs.secondary,
                                              fontSize: 11.5,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),

                              // Nara Memory shortcut
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                onPressed: () => showNaraMemorySheet(
                                  context,
                                  ctrl.connectionManager,
                                  jarvisController: ctrl,
                                ),
                                icon: Icon(Icons.psychology_alt_outlined, size: 20, color: cs.primary),
                              ),

                              // Language toggle ID / EN
                              InkWell(
                                borderRadius: BorderRadius.circular(8),
                                onTap: () {
                                  HapticFeedback.selectionClick();
                                  ctrl.toggleLocale();
                                },
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                                  decoration: BoxDecoration(
                                    color: cs.surface,
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(color: theme.dividerColor),
                                  ),
                                  child: Text(
                                    ctrl.isEnglish ? 'EN' : 'ID',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: cs.onSurface,
                                    ),
                                  ),
                                ),
                              ),

                              // Clear history
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                onPressed: messages.isEmpty
                                    ? null
                                    : () {
                                        HapticFeedback.selectionClick();
                                        ctrl.clearHistory();
                                      },
                                icon: const Icon(Icons.delete_outline_rounded, size: 19),
                              ),

                              // Generous 44x44 Close button
                              SizedBox(
                                width: 44,
                                height: 44,
                                child: IconButton(
                                  onPressed: widget.onClose,
                                  icon: const Icon(Icons.close_rounded, size: 20),
                                ),
                              ),
                            ],
                          ),
                        ),
                        Divider(height: 1, thickness: 1, color: theme.dividerColor),

                        // Message list or empty state
                        Expanded(
                          child: messages.isEmpty && !hasLiveActivity
                              ? _buildEmptyState(context, ctrl)
                              : ListView.builder(
                                  controller: _scrollCtrl,
                                  padding: const EdgeInsets.fromLTRB(14, 14, 14, 12),
                                  itemCount: messages.length + (hasLiveActivity ? 1 : 0),
                                  itemBuilder: (context, index) {
                                    if (index < messages.length) {
                                      return _buildMessageBubble(context, messages[index]);
                                    }
                                    return _buildLiveActivityCard(context, ctrl);
                                  },
                                ),
                        ),

                        // Slide-Up Lock indicator floating right above mic during Hold-to-Talk
                        if (ctrl.isHoldRecording && !ctrl.isHoldLocked)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(14, 0, 14, 6),
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 140),
                                transform: Matrix4.translationValues(0, (_dragDy * 0.35).clamp(-22.0, 0.0), 0),
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                decoration: BoxDecoration(
                                  color: _dragDy < -28
                                      ? cs.primary.withValues(alpha: 0.22)
                                      : cs.surface.withValues(alpha: 0.92),
                                  borderRadius: BorderRadius.circular(999),
                                  border: Border.all(
                                    color: _dragDy < -28 ? cs.primary : theme.dividerColor,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      _dragDy < -28 ? Icons.lock_rounded : Icons.lock_open_rounded,
                                      size: 14,
                                      color: _dragDy < -28 ? cs.primary : cs.secondary,
                                    ),
                                    const SizedBox(width: 5),
                                    Text(
                                      ctrl.isEnglish ? 'Slide up to lock' : 'Geser atas untuk kunci',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: _dragDy < -28 ? cs.primary : cs.secondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),

                        // Bottom Input / Recording Bar
                        _buildBottomBar(context, ctrl, isListening),
                      ],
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

  Widget _buildBottomBar(BuildContext context, JarvisController ctrl, bool isListening) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final recording = ctrl.isHoldRecording || _trashSuckAnimating;
    final timerColor = ctrl.isRecordingNearLimit
        ? const Color(0xFFF59E0B)
        : const Color(0xFFEF4444);

    if (ctrl.isHoldLocked) {
      return Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        decoration: BoxDecoration(
          color: cs.surface,
          border: Border(top: BorderSide(color: theme.dividerColor, width: 1)),
        ),
        child: Row(
          children: [
            // Discard to Trash button (44x44)
            SizedBox(
              width: 44,
              height: 44,
              child: IconButton(
                onPressed: _triggerTrashDiscardAnimation,
                icon: Icon(Icons.delete_outline_rounded, color: cs.error, size: 22),
              ),
            ),
            const SizedBox(width: 6),
            Icon(Icons.lock_rounded, size: 15, color: cs.primary),
            const SizedBox(width: 6),
            Text(
              ctrl.formattedRecordingTime,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                fontFamily: 'monospace',
                color: timerColor,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(child: _MiniWaveformStrip(bars: ctrl.waveformBars, color: timerColor)),
            const SizedBox(width: 10),
            InkWell(
              borderRadius: BorderRadius.circular(22),
              onTap: () => ctrl.finishHoldToTalk(),
              child: Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(color: cs.primary, shape: BoxShape.circle),
                child: Icon(Icons.arrow_upward_rounded, size: 20, color: cs.onPrimary),
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        color: cs.surface,
        border: Border(top: BorderSide(color: theme.dividerColor, width: 1)),
      ),
      child: Row(
        children: [
          // Voice Mic Button (NO Tooltip wrapper so long-hold never triggers Overlay crash!)
          Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: (e) => _onMicPointerDown(e, ctrl),
            onPointerMove: (e) => _onMicPointerMove(e, ctrl),
            onPointerUp: (e) => _onMicPointerUp(e, ctrl),
            onPointerCancel: (e) => _onMicPointerUp(e, ctrl),
            child: GestureDetector(
              onTap: ctrl.isHoldToTalk
                  ? null
                  : () {
                      if (isListening) {
                        if (ctrl.isLiveActive) {
                          ctrl.nudgeLiveTurnEnd();
                        } else {
                          ctrl.stopListeningNow();
                        }
                      } else {
                        ctrl.startListening();
                      }
                    },
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 140),
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: isListening ? timerColor : cs.primary.withValues(alpha: 0.14),
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: isListening ? timerColor : cs.primary.withValues(alpha: 0.4),
                  ),
                ),
                child: Icon(
                  isListening
                      ? (ctrl.isHoldToTalk ? Icons.graphic_eq_rounded : Icons.stop_rounded)
                      : Icons.mic_rounded,
                  size: 20,
                  color: isListening ? Colors.white : cs.primary,
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),

          // Either Recording Gesture Strip (Timer + Live Waveform + Animated Trash Bin) OR Text Input
          if (recording)
            Expanded(
              child: AnimatedBuilder(
                animation: _trashCtrl,
                builder: (_, __) {
                  final suck = _trashSuckAnimating ? _trashCtrl.value : 0.0;
                  final trashActive = _crossedCancelThreshold || _trashSuckAnimating;
                  return Container(
                    height: 44,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                      color: theme.scaffoldBackgroundColor,
                      borderRadius: BorderRadius.circular(22),
                      border: Border.all(
                        color: trashActive
                            ? cs.error.withValues(alpha: 0.7)
                            : timerColor.withValues(alpha: 0.45),
                      ),
                    ),
                    child: Row(
                      children: [
                        // Literal animated trash bin icon
                        Transform.scale(
                          scale: trashActive ? (1.18 + 0.18 * math.sin(suck * math.pi)) : 1.0,
                          child: Icon(
                            trashActive ? Icons.delete_rounded : Icons.delete_outline_rounded,
                            size: 19,
                            color: trashActive ? cs.error : cs.secondary,
                          ),
                        ),
                        const SizedBox(width: 8),
                        // Slide-tracked recording pill that visually shrinks into the trash bin on cancel
                        Expanded(
                          child: Opacity(
                            opacity: (1.0 - suck).clamp(0.0, 1.0),
                            child: Transform.translate(
                              offset: Offset(
                                (_dragDx * 0.45).clamp(-48.0, 0.0) - suck * 36.0,
                                0,
                              ),
                              child: Transform.scale(
                                scale: (1.0 - suck * 0.65).clamp(0.25, 1.0),
                                alignment: Alignment.centerLeft,
                                child: Row(
                                  children: [
                                    Container(
                                      width: 7,
                                      height: 7,
                                      decoration: BoxDecoration(
                                        color: timerColor,
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      ctrl.formattedRecordingTime,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w700,
                                        fontFamily: 'monospace',
                                        color: timerColor,
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: _MiniWaveformStrip(
                                        bars: ctrl.waveformBars,
                                        color: trashActive ? cs.error : timerColor,
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      trashActive
                                          ? (ctrl.isEnglish ? 'Discard' : 'Batal')
                                          : (ctrl.isEnglish ? '<- Cancel' : '<- Batal'),
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: trashActive ? cs.error : cs.secondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            )
          else ...[
            Expanded(
              child: TextField(
                controller: _inputCtrl,
                focusNode: _inputFocus,
                textInputAction: TextInputAction.send,
                style: TextStyle(fontSize: 13.5, color: cs.onSurface),
                decoration: InputDecoration(
                  hintText: ctrl.isEnglish
                      ? 'Type or hold mic to speak...'
                      : 'Ketik atau tahan mic untuk bicara...',
                  hintStyle: TextStyle(color: cs.secondary, fontSize: 13),
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(22),
                    borderSide: BorderSide(color: theme.dividerColor),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(22),
                    borderSide: BorderSide(color: theme.dividerColor),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(22),
                    borderSide: BorderSide(color: cs.primary, width: 1.2),
                  ),
                ),
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => _submitText(),
              ),
            ),
            const SizedBox(width: 8),
            InkWell(
              borderRadius: BorderRadius.circular(22),
              onTap: _inputCtrl.text.trim().isEmpty ? null : () => _submitText(),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: _inputCtrl.text.trim().isEmpty
                      ? theme.dividerColor.withValues(alpha: 0.5)
                      : cs.primary,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.arrow_upward_rounded,
                  size: 20,
                  color: _inputCtrl.text.trim().isEmpty ? cs.secondary : cs.onPrimary,
                ),
              ),
            ),
          ],
        ],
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
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 52,
              height: 52,
              decoration: BoxDecoration(
                color: cs.primary.withValues(alpha: 0.12),
                shape: BoxShape.circle,
                border: Border.all(color: cs.primary.withValues(alpha: 0.35)),
              ),
              child: Icon(Icons.graphic_eq_rounded, size: 24, color: cs.primary),
            ),
            const SizedBox(height: 12),
            Text(
              ctrl.isEnglish ? 'Nara is ready' : 'Nara siap membantu',
              textAlign: TextAlign.center,
              style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              ctrl.isHoldToTalk
                  ? (ctrl.isEnglish
                      ? 'Hold the mic to speak, slide left to cancel, or slide up to lock.'
                      : 'Tahan mic untuk bicara, geser kiri untuk batal, geser atas untuk kunci.')
                  : (ctrl.isEnglish
                      ? 'Tap the mic to speak or type any command.'
                      : 'Tap mic untuk bicara atau ketik perintah.'),
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(color: cs.secondary, height: 1.4),
            ),
            const SizedBox(height: 16),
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

  Widget _buildMessageBubble(BuildContext context, NaraChatMessage msg) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isUser = msg.role == NaraMessageRole.user;

    final bubbleColor = isUser ? cs.primary : cs.surface;
    final textColor = isUser ? cs.onPrimary : cs.onSurface;
    final borderColor = isUser
        ? Colors.transparent
        : (msg.isError ? const Color(0xFFF59E0B).withValues(alpha: 0.55) : theme.dividerColor);

    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: 10),
        constraints: const BoxConstraints(maxWidth: 320),
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
        decoration: BoxDecoration(
          color: bubbleColor,
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(14),
            topRight: const Radius.circular(14),
            bottomLeft: Radius.circular(isUser ? 14 : 4),
            bottomRight: Radius.circular(isUser ? 4 : 14),
          ),
          border: Border.all(color: borderColor, width: 1),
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
                  color: isUser ? cs.onPrimary.withValues(alpha: 0.72) : cs.secondary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLiveActivityCard(BuildContext context, JarvisController ctrl) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final state = ctrl.visualState;

    if (state == JarvisVisualState.confirming) {
      return Container(
        margin: const EdgeInsets.only(top: 4, bottom: 8),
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
                ? (ctrl.isHoldRecording
                    ? (ctrl.isEnglish ? 'Hold & speak...' : 'Tahan & bicara...')
                    : (ctrl.isEnglish ? 'Listening...' : 'Mendengarkan...'))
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
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: cs.primary.withValues(alpha: 0.45)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (isListening)
              Icon(Icons.graphic_eq_rounded, size: 16, color: cs.primary)
            else if (isSpeaking)
              Icon(Icons.volume_up_rounded, size: 16, color: cs.primary)
            else
              SizedBox(
                width: 14,
                height: 14,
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

class _MiniWaveformStrip extends StatelessWidget {
  final List<double> bars;
  final Color color;

  const _MiniWaveformStrip({required this.bars, required this.color});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 22,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          for (final level in bars)
            AnimatedContainer(
              duration: const Duration(milliseconds: 90),
              width: 2.4,
              height: (4.0 + level.clamp(0.1, 1.0) * 16.0),
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.85),
                borderRadius: BorderRadius.circular(99),
              ),
            ),
        ],
      ),
    );
  }
}
