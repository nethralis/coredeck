import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/connection_manager.dart';
import '../../core/native_media_bridge.dart';
import '../../core/whatsapp_controller.dart';
import '../../core/whatsapp_service.dart';
import '../../widgets/glass_dialog.dart';
import 'whatsapp_reveal_swipe_row.dart';
import 'whatsapp_widgets.dart';

sealed class _ChatListEntry {
  const _ChatListEntry();
}

class _MessageEntry extends _ChatListEntry {
  final WaMessage message;
  final bool isFirstInGroup;
  final bool isLastInGroup;

  const _MessageEntry({
    required this.message,
    required this.isFirstInGroup,
    required this.isLastInGroup,
  });
}

class _DatePillEntry extends _ChatListEntry {
  final String label;
  final String dayKey;

  const _DatePillEntry({required this.label, required this.dayKey});
}

class _LoadOlderEntry extends _ChatListEntry {
  const _LoadOlderEntry();
}

/// Full WhatsApp Chat Room Screen (CoreDeck v0.23.1):
/// - `ListView.builder(reverse: true)` so opening lands immediately at the latest message
/// - Pinned Message Banner under AppBar (tap jumps smoothly or opens full preview)
/// - Grouped message bubbles + subtle floating date pills (`Hari ini`, `Kemarin`, `29 Des`)
/// - Smooth spring swipe-to-reply + haptic feedback
/// - Circular Jump-to-Bottom button with unseen new-message badge
/// - Transparent WebP Stickers (no bubble frame, tap to favorite) + Sticker Picker (Recent/Favorite)
/// - Dedicated `loadingOlder` spinner & `noMoreHistory` feedback
/// - Shimmer loading skeleton + isolated `markRead` try/catch
/// - Solid matte message bubbles inside scrolling `ListView.builder` (120fps)
class WhatsAppChatRoomScreen extends StatefulWidget {
  final WhatsAppController controller;
  final WaChat chat;
  final ConnectionManager? connectionManager;
  final DateTime? nowOverride;

  const WhatsAppChatRoomScreen({
    super.key,
    required this.controller,
    required this.chat,
    this.connectionManager,
    this.nowOverride,
  });

  @override
  State<WhatsAppChatRoomScreen> createState() => _WhatsAppChatRoomScreenState();
}

