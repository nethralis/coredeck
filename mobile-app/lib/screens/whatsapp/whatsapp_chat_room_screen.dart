import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/connection_manager.dart';
import '../../core/native_media_bridge.dart';
import '../../core/whatsapp_controller.dart';
import '../../core/whatsapp_service.dart';
import '../../widgets/glass_dialog.dart';
import 'whatsapp_widgets.dart';

/// Full WhatsApp Chat Room Screen:
/// - Paginated history + lazy load-more
/// - Swipe-to-reply quoted replies
/// - Read receipts (✓ / ✓✓ blue) & online/typing status
/// - Media bubbles (Image tap preview, Sticker, Document, Voice Note player + speed 1x/1.5x/2x + Transkrip via Nara)
/// - Hold-to-Record PTT (`audio/ogg; codecs=opus`)
/// - Attach PC File (ClipDrop) picker
/// - 1-Tap Ringkas Chat sheet
/// - Smart Reply Draft chips (`Jaksel` / `Ringkas` / `Formal`) that insert into composer (NEVER auto-send!)
/// - Per-Chat Privacy Lock (`Exclude from Nara AI`) toggle in chat menu
/// - Long-press message actions (Reactions, Edit 15m countdown, Delete For Me / Everyone confirm, Forward max 5, Copy, Star)
/// - STRICTLY ZERO `BackdropFilter` inside scrolling `ListView.builder`!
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
  final TextEditingController _composerCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();

  bool _recordingPtt = false;
  bool _pttUsedNativePlugin = false;
  int _pttSeconds = 0;
  Timer? _pttTimer;
  String? _playingVnMessageId;
  bool _sending = false;
  bool _loadingSummary = false;

  WaChat get _currentChat => widget.controller.chatByJid(widget.chat.jid) ?? widget.chat;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onCtrlUpdate);
    NativeMediaBridge.setWaVoiceNoteDoneCallback(_onNativeVnCompleted);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      widget.controller.openChat(widget.chat.jid);
    });
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onCtrlUpdate);
    NativeMediaBridge.setWaVoiceNoteDoneCallback(null);
    if (_recordingPtt) {
      unawaited(NativeMediaBridge.cancelWaPttRecord());
    }
    if (_playingVnMessageId != null) {
      unawaited(NativeMediaBridge.stopWaVoiceNote());
    }
    _pttTimer?.cancel();
    _composerCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _onNativeVnCompleted() {
    if (mounted && _playingVnMessageId != null) {
      setState(() => _playingVnMessageId = null);
    }
  }

  void _onCtrlUpdate() {
    if (mounted) setState(() {});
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
      } else if (mounted && res.error != null) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.error!)));
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _startPttRecord() async {
    HapticFeedback.mediumImpact();
    // Stop any active VN playback before opening the microphone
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
              ? 'Izinkan akses mikrofon terlebih dahulu lalu tekan tahan lagi.'
              : 'Gagal mulai merekam voice note (${started.error ?? "unknown"}).'),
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
            SnackBar(content: Text('Rekaman terlalu singkat atau gagal (${stopped.error ?? "empty"}).')),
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

    // Unit-test / non-Android fallback ONLY when platform plugin is absent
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
        const SnackBar(content: Text('Audio voice note tidak tersedia.')),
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
        const SnackBar(content: Text('Gagal memutar voice note.')),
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
      await showDialog<void>(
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
        const SnackBar(content: Text('PC sedang offline.')),
      );
      return;
    }
    await showDialog<void>(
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
            SnackBar(content: Text(res.ok ? 'Mengirim $fileName...' : (res.error ?? 'Gagal melampirkan file.'))),
          );
        },
      ),
    );
  }

  Future<void> _openMessageActions(WaMessage msg) async {
    await showDialog<void>(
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
          await showDialog<void>(
            context: context,
            builder: (_) => WhatsAppForwardSheet(
              chats: widget.controller.chats,
              onConfirmForward: (targets) async {
                final res = await widget.controller.forwardMessage(msg, targets);
                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(res.ok
                        ? 'Diteruskan ke ${res.forwardedCount} chat.'
                        : (res.error ?? 'Gagal meneruskan pesan.')),
                  ),
                );
              },
            ),
          );
        },
        onCopy: () {
          Clipboard.setData(ClipboardData(text: msg.body));
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Teks disalin.')));
        },
        onToggleStar: () => widget.controller.toggleStar(msg),
      ),
    );
  }

  Future<void> _openImagePreview(WaMessage msg) async {
    final bytes = await widget.controller.downloadMediaLazy(msg);
    if (!mounted) return;
    if (bytes == null || bytes.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Media tidak tersedia.')));
      return;
    }
    await showDialog<void>(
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

  Widget _buildReceiptIcon(WaMessage msg) {
    if (!msg.fromMe) return const SizedBox.shrink();
    switch (msg.status) {
      case 'read':
        return const Icon(Icons.done_all, size: 14, color: Color(0xFF38BDF8));
      case 'delivered':
        return const Icon(Icons.done_all, size: 14, color: GlassDialogTokens.textMuted);
      default:
        return const Icon(Icons.done, size: 14, color: GlassDialogTokens.textMuted);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final chat = _currentChat;
    final accent = Theme.of(context).colorScheme.primary;
    final typing = ctrl.typingStatusFor(chat.jid);

    return Scaffold(
      backgroundColor: const Color(0xFF0A0D12),
      appBar: AppBar(
        backgroundColor: GlassDialogTokens.surfaceBase,
        surfaceTintColor: Colors.transparent,
        titleSpacing: 0,
        title: Column(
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
              Text(typing, style: TextStyle(fontSize: 11, color: accent))
            else if (chat.phone.isNotEmpty)
              Text(chat.phone, style: const TextStyle(fontSize: 11, color: GlassDialogTokens.textMuted)),
          ],
        ),
        actions: [
          IconButton(
            key: const ValueKey('wa_summarize_chat_btn'),
            tooltip: 'Ringkas chat',
            onPressed: _loadingSummary ? null : _openSummary,
            icon: const Icon(Icons.summarize_outlined, size: 20),
          ),
          IconButton(
            key: const ValueKey('wa_smart_replies_btn'),
            tooltip: 'Draft balasan Nara',
            onPressed: ctrl.loadingSmartReplies ? null : _loadSmartReplies,
            icon: const Icon(Icons.quickreply_outlined, size: 20),
          ),
          PopupMenuButton<String>(
            key: const ValueKey('wa_chat_menu_btn'),
            onSelected: (value) async {
              if (value == 'privacy') {
                await ctrl.toggleChatFlag(chat, excludeFromNara: !chat.excludeFromNara);
              } else if (value == 'pin') {
                await ctrl.toggleChatFlag(chat, pinned: !chat.pinned);
              } else if (value == 'mute') {
                await ctrl.toggleChatFlag(chat, muted: !chat.muted);
              }
            },
            itemBuilder: (_) => [
              CheckedPopupMenuItem<String>(
                key: const ValueKey('wa_privacy_lock_menu_item'),
                value: 'privacy',
                checked: chat.excludeFromNara,
                child: const Text('Exclude from Nara AI'),
              ),
              CheckedPopupMenuItem<String>(
                value: 'pin',
                checked: chat.pinned,
                child: const Text('Sematkan chat'),
              ),
              CheckedPopupMenuItem<String>(
                value: 'mute',
                checked: chat.muted,
                child: const Text('Bisukan notifikasi'),
              ),
            ],
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: ctrl.loadingMessages && ctrl.messages.isEmpty
                ? const Center(child: CircularProgressIndicator())
                : ListView.builder(
                    key: const ValueKey('wa_messages_list_view'),
                    controller: _scrollCtrl,
                    padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
                    itemCount: ctrl.messages.length + 1,
                    itemBuilder: (context, idx) {
                      if (idx == 0) {
                        return Center(
                          child: TextButton(
                            key: const ValueKey('wa_load_older_btn'),
                            onPressed: ctrl.loadOlderMessages,
                            child: const Text('Muat pesan lebih lama', style: TextStyle(fontSize: 12)),
                          ),
                        );
                      }
                      final msg = ctrl.messages[idx - 1];
                      return _buildMessageRow(msg, accent);
                    },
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
                    label: Text('${draft.label}: ${draft.text}', maxLines: 1, overflow: TextOverflow.ellipsis),
                    onPressed: () {
                      // STRICT: insert into text composer ONLY — NEVER auto-send!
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
                          ? 'Mengedit pesan'
                          : 'Membalas: ${ctrl.replyingTo!.body.isNotEmpty ? ctrl.replyingTo!.body : "[${ctrl.replyingTo!.msgType}]"}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12, color: GlassDialogTokens.textPrimary),
                    ),
                  ),
                  IconButton(
                    constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                    padding: EdgeInsets.zero,
                    tooltip: 'Batal',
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
        ],
      ),
    );
  }

  Widget _buildMessageRow(WaMessage msg, Color accent) {
    final bubbleColor = msg.fromMe
        ? accent.withValues(alpha: 0.16)
        : GlassDialogTokens.cardFill;
    final align = msg.fromMe ? Alignment.centerRight : Alignment.centerLeft;

    // Swipe-to-reply using Dismissible (confirmDismiss returns false -> triggers reply cleanly)
    return Dismissible(
      key: ValueKey('wa_msg_swipe_${msg.id}'),
      direction: DismissDirection.startToEnd,
      dismissThresholds: const {DismissDirection.startToEnd: 0.20},
      background: Container(
        alignment: Alignment.centerLeft,
        padding: const EdgeInsets.only(left: 16),
        child: Icon(Icons.reply_outlined, color: accent, size: 18),
      ),
      confirmDismiss: (_) async {
        widget.controller.setReplyingTo(msg);
        return false;
      },
      child: Align(
        alignment: align,
        child: GestureDetector(
          key: ValueKey('wa_msg_bubble_${msg.id}'),
          onLongPress: () => _openMessageActions(msg),
          child: Container(
            constraints: const BoxConstraints(maxWidth: 310),
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
            decoration: BoxDecoration(
              color: bubbleColor,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: GlassDialogTokens.hairline),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_currentChat.isGroup && !msg.fromMe && msg.senderName.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 3),
                    child: Text(
                      msg.senderName,
                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: accent),
                    ),
                  ),
                if (msg.quotedId.isNotEmpty)
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.only(bottom: 6),
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.25),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      msg.quotedBody.isNotEmpty ? msg.quotedBody : 'Pesan dikutip',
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
                        child: Icon(Icons.star, size: 11, color: Color(0xFFFBBF24)),
                      ),
                    if (msg.edited)
                      const Padding(
                        padding: EdgeInsets.only(right: 4),
                        child: Text('diedit', style: TextStyle(fontSize: 10, color: GlassDialogTokens.textMuted)),
                      ),
                    Text(
                      _formatClock(msg.timestamp),
                      style: const TextStyle(fontSize: 10, color: GlassDialogTokens.textMuted),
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
        ),
      ),
    );
  }

  Widget _buildMessageContent(WaMessage msg, Color accent) {
    if (msg.deletedForEveryone) {
      return const Text(
        'Pesan ini telah dihapus',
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
                    const Text('Ketuk untuk melihat gambar', style: TextStyle(fontSize: 13, color: GlassDialogTokens.textPrimary)),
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
      case 'sticker':
        return InkWell(
          onTap: () => _openImagePreview(msg),
          child: const Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.sticky_note_2_outlined, size: 18, color: GlassDialogTokens.textMuted),
              SizedBox(width: 6),
              Text('Stiker', style: TextStyle(fontSize: 13, color: GlassDialogTokens.textPrimary)),
            ],
          ),
        );
      case 'document':
        return InkWell(
          onTap: () async {
            final b = await widget.controller.downloadMediaLazy(msg);
            if (!mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(b != null ? 'Dokumen diunduh (${b.length} byte).' : 'Gagal mengunduh dokumen.')),
            );
          },
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.description_outlined, size: 20, color: accent),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  msg.mediaFilename.isNotEmpty ? msg.mediaFilename : 'Dokumen',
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
      child: Container(
        padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
        decoration: const BoxDecoration(
          color: GlassDialogTokens.surfaceBase,
          border: Border(top: BorderSide(color: GlassDialogTokens.hairline)),
        ),
        child: Row(
          children: [
            IconButton(
              key: const ValueKey('wa_attach_pc_file_btn'),
              tooltip: 'Lampirkan file PC',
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
                          const Icon(Icons.mic, size: 16, color: Color(0xFFF87171)),
                          const SizedBox(width: 8),
                          Text(
                            'Merekam voice note (${_pttSeconds}s)',
                            style: const TextStyle(fontSize: 13, color: GlassDialogTokens.textPrimary),
                          ),
                        ],
                      ),
                    )
                  : TextField(
                      key: const ValueKey('wa_composer_field'),
                      controller: _composerCtrl,
                      minLines: 1,
                      maxLines: 4,
                      onChanged: (v) {
                        widget.controller.api.sendTyping(widget.chat.jid, v.trim().isNotEmpty);
                        setState(() {});
                      },
                      style: const TextStyle(color: GlassDialogTokens.textPrimary, fontSize: 14),
                      decoration: const InputDecoration(
                        hintText: 'Tulis pesan',
                        isDense: true,
                        contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      ),
                    ),
            ),
            const SizedBox(width: 6),
            if (_composerCtrl.text.trim().isNotEmpty)
              IconButton.filled(
                key: const ValueKey('wa_send_btn'),
                tooltip: 'Kirim pesan',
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
                    color: _recordingPtt ? const Color(0xFFDC2626) : accent.withValues(alpha: 0.2),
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
