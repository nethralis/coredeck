import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/jarvis_controller.dart';

/// Opens the dedicated Nara Chat Sheet modal (full-height bottom sheet).
Future<void> showNaraChatSheet(BuildContext context, JarvisController controller) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => NaraChatSheet(
      controller: controller,
      onClose: () => Navigator.of(ctx).pop(),
    ),
  );
}

/// Dedicated theme-aware Nara Chat UI with live voice mic, text input,
/// multi-step action summaries, confirmation guardrail buttons, ID/EN toggle, and history clear.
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

class _NaraChatSheetState extends State<NaraChatSheet> {
  final TextEditingController _inputCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();
  final FocusNode _inputFocus = FocusNode();
  int _lastRenderedCount = 0;

  @override
  void initState() {
    super.initState();
    _lastRenderedCount = widget.controller.messages.length;
    widget.controller.addListener(_onControllerChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToBottom(jump: true));
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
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
        curve: Curves.easeOutCubic,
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
    final sheetHeight = isLandscape ? mq.size.height * 0.92 : mq.size.height * 0.84;

    return AnimatedBuilder(
      animation: Listenable.merge([widget.controller, widget.controller.connectionManager]),
      builder: (context, _) {
        final ctrl = widget.controller;
        final online = ctrl.connectionManager.status.isOnline;
        final state = ctrl.visualState;
        final isListening = state == JarvisVisualState.listening;
        final isThinking = state == JarvisVisualState.thinking;
        final isSpeaking = state == JarvisVisualState.speaking;
        final isConfirming = state == JarvisVisualState.confirming;
        final hasLiveActivity = isListening || isThinking || isSpeaking || isConfirming;
        final messages = ctrl.messages;

        final statusLabel = switch (state) {
          JarvisVisualState.listening => ctrl.isHoldRecording
              ? (ctrl.isEnglish ? 'Recording · release to send' : 'Merekam · lepas untuk kirim')
              : (ctrl.isEnglish ? 'Listening...' : 'Mendengarkan...'),
          JarvisVisualState.thinking => ctrl.isEnglish ? 'Thinking...' : 'Memproses...',
          JarvisVisualState.speaking => ctrl.isEnglish ? 'Speaking...' : 'Berbicara...',
          JarvisVisualState.confirming => ctrl.isEnglish ? 'Needs confirmation' : 'Perlu konfirmasi',
          _ => online
              ? (ctrl.isEnglish ? 'Online · Ready' : 'Online · Siap membantu')
              : (ctrl.isEnglish ? 'PC Offline' : 'PC Offline'),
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
              child: Material(
                color: theme.scaffoldBackgroundColor,
                shape: RoundedRectangleBorder(
                  borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
                  side: BorderSide(color: theme.dividerColor, width: 1),
                ),
                clipBehavior: Clip.antiAlias,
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

                      // Header
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 4, 10, 10),
                        child: Row(
                          children: [
                            Container(
                              width: 36,
                              height: 36,
                              decoration: BoxDecoration(
                                color: cs.primary.withValues(alpha: 0.14),
                                shape: BoxShape.circle,
                                border: Border.all(color: cs.primary.withValues(alpha: 0.35)),
                              ),
                              child: Icon(Icons.auto_awesome_rounded, size: 18, color: cs.primary),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'Nara',
                                    style: theme.textTheme.titleMedium?.copyWith(
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: -0.2,
                                    ),
                                  ),
                                  Row(
                                    children: [
                                      Container(
                                        width: 7,
                                        height: 7,
                                        decoration: BoxDecoration(
                                          color: statusColor,
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Flexible(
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

                            // Language toggle ID / EN
                            InkWell(
                              borderRadius: BorderRadius.circular(9),
                              onTap: () {
                                HapticFeedback.selectionClick();
                                ctrl.toggleLocale();
                              },
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                decoration: BoxDecoration(
                                  color: cs.surface,
                                  borderRadius: BorderRadius.circular(9),
                                  border: Border.all(color: theme.dividerColor),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Icons.translate_rounded, size: 14, color: cs.primary),
                                    const SizedBox(width: 5),
                                    Text(
                                      ctrl.isEnglish ? 'EN' : 'ID',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w700,
                                        color: cs.onSurface,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),

                            // Clear history
                            IconButton(
                              tooltip: ctrl.isEnglish ? 'Clear chat history' : 'Hapus riwayat chat',
                              onPressed: messages.isEmpty
                                  ? null
                                  : () {
                                      HapticFeedback.selectionClick();
                                      ctrl.clearHistory();
                                    },
                              icon: const Icon(Icons.delete_outline_rounded, size: 20),
                            ),

                            // Close
                            IconButton(
                              tooltip: ctrl.isEnglish ? 'Close' : 'Tutup',
                              onPressed: widget.onClose,
                              icon: const Icon(Icons.close_rounded, size: 20),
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

                      // Input bar
                      Container(
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
                        decoration: BoxDecoration(
                          color: cs.surface,
                          border: Border(top: BorderSide(color: theme.dividerColor, width: 1)),
                        ),
                        child: Row(
                          children: [
                            // Voice button: Hold-to-Talk (press & hold) OR Tap-to-Toggle matching user setting
                            Tooltip(
                              message: ctrl.isHoldToTalk
                                  ? (ctrl.isEnglish ? 'Hold to speak' : 'Tahan untuk bicara')
                                  : (ctrl.isEnglish ? 'Tap to speak' : 'Tap untuk bicara'),
                              child: Listener(
                                behavior: HitTestBehavior.opaque,
                                onPointerDown: ctrl.isHoldToTalk
                                    ? (_) => ctrl.startHoldToTalk()
                                    : null,
                                onPointerUp: ctrl.isHoldToTalk
                                    ? (_) => ctrl.finishHoldToTalk()
                                    : null,
                                onPointerCancel: ctrl.isHoldToTalk
                                    ? (_) => ctrl.finishHoldToTalk()
                                    : null,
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
                                    duration: const Duration(milliseconds: 160),
                                    width: 44,
                                    height: 44,
                                    decoration: BoxDecoration(
                                      color: isListening
                                          ? const Color(0xFFEF4444)
                                          : cs.primary.withValues(alpha: 0.14),
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color: isListening
                                            ? const Color(0xFFEF4444)
                                            : cs.primary.withValues(alpha: 0.4),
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
                            ),
                            const SizedBox(width: 8),

                            // Text command input
                            Expanded(
                              child: TextField(
                                controller: _inputCtrl,
                                focusNode: _inputFocus,
                                textInputAction: TextInputAction.send,
                                style: TextStyle(fontSize: 13.5, color: cs.onSurface),
                                decoration: InputDecoration(
                                  hintText: ctrl.isEnglish
                                      ? 'Type a command for Nara...'
                                      : 'Ketik perintah untuk Nara...',
                                  hintStyle: TextStyle(color: cs.secondary, fontSize: 13),
                                  isDense: true,
                                  contentPadding:
                                      const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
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

                            // Send button
                            InkWell(
                              borderRadius: BorderRadius.circular(22),
                              onTap: _inputCtrl.text.trim().isEmpty ? null : () => _submitText(),
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 160),
                                width: 42,
                                height: 42,
                                decoration: BoxDecoration(
                                  color: _inputCtrl.text.trim().isEmpty
                                      ? theme.dividerColor.withValues(alpha: 0.5)
                                      : cs.primary,
                                  shape: BoxShape.circle,
                                ),
                                child: Icon(
                                  Icons.arrow_upward_rounded,
                                  size: 20,
                                  color: _inputCtrl.text.trim().isEmpty
                                      ? cs.secondary
                                      : cs.onPrimary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildEmptyState(BuildContext context, JarvisController ctrl) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final suggestions = ctrl.isEnglish
        ? const [
            'Set volume to 50%',
            'Open Helium',
            'Close tab',
            'Screenshot all screens',
          ]
        : const [
            'Volume 50%',
            'Buka Helium',
            'Tutup tab',
            'Screenshot semua layar',
          ];

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 54,
              height: 54,
              decoration: BoxDecoration(
                color: cs.primary.withValues(alpha: 0.12),
                shape: BoxShape.circle,
                border: Border.all(color: cs.primary.withValues(alpha: 0.35)),
              ),
              child: Icon(Icons.graphic_eq_rounded, size: 26, color: cs.primary),
            ),
            const SizedBox(height: 12),
            Text(
              ctrl.isEnglish ? 'Ask or command Nara' : 'Ngobrol atau beri perintah ke Nara',
              textAlign: TextAlign.center,
              style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              ctrl.isEnglish
                  ? 'Tap the mic to speak or type multi-step actions for your PC.'
                  : 'Tekan mikrofon untuk bicara atau ketik perintah satu maupun banyak langkah ke PC.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(color: cs.secondary, height: 1.4),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                for (final item in suggestions)
                  ActionChip(
                    avatar: Icon(Icons.bolt_rounded, size: 15, color: cs.primary),
                    label: Text(item, style: const TextStyle(fontSize: 12)),
                    backgroundColor: cs.surface,
                    side: BorderSide(color: theme.dividerColor),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    onPressed: () => _submitText(item),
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