class _WhatsAppChatRoomScreenState extends State<WhatsAppChatRoomScreen> {
  static const _months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];

  final TextEditingController _composerCtrl = TextEditingController();
  final FocusNode _composerFocusNode = FocusNode();
  final ScrollController _scrollCtrl = ScrollController();

  bool _recordingPtt = false;
  bool _pttUsedNativePlugin = false;
  int _pttSeconds = 0;
  Timer? _pttTimer;
  String? _playingVnMessageId;
  bool _sending = false;
  bool _loadingSummary = false;
  bool _showStickerPicker = false;

  bool _showJumpToBottom = false;
  int _unseenNewCount = 0;
  int _lastSeenMessageCount = 0;
  String? _highlightedMessageId;
  Timer? _highlightTimer;

  WaChat get _currentChat => widget.controller.chatByJid(widget.chat.jid) ?? widget.chat;

  WaPinnedMessage? get _pinnedMessage {
    final fromCtrl = widget.controller.activePinnedMessage;
    if (fromCtrl != null && fromCtrl.text.isNotEmpty) return fromCtrl;
    final c = _currentChat;
    if (c.pinnedMessageText.isNotEmpty) {
      return WaPinnedMessage(id: c.pinnedMessageId, text: c.pinnedMessageText);
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    _lastSeenMessageCount = widget.controller.messages.length;
    widget.controller.addListener(_onCtrlUpdate);
    _scrollCtrl.addListener(_onScrollChanged);
    _composerFocusNode.addListener(_onComposerFocusChanged);
    NativeMediaBridge.setWaVoiceNoteDoneCallback(_onNativeVnCompleted);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.controller.openChat(widget.chat.jid);
    });
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onCtrlUpdate);
    _scrollCtrl.removeListener(_onScrollChanged);
    _composerFocusNode.removeListener(_onComposerFocusChanged);
    NativeMediaBridge.setWaVoiceNoteDoneCallback(null);
    if (_recordingPtt) {
      unawaited(NativeMediaBridge.cancelWaPttRecord());
    }
    if (_playingVnMessageId != null) {
      unawaited(NativeMediaBridge.stopWaVoiceNote());
    }
    _pttTimer?.cancel();
    _highlightTimer?.cancel();
    _composerCtrl.dispose();
    _composerFocusNode.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _onComposerFocusChanged() {
    if (_composerFocusNode.hasFocus && _showStickerPicker) {
      setState(() => _showStickerPicker = false);
    }
  }

  void _onScrollChanged() {
    if (!_scrollCtrl.hasClients) return;
    final scrolledUp = _scrollCtrl.offset > 160;
    if (scrolledUp != _showJumpToBottom) {
      setState(() {
        _showJumpToBottom = scrolledUp;
        if (!scrolledUp) {
          _unseenNewCount = 0;
        }
      });
    }
  }

  void _onNativeVnCompleted() {
    if (mounted && _playingVnMessageId != null) {
      setState(() => _playingVnMessageId = null);
    }
  }

  void _onCtrlUpdate() {
    if (!mounted) return;
    final currentLen = widget.controller.messages.length;
    if (_showJumpToBottom && currentLen > _lastSeenMessageCount && !widget.controller.loadingOlder) {
      _unseenNewCount += (currentLen - _lastSeenMessageCount);
    }
    _lastSeenMessageCount = currentLen;
    setState(() {});
  }

  Future<void> _jumpToBottom() async {
    HapticFeedback.selectionClick();
    setState(() => _unseenNewCount = 0);
    if (!_scrollCtrl.hasClients) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _scrollCtrl.jumpTo(0.0);
    } else {
      await _scrollCtrl.animateTo(
        0.0,
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
      );
    }
  }

  Future<void> _handlePinnedBannerTap(WaPinnedMessage pinned, List<_ChatListEntry> entries) async {
    HapticFeedback.selectionClick();
    if (pinned.id.isNotEmpty) {
      final entryIndex = entries.indexWhere(
        (e) => e is _MessageEntry && e.message.id == pinned.id,
      );
      if (entryIndex >= 0 && _scrollCtrl.hasClients) {
        final targetOffset = (entryIndex * 66.0)
            .clamp(0.0, _scrollCtrl.position.maxScrollExtent);
        if (MediaQuery.disableAnimationsOf(context)) {
          _scrollCtrl.jumpTo(targetOffset);
        } else {
          await _scrollCtrl.animateTo(
            targetOffset,
            duration: const Duration(milliseconds: 280),
            curve: Curves.easeOutCubic,
          );
        }
        _highlightTimer?.cancel();
        setState(() => _highlightedMessageId = pinned.id);
        _highlightTimer = Timer(const Duration(milliseconds: 1500), () {
          if (mounted) setState(() => _highlightedMessageId = null);
        });
        return;
      }
    }

    if (!mounted) return;
    await showGlassDialog<void>(
      context: context,
      builder: (ctx) => GlassDialogShell(
        maxWidth: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.push_pin_rounded, size: 17, color: GlassDialogTokens.textPrimary),
                SizedBox(width: 8),
                Text(
                  'Pinned message',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: GlassDialogTokens.textPrimary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              pinned.text,
              style: const TextStyle(
                fontSize: 14,
                height: 1.45,
                color: GlassDialogTokens.textPrimary,
              ),
            ),
            const SizedBox(height: 14),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('Close'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _handleLoadOlder() async {
    final outcome = await widget.controller.loadOlderMessages();
    if (!mounted) return;
    if (outcome.backfillSent) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('Requesting older message history from WhatsApp...')),
      );
    } else if (outcome.noMoreHistory) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('All message history loaded.')),
      );
    }
  }

  Future<void> _sendComposer() async {
    final text = _composerCtrl.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      final res = await widget.controller.sendText(widget.chat.jid, text);
      if (res.ok) {
        _composerCtrl.clear();
        widget.controller.api.sendTyping(widget.chat.jid, false);
        unawaited(_jumpToBottom());
      } else if (mounted && res.error != null) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.error!)));
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _sendSelectedSticker(WaStickerItem sticker) async {
    HapticFeedback.selectionClick();
    final res = await widget.controller.sendSticker(
      widget.chat.jid,
      stickerId: sticker.id,
      mimeType: sticker.mimeType,
      animated: sticker.animated,
    );
    if (!mounted) return;
    if (res.ok) {
      unawaited(_jumpToBottom());
    } else if (res.error != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.error!)));
    }
  }

  Future<void> _toggleStickerMessageFavorite(WaMessage msg) async {
    final targetId = msg.stickerId.isNotEmpty ? msg.stickerId : msg.id;
    final wasFav = widget.controller.isStickerFavorite(targetId);
    HapticFeedback.lightImpact();
    final ok = await widget.controller.toggleStickerFavorite(targetId, favorite: !wasFav);
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 68),
        duration: const Duration(seconds: 2),
        content: Text(
          ok
              ? (!wasFav ? 'Sticker added to favorites.' : 'Sticker removed from favorites.')
              : 'Failed to update sticker favorite.',
        ),
      ),
    );
  }

  Future<void> _startPttRecord() async {
    HapticFeedback.mediumImpact();
    if (_playingVnMessageId != null) {
      await NativeMediaBridge.stopWaVoiceNote();
      if (mounted) setState(() => _playingVnMessageId = null);
    }
    final started = await NativeMediaBridge.startWaPttRecord();
    if (!mounted) return;
    if (!started.ok && !started.missingPlugin) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(started.error == 'mic_permission_required'
              ? 'Allow microphone access first, then press and hold again.'
              : 'Failed to start recording voice note (${started.error ?? "unknown"}).'),
        ),
      );
      return;
    }
    setState(() {
      _recordingPtt = true;
      _pttUsedNativePlugin = started.ok;
      _pttSeconds = 0;
    });
    _pttTimer?.cancel();
    _pttTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _pttSeconds++);
    });
  }

  Future<void> _stopPttRecordAndSend() async {
    if (!_recordingPtt) return;
    _pttTimer?.cancel();
    final fallbackDur = _pttSeconds < 1 ? 1 : _pttSeconds;
    final usedNative = _pttUsedNativePlugin;
    setState(() {
      _recordingPtt = false;
      _pttUsedNativePlugin = false;
    });

    if (usedNative) {
      final stopped = await NativeMediaBridge.stopWaPttRecord();
      if (!stopped.ok || stopped.bytes.isEmpty) {
        if (mounted && !stopped.missingPlugin) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Recording too short or failed (${stopped.error ?? "empty"}).')),
          );
        }
        return;
      }
      final durSec = (stopped.durationMs / 1000).ceil().clamp(1, 3600);
      final res = await widget.controller.sendVoiceNote(
        widget.chat.jid,
        stopped.bytes,
        durSec,
        mimeType: stopped.mimeType,
      );
      if (!res.ok && mounted && res.error != null) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.error!)));
      }
      return;
    }

    final testBytes = Uint8List.fromList([0x4F, 0x67, 0x67, 0x53, 0x00, 0x02, 0x00, 0x00]);
    final res = await widget.controller.sendVoiceNote(widget.chat.jid, testBytes, fallbackDur);
    if (!res.ok && mounted && res.error != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.error!)));
    }
  }

  Future<void> _toggleVoiceNotePlay(WaMessage msg, double speed) async {
    if (_playingVnMessageId == msg.id) {
      await NativeMediaBridge.stopWaVoiceNote();
      if (mounted) setState(() => _playingVnMessageId = null);
      return;
    }
    final bytes = await widget.controller.downloadMediaLazy(msg);
    if (!mounted) return;
    if (bytes == null || bytes.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Voice note audio unavailable.')),
      );
      return;
    }
    final res = await NativeMediaBridge.playWaVoiceNote(
      bytes: bytes,
      mimeType: msg.mediaMime.isNotEmpty ? msg.mediaMime : 'audio/ogg',
      speed: speed,
    );
    if (!mounted) return;
    if (res.ok || res.missingPlugin) {
      setState(() => _playingVnMessageId = msg.id);
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Failed to play voice note.')),
      );
    }
  }

  Future<void> _onVoiceNoteSpeedChanged(WaMessage msg, double speed) async {
    if (_playingVnMessageId == msg.id) {
      await NativeMediaBridge.setWaVoiceNoteSpeed(speed);
    }
  }

  Future<void> _openSummary() async {
    setState(() => _loadingSummary = true);
    try {
      final sum = await widget.controller.summarizeActiveChat(widget.chat.jid);
      if (!mounted) return;
      await showGlassDialog<void>(
        context: context,
        builder: (_) => WhatsAppSummarySheet(summary: sum),
      );
    } finally {
      if (mounted) setState(() => _loadingSummary = false);
    }
  }

  Future<void> _loadSmartReplies() async {
    final res = await widget.controller.loadSmartReplies(widget.chat.jid);
    if (!res.ok && mounted && res.error != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.error!)));
    }
  }

  Future<void> _openPcFilePicker() async {
    final cm = widget.connectionManager ?? widget.controller.connectionManager;
    if (cm == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('PC is offline.')),
      );
      return;
    }
    await showGlassDialog<void>(
      context: context,
      builder: (_) => WhatsAppPcFilePickerSheet(
        connectionManager: cm,
        onSelectFile: (root, relPath, fileName) async {
          final res = await widget.controller.attachPcFile(
            widget.chat.jid,
            root: root,
            path: relPath,
          );
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(res.ok ? 'Sending $fileName...' : (res.error ?? 'Failed to attach file.'))),
          );
        },
      ),
    );
  }

  Future<void> _openMessageActions(WaMessage msg) async {
    await showGlassDialog<void>(
      context: context,
      builder: (_) => WhatsAppMessageActionsSheet(
        message: msg,
        nowOverride: widget.nowOverride,
        onReact: (emoji) => widget.controller.react(msg, emoji),
        onReply: () => widget.controller.setReplyingTo(msg),
        onEdit: () {
          widget.controller.setEditingMessage(msg);
          _composerCtrl.text = msg.body;
          _composerCtrl.selection = TextSelection.collapsed(offset: _composerCtrl.text.length);
        },
        onDelete: (forEveryone) async {
          await widget.controller.deleteMessage(msg, forEveryone: forEveryone);
        },
        onForward: () async {
          await showGlassDialog<void>(
            context: context,
            builder: (_) => WhatsAppForwardSheet(
              chats: widget.controller.chats,
              onConfirmForward: (targets) async {
                final res = await widget.controller.forwardMessage(msg, targets);
                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(res.ok
                        ? 'Forwarded to ${res.forwardedCount} chats.'
                        : (res.error ?? 'Failed to forward message.')),
                  ),
                );
              },
            ),
          );
        },
        onCopy: () {
          Clipboard.setData(ClipboardData(text: msg.body));
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Text copied.')));
        },
        onToggleStar: () => widget.controller.toggleStar(msg),
      ),
    );
  }

  Future<void> _openImagePreview(WaMessage msg) async {
    final bytes = await widget.controller.downloadMediaLazy(msg);
    if (!mounted) return;
    if (bytes == null || bytes.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Media unavailable.')));
      return;
    }
    await showGlassDialog<void>(
      context: context,
      builder: (_) => GlassDialogShell(
        maxWidth: 520,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Image.memory(bytes, fit: BoxFit.contain),
            ),
            if (msg.caption.isNotEmpty) ...[
              const SizedBox(height: 10),
              Text(msg.caption, style: const TextStyle(color: GlassDialogTokens.textPrimary, fontSize: 13)),
            ],
          ],
        ),
      ),
    );
  }

  String _formatClock(int ts) {
    if (ts <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(ts * 1000);
    return '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
  }

  DateTime _dayOnly(int ts) {
    final dt = DateTime.fromMillisecondsSinceEpoch(ts * 1000);
    return DateTime(dt.year, dt.month, dt.day);
  }

  String _formatDatePill(DateTime day) {
    final now = widget.nowOverride ?? DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final diffDays = today.difference(day).inDays;
    if (diffDays == 0) return 'Today';
    if (diffDays == 1) return 'Yesterday';
    final month = _months[(day.month - 1).clamp(0, 11)];
    if (day.year == today.year) {
      return '${day.day} $month';
    }
    return '${day.day} $month ${day.year}';
  }

  bool _canGroupTogether(WaMessage a, WaMessage b) {
    if (a.fromMe != b.fromMe) return false;
    if (a.msgType == 'sticker' || b.msgType == 'sticker') return false;
    if (!a.fromMe && _currentChat.isGroup && a.senderJid != b.senderJid) return false;
    if (_dayOnly(a.timestamp) != _dayOnly(b.timestamp)) return false;
    return (b.timestamp - a.timestamp).abs() <= 300;
  }

  /// Builds entries in newest-to-oldest order for `ListView.builder(reverse: true)`:
  /// Index 0 is the latest message at the bottom; date pills appear after the earliest
  /// message of each day (so they visually float ABOVE that day's first message).
  List<_ChatListEntry> _buildReversedEntries(List<WaMessage> messages) {
    final entries = <_ChatListEntry>[];
    for (int i = messages.length - 1; i >= 0; i--) {
      final msg = messages[i];
      final prev = i > 0 ? messages[i - 1] : null;
      final next = i + 1 < messages.length ? messages[i + 1] : null;

      final isFirstInGroup = prev == null || !_canGroupTogether(prev, msg);
      final isLastInGroup = next == null || !_canGroupTogether(msg, next);

      entries.add(_MessageEntry(
        message: msg,
        isFirstInGroup: isFirstInGroup,
        isLastInGroup: isLastInGroup,
      ));

      final msgDay = _dayOnly(msg.timestamp);
      final prevDay = prev != null ? _dayOnly(prev.timestamp) : null;
      if (prevDay == null || prevDay != msgDay) {
        final dayKey = '${msgDay.year}-${msgDay.month}-${msgDay.day}';
        entries.add(_DatePillEntry(
          label: _formatDatePill(msgDay),
          dayKey: dayKey,
        ));
      }
    }
    entries.add(const _LoadOlderEntry());
    return entries;
  }

  Widget _buildReceiptIcon(WaMessage msg) {
    if (!msg.fromMe) return const SizedBox.shrink();
    switch (msg.status) {
      case 'read':
        return const Icon(Icons.done_all, size: 14, color: Color(0xFF7FA1C3));
      case 'delivered':
        return const Icon(Icons.done_all, size: 14, color: GlassDialogTokens.textMuted);
      default:
        return const Icon(Icons.done, size: 14, color: GlassDialogTokens.textMuted);
    }
  }

  BorderRadius _bubbleBorderRadius({
    required bool fromMe,
    required bool isFirst,
    required bool isLast,
  }) {
    const full = Radius.circular(16);
    const tight = Radius.circular(5);
    if (fromMe) {
      return BorderRadius.only(
        topLeft: full,
        bottomLeft: full,
        topRight: isFirst ? full : tight,
        bottomRight: isLast ? tight : tight,
      );
    }
    return BorderRadius.only(
      topRight: full,
      bottomRight: full,
      topLeft: isFirst ? full : tight,
      bottomLeft: isLast ? tight : tight,
    );
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final chat = _currentChat;
    final accent = Theme.of(context).colorScheme.primary;
    final typing = ctrl.typingStatusFor(chat.jid);
    final isOnline = ctrl.isChatOnline(chat.jid);
    final pinned = _pinnedMessage;
    final entries = _buildReversedEntries(ctrl.messages);

    return Scaffold(
      backgroundColor: const Color(0xFF0A0D12),
      appBar: AppBar(
        backgroundColor: GlassDialogTokens.surfaceBase,
        surfaceTintColor: Colors.transparent,
        titleSpacing: 0,
        title: Row(
          children: [
            WhatsAppAvatar(
              controller: ctrl,
              chat: chat,
              size: 36,
              showOnlineDot: true,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          chat.displayName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                        ),
                      ),
                      if (chat.excludeFromNara)
                        const Padding(
                          padding: EdgeInsets.only(left: 6),
                          child: Icon(Icons.lock_outline, size: 14, color: GlassDialogTokens.textMuted),
                        ),
                    ],
                  ),
                  if (typing != null)
                    Text(typing, style: TextStyle(fontSize: 11.5, color: accent))
                  else if (isOnline)
                    const Text('Online', style: TextStyle(fontSize: 11.5, color: Color(0xFF8FB573)))
                  else if (chat.phone.isNotEmpty)
                    Text(
                      chat.phone,
                      style: const TextStyle(fontSize: 11.5, color: GlassDialogTokens.textMuted),
                    ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            key: const ValueKey('wa_summarize_chat_btn'),
            tooltip: 'Summarize chat',
            onPressed: _loadingSummary ? null : _openSummary,
            icon: const Icon(Icons.summarize_outlined, size: 20),
          ),
          IconButton(
            key: const ValueKey('wa_smart_replies_btn'),
            tooltip: 'Nara reply drafts',
            onPressed: ctrl.loadingSmartReplies ? null : _loadSmartReplies,
            icon: const Icon(Icons.quickreply_outlined, size: 20),
          ),
          IconButton(
            key: const ValueKey('wa_chat_menu_btn'),
            tooltip: 'Chat options',
            icon: const Icon(Icons.more_vert_rounded, size: 20),
            onPressed: () async {
              final value = await showGlassOptionsSheet<String>(
                context: context,
                title: 'Chat options',
                options: [
                  GlassOptionItem<String>(
                    itemKey: const ValueKey('wa_privacy_lock_menu_item'),
                    value: 'privacy',
                    label: 'Exclude from Nara AI',
                    subtitle: chat.excludeFromNara
                        ? 'On · hidden from Nara'
                        : 'Off',
                    icon: Icons.lock_outline_rounded,
                    selected: chat.excludeFromNara,
                  ),
                  GlassOptionItem<String>(
                    value: 'pin',
                    label: 'Pin chat',
                    icon: Icons.push_pin_outlined,
                    selected: chat.pinned,
                  ),
                  GlassOptionItem<String>(
                    value: 'mute',
                    label: 'Mute notifications',
                    icon: Icons.notifications_off_outlined,
                    selected: chat.muted,
                  ),
                ],
              );
              if (value == 'privacy') {
                await ctrl.toggleChatFlag(chat, excludeFromNara: !chat.excludeFromNara);
              } else if (value == 'pin') {
                await ctrl.toggleChatFlag(chat, pinned: !chat.pinned);
              } else if (value == 'mute') {
                await ctrl.toggleChatFlag(chat, muted: !chat.muted);
              }
            },
          ),
        ],
      ),
      body: Column(
        children: [
          if (pinned != null)
            Material(
              key: const ValueKey('wa_pinned_message_banner'),
              color: GlassDialogTokens.surfaceBase,
              child: InkWell(
                onTap: () => _handlePinnedBannerTap(pinned, entries),
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                  decoration: const BoxDecoration(
                    border: Border(
                      bottom: BorderSide(color: GlassDialogTokens.hairline, width: 0.8),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.push_pin_rounded, size: 15, color: accent),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          pinned.text,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w500,
                            color: GlassDialogTokens.textPrimary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      const Icon(
                        Icons.chevron_right_rounded,
                        size: 16,
                        color: GlassDialogTokens.textMuted,
                      ),
                    ],
                  ),
                ),
              ),
            ),

          Expanded(
            child: Stack(
              children: [
                ctrl.loadingMessages && ctrl.messages.isEmpty
                    ? const WhatsAppChatShimmerSkeleton()
                    : ListView.builder(
                        key: const ValueKey('wa_messages_list_view'),
                        controller: _scrollCtrl,
                        reverse: true,
                        padding: const EdgeInsets.fromLTRB(12, 12, 12, 14),
                        itemCount: entries.length,
                        itemBuilder: (context, idx) {
                          final entry = entries[idx];
                          return switch (entry) {
                            _LoadOlderEntry() => _buildLoadOlderRow(ctrl),
                            _DatePillEntry(:final label, :final dayKey) => _buildDatePill(label, dayKey),
                            _MessageEntry(:final message, :final isFirstInGroup, :final isLastInGroup) =>
                              _buildMessageRow(
                                message,
                                accent,
                                isFirstInGroup: isFirstInGroup,
                                isLastInGroup: isLastInGroup,
                              ),
                          };
                        },
                      ),
                Positioned(
                  right: 14,
                  bottom: 12,
                  child: IgnorePointer(
                    ignoring: !_showJumpToBottom,
                    child: AnimatedOpacity(
                      duration: const Duration(milliseconds: 180),
                      curve: Curves.easeOutCubic,
                      opacity: _showJumpToBottom ? 1.0 : 0.0,
                      child: AnimatedScale(
                        duration: const Duration(milliseconds: 180),
                        curve: Curves.easeOutCubic,
                        scale: _showJumpToBottom ? 1.0 : 0.92,
                        child: Stack(
                          clipBehavior: Clip.none,
                          children: [
                            Material(
                              key: const ValueKey('wa_jump_to_bottom_btn'),
                              color: const Color(0xFF1A202C),
                              shape: CircleBorder(
                                side: BorderSide(color: Colors.white.withValues(alpha: 0.14)),
                              ),
                              elevation: 4,
                              child: InkWell(
                                customBorder: const CircleBorder(),
                                onTap: _jumpToBottom,
                                child: const SizedBox(
                                  width: 40,
                                  height: 40,
                                  child: Icon(
                                    Icons.keyboard_arrow_down_rounded,
                                    size: 22,
                                    color: GlassDialogTokens.textPrimary,
                                  ),
                                ),
                              ),
                            ),
                            if (_unseenNewCount > 0)
                              Positioned(
                                top: -6,
                                right: -2,
                                child: Container(
                                  key: const ValueKey('wa_jump_unread_badge'),
                                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                  decoration: BoxDecoration(
                                    color: accent,
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    '$_unseenNewCount',
                                    style: const TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w600,
                                      color: Color(0xFF04150E),
                                      fontFeatures: [FontFeature.tabularFigures()],
                                    ),
                                  ),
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
          ),

          // Smart Reply Draft Chips — tapping inserts into composer, NEVER auto-sends!
          if (ctrl.smartReplies.isNotEmpty)
            Container(
              key: const ValueKey('wa_smart_replies_bar'),
              height: 44,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: ctrl.smartReplies.length,
                separatorBuilder: (_, __) => const SizedBox(width: 8),
                itemBuilder: (context, i) {
                  final draft = ctrl.smartReplies[i];
                  return ActionChip(
                    key: ValueKey('wa_smart_reply_${draft.style}'),
                    label: Text(
                      '${draft.label}: ${draft.text}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onPressed: () {
                      HapticFeedback.selectionClick();
                      _composerCtrl.text = draft.text;
                      _composerCtrl.selection = TextSelection.collapsed(offset: draft.text.length);
                    },
                  );
                },
              ),
            ),

          if (ctrl.replyingTo != null || ctrl.editingMessage != null)
            Container(
              key: const ValueKey('wa_reply_edit_banner'),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: const BoxDecoration(
                color: GlassDialogTokens.surfaceBase,
                border: Border(top: BorderSide(color: GlassDialogTokens.hairline)),
              ),
              child: Row(
                children: [
                  Icon(
                    ctrl.editingMessage != null ? Icons.edit_outlined : Icons.reply_outlined,
                    size: 16,
                    color: accent,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      ctrl.editingMessage != null
                          ? 'Editing message'
                          : 'Replying to: ${ctrl.replyingTo!.body.isNotEmpty ? ctrl.replyingTo!.body : "[${ctrl.replyingTo!.msgType}]"}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12, color: GlassDialogTokens.textPrimary),
                    ),
                  ),
                  IconButton(
                    constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                    padding: EdgeInsets.zero,
                    tooltip: 'Cancel',
                    onPressed: () {
                      ctrl.setReplyingTo(null);
                      ctrl.setEditingMessage(null);
                    },
                    icon: const Icon(Icons.close, size: 16),
                  ),
                ],
              ),
            ),

          _buildComposerBar(accent),

          if (_showStickerPicker)
            WhatsAppStickerPickerPanel(
              controller: ctrl,
              onSelectSticker: _sendSelectedSticker,
            ),
        ],
      ),
    );
  }

  Widget _buildLoadOlderRow(WhatsAppController ctrl) {
    if (ctrl.loadingOlder) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Center(
          child: TextButton.icon(
            key: const ValueKey('wa_load_older_btn'),
            onPressed: null,
            icon: const SizedBox(
              key: ValueKey('wa_load_older_spinner'),
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            label: const Text('Loading older messages...', style: TextStyle(fontSize: 12)),
          ),
        ),
      );
    }
    if (ctrl.noMoreHistory) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 10),
        child: Center(
          child: Text(
            'Start of conversation',
            key: ValueKey('wa_no_more_history_label'),
            style: TextStyle(fontSize: 11.5, color: GlassDialogTokens.textMuted),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Center(
        child: TextButton(
          key: const ValueKey('wa_load_older_btn'),
          onPressed: _handleLoadOlder,
          child: const Text('Load older messages', style: TextStyle(fontSize: 12)),
        ),
      ),
    );
  }

  Widget _buildDatePill(String label, String dayKey) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Center(
        child: Container(
          key: ValueKey('wa_date_pill_$dayKey'),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          decoration: BoxDecoration(
            color: const Color(0xFF151A24),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: GlassDialogTokens.hairline, width: 0.8),
          ),
          child: Text(
            label,
            style: const TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w500,
              color: GlassDialogTokens.textMuted,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMessageRow(
    WaMessage msg,
    Color accent, {
    required bool isFirstInGroup,
    required bool isLastInGroup,
  }) {
    final isSticker = msg.msgType == 'sticker' && !msg.deletedForEveryone;
    final align = msg.fromMe ? Alignment.centerRight : Alignment.centerLeft;
    final bottomMargin = isLastInGroup ? 10.0 : 2.5;
    final highlighted = _highlightedMessageId == msg.id;

    return WhatsAppSwipeToReply(
      key: ValueKey('wa_msg_swipe_${msg.id}'),
      accentColor: accent,
      onReply: () => widget.controller.setReplyingTo(msg),
      child: Align(
        alignment: align,
        child: isSticker
            ? _buildTransparentStickerMessage(msg, accent, bottomMargin: bottomMargin)
            : _buildBubbleMessage(
                msg,
                accent,
                isFirstInGroup: isFirstInGroup,
                isLastInGroup: isLastInGroup,
                bottomMargin: bottomMargin,
                highlighted: highlighted,
              ),
      ),
    );
  }

  Widget _buildTransparentStickerMessage(
    WaMessage msg,
    Color accent, {
    required double bottomMargin,
  }) {
    final targetId = msg.stickerId.isNotEmpty ? msg.stickerId : msg.id;
    final isFav = widget.controller.isStickerFavorite(targetId);

    return GestureDetector(
      key: ValueKey('wa_msg_bubble_${msg.id}'),
      onTap: () => _toggleStickerMessageFavorite(msg),
      onLongPress: () => _openMessageActions(msg),
      child: Padding(
        key: ValueKey('wa_sticker_msg_${msg.id}'),
        padding: EdgeInsets.only(bottom: bottomMargin),
        child: Column(
          crossAxisAlignment: msg.fromMe ? CrossAxisAlignment.end : CrossAxisAlignment.start,
          children: [
            _WaStickerMessageImage(
              controller: widget.controller,
              message: msg,
            ),
            const SizedBox(height: 4),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: const Color(0xB810141C),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (isFav || msg.starred)
                    const Padding(
                      padding: EdgeInsets.only(right: 4),
                      child: Icon(Icons.star_rounded, size: 11, color: Color(0xFFD9A773)),
                    ),
                  Text(
                    _formatClock(msg.timestamp),
                    style: const TextStyle(
                      fontSize: 10,
                      color: GlassDialogTokens.textMuted,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                  if (msg.fromMe) ...[
                    const SizedBox(width: 4),
                    _buildReceiptIcon(msg),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBubbleMessage(
    WaMessage msg,
    Color accent, {
    required bool isFirstInGroup,
    required bool isLastInGroup,
    required double bottomMargin,
    required bool highlighted,
  }) {
    final bubbleColor = msg.fromMe ? accent.withValues(alpha: 0.16) : const Color(0xFF151A24);
    final radius = _bubbleBorderRadius(
      fromMe: msg.fromMe,
      isFirst: isFirstInGroup,
      isLast: isLastInGroup,
    );

    return GestureDetector(
      key: ValueKey('wa_msg_bubble_${msg.id}'),
      onLongPress: () => _openMessageActions(msg),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        constraints: const BoxConstraints(maxWidth: 312),
        margin: EdgeInsets.only(bottom: bottomMargin),
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
        decoration: BoxDecoration(
          color: bubbleColor,
          borderRadius: radius,
          border: Border.all(
            color: highlighted ? accent : GlassDialogTokens.hairline,
            width: highlighted ? 1.4 : 0.9,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_currentChat.isGroup && !msg.fromMe && isFirstInGroup && msg.senderName.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 3),
                child: Text(
                  msg.senderName,
                  style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: accent),
                ),
              ),
            if (msg.quotedId.isNotEmpty)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(bottom: 6),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.24),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  msg.quotedBody.isNotEmpty ? msg.quotedBody : 'Quoted message',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, color: GlassDialogTokens.textMuted),
                ),
              ),
            _buildMessageContent(msg, accent),
            if (msg.reactions.isNotEmpty) ...[
              const SizedBox(height: 4),
              Wrap(
                spacing: 4,
                children: [
                  for (final emoji in msg.reactions.values.toSet())
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: GlassDialogTokens.surfaceBase,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: GlassDialogTokens.hairline),
                      ),
                      child: Text(emoji, style: const TextStyle(fontSize: 12)),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 4),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (msg.starred)
                  const Padding(
                    padding: EdgeInsets.only(right: 4),
                    child: Icon(Icons.star, size: 11, color: Color(0xFFD9A773)),
                  ),
                if (msg.edited)
                  const Padding(
                    padding: EdgeInsets.only(right: 4),
                    child: Text('edited', style: TextStyle(fontSize: 10, color: GlassDialogTokens.textMuted)),
                  ),
                Text(
                  _formatClock(msg.timestamp),
                  style: const TextStyle(
                    fontSize: 10,
                    color: GlassDialogTokens.textMuted,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
                if (msg.fromMe) ...[
                  const SizedBox(width: 4),
                  _buildReceiptIcon(msg),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMessageContent(WaMessage msg, Color accent) {
    if (msg.deletedForEveryone) {
      return const Text(
        'This message was deleted',
        style: TextStyle(fontSize: 13, fontStyle: FontStyle.italic, color: GlassDialogTokens.textMuted),
      );
    }

    switch (msg.msgType) {
      case 'ptt':
      case 'audio':
        return WhatsAppVoiceNoteBubble(
          message: msg,
          transcript: widget.controller.transcriptFor(msg.id),
          isPlaying: _playingVnMessageId == msg.id,
          onPlayToggle: (speed) => _toggleVoiceNotePlay(msg, speed),
          onSpeedChanged: (speed) => _onVoiceNoteSpeedChanged(msg, speed),
          onTranscribe: () async {
            final res = await widget.controller.transcribeVoiceNote(msg);
            if (!res.ok && mounted && res.error != null) {
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.error!)));
            }
          },
        );
      case 'image':
        return InkWell(
          onTap: () => _openImagePreview(msg),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.25),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.image_outlined, size: 18, color: accent),
                    const SizedBox(width: 8),
                    const Text(
                      'Tap to view image',
                      style: TextStyle(fontSize: 13, color: GlassDialogTokens.textPrimary),
                    ),
                  ],
                ),
              ),
              if (msg.caption.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(msg.caption, style: const TextStyle(fontSize: 14, color: GlassDialogTokens.textPrimary)),
              ],
            ],
          ),
        );
      case 'document':
        return InkWell(
          onTap: () async {
            final b = await widget.controller.downloadMediaLazy(msg);
            if (!mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(b != null ? 'Document downloaded (${b.length} bytes).' : 'Failed to download document.')),
            );
          },
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.description_outlined, size: 20, color: accent),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  msg.mediaFilename.isNotEmpty ? msg.mediaFilename : 'Document',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13, color: GlassDialogTokens.textPrimary),
                ),
              ),
            ],
          ),
        );
      default:
        return Text(
          msg.body,
          style: const TextStyle(fontSize: 14, color: GlassDialogTokens.textPrimary, height: 1.35),
        );
    }
  }

  Widget _buildComposerBar(Color accent) {
    return SafeArea(
      top: false,
      bottom: !_showStickerPicker,
      child: Container(
        padding: const EdgeInsets.fromLTRB(6, 8, 8, 8),
        decoration: const BoxDecoration(
          color: GlassDialogTokens.surfaceBase,
          border: Border(top: BorderSide(color: GlassDialogTokens.hairline)),
        ),
        child: Row(
          children: [
            IconButton(
              key: const ValueKey('wa_sticker_picker_toggle_btn'),
              tooltip: _showStickerPicker ? 'Close stickers' : 'Stickers',
              onPressed: () {
                HapticFeedback.selectionClick();
                ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
                if (!_showStickerPicker) {
                  _composerFocusNode.unfocus();
                }
                setState(() => _showStickerPicker = !_showStickerPicker);
              },
              icon: Icon(
                _showStickerPicker ? Icons.keyboard_outlined : Icons.sticky_note_2_outlined,
                size: 20,
                color: _showStickerPicker ? accent : GlassDialogTokens.textMuted,
              ),
            ),
            IconButton(
              key: const ValueKey('wa_attach_pc_file_btn'),
              tooltip: 'Attach PC file',
              onPressed: _openPcFilePicker,
              icon: const Icon(Icons.attach_file, size: 20),
            ),
            Expanded(
              child: _recordingPtt
                  ? Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      decoration: BoxDecoration(
                        color: const Color(0x26F87171),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.mic, size: 16, color: Color(0xFFD16969)),
                          const SizedBox(width: 8),
                          Text(
                            'Recording voice note (${_pttSeconds}s)',
                            style: const TextStyle(fontSize: 13, color: GlassDialogTokens.textPrimary),
                          ),
                        ],
                      ),
                    )
                  : TextField(
                      key: const ValueKey('wa_composer_field'),
                      controller: _composerCtrl,
                      focusNode: _composerFocusNode,
                      minLines: 1,
                      maxLines: 4,
                      onChanged: (v) {
                        widget.controller.api.sendTyping(widget.chat.jid, v.trim().isNotEmpty);
                        setState(() {});
                      },
                      style: const TextStyle(color: GlassDialogTokens.textPrimary, fontSize: 14),
                      decoration: const InputDecoration(
                        hintText: 'Type a message',
                        isDense: true,
                        contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      ),
                    ),
            ),
            const SizedBox(width: 6),
            if (_composerCtrl.text.trim().isNotEmpty)
              IconButton.filled(
                key: const ValueKey('wa_send_btn'),
                tooltip: 'Send message',
                onPressed: _sending ? null : _sendComposer,
                icon: const Icon(Icons.send_rounded, size: 18),
              )
            else
              GestureDetector(
                key: const ValueKey('wa_ptt_hold_btn'),
                onLongPressStart: (_) => _startPttRecord(),
                onLongPressEnd: (_) => _stopPttRecordAndSend(),
                child: Container(
                  width: 42,
                  height: 42,
                  decoration: BoxDecoration(
                    color: _recordingPtt ? const Color(0xFFD16969) : accent.withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(21),
                  ),
                  child: Icon(
                    Icons.mic_none_rounded,
                    color: _recordingPtt ? Colors.white : accent,
                    size: 20,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _WaStickerMessageImage extends StatefulWidget {
  final WhatsAppController controller;
  final WaMessage message;

  const _WaStickerMessageImage({
    required this.controller,
    required this.message,
  });

  @override
  State<_WaStickerMessageImage> createState() => _WaStickerMessageImageState();
}

class _WaStickerMessageImageState extends State<_WaStickerMessageImage> {
  @override
  void initState() {
    super.initState();
    _maybeLoad();
  }

  @override
  void didUpdateWidget(covariant _WaStickerMessageImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.message.id != widget.message.id) {
      _maybeLoad();
    }
  }

  void _maybeLoad() {
    final msg = widget.message;
    final hasBytes = widget.controller.cachedMediaFor(msg.id) != null ||
        (msg.stickerId.isNotEmpty && widget.controller.cachedStickerBytes(msg.stickerId) != null);
    if (!hasBytes) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (msg.stickerId.isNotEmpty) {
          unawaited(widget.controller.downloadStickerFileLazy(msg.stickerId));
        } else {
          unawaited(widget.controller.downloadMediaLazy(msg));
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final msg = widget.message;
    final bytes = widget.controller.cachedMediaFor(msg.id) ??
        (msg.stickerId.isNotEmpty ? widget.controller.cachedStickerBytes(msg.stickerId) : null);

    if (bytes != null && bytes.isNotEmpty) {
      return Image.memory(
        bytes,
        width: 148,
        height: 148,
        fit: BoxFit.contain,
        gaplessPlayback: true,
        errorBuilder: (_, __, ___) => const SizedBox(
          width: 112,
          height: 112,
          child: Center(
            child: Icon(Icons.sticky_note_2_outlined, size: 42, color: GlassDialogTokens.textMuted),
          ),
        ),
      );
    }

    return const SizedBox(
      width: 112,
      height: 112,
      child: Center(
        child: Icon(Icons.sticky_note_2_outlined, size: 36, color: GlassDialogTokens.textMuted),
      ),
    );
  }
}
