import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_tts/flutter_tts.dart';

import '../../core/clipdrop_service.dart';
import '../../core/connection_manager.dart';
import '../../core/whatsapp_controller.dart';
import '../../core/whatsapp_service.dart';
import '../../widgets/glass_dialog.dart';
import '../../widgets/tactile_press.dart';

/// Explicit Nara Confirmation Card for WhatsApp draft sends (Edit / Confirm Send / Cancel).
/// NEVER auto-sends.
class WhatsAppNaraConfirmCard extends StatefulWidget {
  final WaPendingSendAction pending;
  final Future<void> Function(String finalText) onConfirm;
  final VoidCallback onCancel;

  const WhatsAppNaraConfirmCard({
    super.key,
    required this.pending,
    required this.onConfirm,
    required this.onCancel,
  });

  @override
  State<WhatsAppNaraConfirmCard> createState() => _WhatsAppNaraConfirmCardState();
}

class _WhatsAppNaraConfirmCardState extends State<WhatsAppNaraConfirmCard> {
  late final TextEditingController _textCtrl = TextEditingController(text: widget.pending.text);
  bool _editing = false;
  bool _sending = false;

  @override
  void dispose() {
    _textCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return Container(
      key: const ValueKey('wa_nara_confirm_card'),
      margin: const EdgeInsets.all(12),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: GlassDialogTokens.surfaceBase,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: GlassDialogTokens.hairline),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.send_outlined, size: 18, color: accent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Confirm send to ${widget.pending.contactName}',
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: GlassDialogTokens.textPrimary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (_editing)
            TextField(
              key: const ValueKey('wa_confirm_edit_field'),
              controller: _textCtrl,
              maxLines: 3,
              style: const TextStyle(color: GlassDialogTokens.textPrimary, fontSize: 14),
              decoration: const InputDecoration(labelText: 'Message'),
            )
          else
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: GlassDialogTokens.cardFill,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: GlassDialogTokens.hairline),
              ),
              child: Text(
                _textCtrl.text,
                style: const TextStyle(color: GlassDialogTokens.textPrimary, fontSize: 14),
              ),
            ),
          const SizedBox(height: 12),
          Row(
            children: [
              TextButton(
                key: const ValueKey('wa_confirm_cancel_btn'),
                onPressed: _sending ? null : widget.onCancel,
                child: const Text('Cancel'),
              ),
              TextButton(
                key: const ValueKey('wa_confirm_edit_btn'),
                onPressed: _sending ? null : () => setState(() => _editing = !_editing),
                child: Text(_editing ? 'Done' : 'Edit'),
              ),
              const Spacer(),
              FilledButton(
                key: const ValueKey('wa_confirm_send_btn'),
                onPressed: _sending
                    ? null
                    : () async {
                        final txt = _textCtrl.text.trim();
                        if (txt.isEmpty) return;
                        setState(() => _sending = true);
                        try {
                          await widget.onConfirm(txt);
                        } finally {
                          if (mounted) setState(() => _sending = false);
                        }
                      },
                child: Text(_sending ? 'Sending...' : 'Confirm send'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 1-Tap Ringkas Chat modal sheet (structured summary, action items, extracted links).
class WhatsAppSummarySheet extends StatelessWidget {
  final WaChatSummary summary;

  const WhatsAppSummarySheet({super.key, required this.summary});

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return GlassDialogShell(
      maxWidth: 480,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.summarize_outlined, size: 20, color: accent),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Summary: ${summary.chatName}',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: GlassDialogTokens.textPrimary,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                IconButton(
                  tooltip: 'Close',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close, size: 18),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (!summary.ok)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: const Color(0x26F87171),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: const Color(0x66F87171)),
                ),
                child: Text(
                  summary.error ?? 'Failed to summarize chat.',
                  style: const TextStyle(color: GlassDialogTokens.textPrimary, fontSize: 13),
                ),
              )
            else ...[
              Text(
                summary.summary,
                style: const TextStyle(color: GlassDialogTokens.textPrimary, fontSize: 14, height: 1.45),
              ),
              if (summary.actionItems.isNotEmpty) ...[
                const SizedBox(height: 16),
                const Text(
                  'Action items',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: GlassDialogTokens.textMuted),
                ),
                const SizedBox(height: 8),
                for (final item in summary.actionItems)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.check_circle_outline, size: 16, color: accent),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            item,
                            style: const TextStyle(color: GlassDialogTokens.textPrimary, fontSize: 13),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
              if (summary.links.isNotEmpty) ...[
                const SizedBox(height: 16),
                const Text(
                  'Extracted links',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: GlassDialogTokens.textMuted),
                ),
                const SizedBox(height: 8),
                for (final link in summary.links)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: InkWell(
                      onTap: () {
                        Clipboard.setData(ClipboardData(text: link));
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Link copied.')),
                        );
                      },
                      child: Text(
                        link,
                        style: TextStyle(color: accent, fontSize: 13, decoration: TextDecoration.underline),
                      ),
                    ),
                  ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

/// Daily Unread Digest sheet with skipped Privacy Lock count and TTS playback.
class WhatsAppUnreadDigestSheet extends StatefulWidget {
  final WaUnreadDigest digest;

  const WhatsAppUnreadDigestSheet({super.key, required this.digest});

  @override
  State<WhatsAppUnreadDigestSheet> createState() => _WhatsAppUnreadDigestSheetState();
}

class _WhatsAppUnreadDigestSheetState extends State<WhatsAppUnreadDigestSheet> {
  final FlutterTts _tts = FlutterTts();
  bool _speaking = false;

  Future<void> _toggleSpeak() async {
    if (_speaking) {
      await _tts.stop();
      if (mounted) setState(() => _speaking = false);
      return;
    }
    final text = widget.digest.spokenText.isNotEmpty ? widget.digest.spokenText : widget.digest.summary;
    if (text.isEmpty) return;
    setState(() => _speaking = true);
    try {
      await _tts.setLanguage('id-ID');
      _tts.setCompletionHandler(() {
        if (mounted) setState(() => _speaking = false);
      });
      await _tts.speak(text);
    } catch (_) {
      if (mounted) setState(() => _speaking = false);
    }
  }

  @override
  void dispose() {
    _tts.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return GlassDialogShell(
      maxWidth: 480,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.mark_chat_unread_outlined, size: 20, color: accent),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'Unread digest',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: GlassDialogTokens.textPrimary),
                  ),
                ),
                IconButton(
                  key: const ValueKey('wa_digest_tts_btn'),
                  tooltip: _speaking ? 'Stop reading' : 'Read aloud',
                  onPressed: _toggleSpeak,
                  icon: Icon(_speaking ? Icons.stop_circle_outlined : Icons.volume_up_outlined, color: accent),
                ),
                IconButton(
                  tooltip: 'Close',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close, size: 18),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              widget.digest.summary.isNotEmpty ? widget.digest.summary : 'All messages are read.',
              style: const TextStyle(color: GlassDialogTokens.textPrimary, fontSize: 14, height: 1.45),
            ),
            if (widget.digest.skippedPrivacyCount > 0) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  const Icon(Icons.lock_outline, size: 14, color: GlassDialogTokens.textMuted),
                  const SizedBox(width: 6),
                  Text(
                    '${widget.digest.skippedPrivacyCount} chats excluded from Nara AI skipped.',
                    style: const TextStyle(fontSize: 12, color: GlassDialogTokens.textMuted),
                  ),
                ],
              ),
            ],
            if (widget.digest.items.isNotEmpty) ...[
              const SizedBox(height: 16),
              for (final item in widget.digest.items)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: GlassDialogTokens.cardFill,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: GlassDialogTokens.hairline),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              item.chatName,
                              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: GlassDialogTokens.textPrimary),
                            ),
                          ),
                          Text(
                            '${item.unreadCount} new',
                            style: TextStyle(fontSize: 12, color: accent),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        item.summary,
                        style: const TextStyle(fontSize: 13, color: GlassDialogTokens.textMuted),
                      ),
                    ],
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Forward target picker enforcing WhatsApp anti-ban limit of strictly max 5 chats.
class WhatsAppForwardSheet extends StatefulWidget {
  final List<WaChat> chats;
  final Future<void> Function(List<String> selectedJids) onConfirmForward;

  const WhatsAppForwardSheet({
    super.key,
    required this.chats,
    required this.onConfirmForward,
  });

  @override
  State<WhatsAppForwardSheet> createState() => _WhatsAppForwardSheetState();
}

class _WhatsAppForwardSheetState extends State<WhatsAppForwardSheet> {
  final Set<String> _selected = {};
  bool _submitting = false;

  void _toggle(String jid) {
    setState(() {
      if (_selected.contains(jid)) {
        _selected.remove(jid);
      } else if (_selected.length < WhatsAppController.maxForwardTargets) {
        _selected.add(jid);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final limitReached = _selected.length >= WhatsAppController.maxForwardTargets;
    return GlassDialogShell(
      maxWidth: 460,
      child: Material(
        type: MaterialType.transparency,
        child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Forward message',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: GlassDialogTokens.textPrimary),
                ),
              ),
              Text(
                '${_selected.length}/${WhatsAppController.maxForwardTargets}',
                key: const ValueKey('wa_forward_counter'),
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: GlassDialogTokens.textMuted,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          if (limitReached) ...[
            const SizedBox(height: 6),
            const Text(
              'Maximum 5 chats selected.',
              style: TextStyle(fontSize: 12, color: Color(0xFFD9A773)),
            ),
          ],
          const SizedBox(height: 12),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 360),
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: widget.chats.length,
              itemBuilder: (context, i) {
                final c = widget.chats[i];
                final checked = _selected.contains(c.jid);
                final disabled = !checked && limitReached;
                return CheckboxListTile(
                  key: ValueKey('wa_fwd_chat_${c.jid}'),
                  dense: true,
                  visualDensity: VisualDensity.compact,
                  value: checked,
                  onChanged: disabled
                      ? null
                      : (_) {
                          HapticFeedback.selectionClick();
                          _toggle(c.jid);
                        },
                  title: Text(
                    c.displayName,
                    style: TextStyle(
                      color: disabled ? GlassDialogTokens.textMuted : GlassDialogTokens.textPrimary,
                      fontSize: 14,
                    ),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: _submitting ? null : () => Navigator.of(context).pop(),
                child: const Text('Cancel'),
              ),
              const SizedBox(width: 8),
              FilledButton(
                key: const ValueKey('wa_forward_submit_btn'),
                onPressed: _selected.isEmpty || _submitting
                    ? null
                    : () async {
                        setState(() => _submitting = true);
                        try {
                          await widget.onConfirmForward(_selected.toList());
                          if (context.mounted) Navigator.of(context).pop();
                        } finally {
                          if (mounted) setState(() => _submitting = false);
                        }
                      },
                child: Text(_submitting ? 'Sending...' : 'Forward (${_selected.length})'),
              ),
            ],
          ),
        ],
      ),
      ),
    );
  }
}

/// Long-press message actions modal: Quick Emoji Reactions, Edit (strictly 15m live countdown),
/// Delete (For Me / For Everyone with confirmation), Forward (max 5), Copy, Star.
class WhatsAppMessageActionsSheet extends StatefulWidget {
  final WaMessage message;
  final DateTime? nowOverride;
  final void Function(String emoji) onReact;
  final VoidCallback onReply;
  final VoidCallback onEdit;
  final Future<void> Function(bool forEveryone) onDelete;
  final VoidCallback onForward;
  final VoidCallback onCopy;
  final VoidCallback onToggleStar;

  const WhatsAppMessageActionsSheet({
    super.key,
    required this.message,
    this.nowOverride,
    required this.onReact,
    required this.onReply,
    required this.onEdit,
    required this.onDelete,
    required this.onForward,
    required this.onCopy,
    required this.onToggleStar,
  });

  @override
  State<WhatsAppMessageActionsSheet> createState() => _WhatsAppMessageActionsSheetState();
}

class _WhatsAppMessageActionsSheetState extends State<WhatsAppMessageActionsSheet> {
  static const _quickEmojis = ['👍', '❤️', '😂', '😮', '😢', '🙏'];
  Timer? _countdownTimer;
  late int _editRemainSec;
  bool _confirmingDelete = false;

  @override
  void initState() {
    super.initState();
    _editRemainSec = widget.message.editRemainingSeconds(widget.nowOverride);
    if (_editRemainSec > 0 && widget.nowOverride == null) {
      _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        final next = widget.message.editRemainingSeconds();
        if (next != _editRemainSec) {
          setState(() => _editRemainSec = next);
        }
        if (next <= 0) _countdownTimer?.cancel();
      });
    }
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    super.dispose();
  }

  String _fmtCountdown(int sec) {
    final m = (sec ~/ 60).toString().padLeft(2, '0');
    final s = (sec % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final canEdit = _editRemainSec > 0;
    return GlassDialogShell(
      maxWidth: 420,
      child: Material(
        type: MaterialType.transparency,
        child: _confirmingDelete ? _buildDeleteConfirm(context) : _buildActions(context, canEdit),
      ),
    );
  }

  Widget _buildDeleteConfirm(BuildContext context) {
    return Column(
      key: const ValueKey('wa_delete_confirm_panel'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Delete message',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: GlassDialogTokens.textPrimary),
        ),
        const SizedBox(height: 8),
        const Text(
          'Delete this message only on this device or for everyone in the chat?',
          style: TextStyle(fontSize: 13, color: GlassDialogTokens.textMuted),
        ),
        const SizedBox(height: 16),
        SizedBox(
          width: double.infinity,
          child: Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 8,
            children: [
              TextButton(
                onPressed: () => setState(() => _confirmingDelete = false),
                child: const Text('Cancel'),
              ),
              OutlinedButton(
                key: const ValueKey('wa_delete_for_me_btn'),
                onPressed: () async {
                  Navigator.of(context).pop();
                  await widget.onDelete(false);
                },
                child: const Text('Delete for me'),
              ),
              if (widget.message.fromMe)
                FilledButton(
                  key: const ValueKey('wa_delete_for_everyone_btn'),
                  style: FilledButton.styleFrom(backgroundColor: const Color(0xFFD16969)),
                  onPressed: () async {
                    Navigator.of(context).pop();
                    await widget.onDelete(true);
                  },
                  child: const Text('Delete for everyone'),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildActions(BuildContext context, bool canEdit) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            for (final emoji in _quickEmojis)
              InkWell(
                borderRadius: BorderRadius.circular(20),
                onTap: () {
                  Navigator.of(context).pop();
                  widget.onReact(emoji);
                },
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Text(emoji, style: const TextStyle(fontSize: 22)),
                ),
              ),
          ],
        ),
        const Divider(height: 16),
        ListTile(
          dense: true,
          leading: const Icon(Icons.reply_outlined),
          title: const Text('Reply'),
          onTap: () {
            Navigator.of(context).pop();
            widget.onReply();
          },
        ),
        if (widget.message.fromMe && widget.message.msgType == 'text')
          ListTile(
            key: const ValueKey('wa_action_edit_tile'),
            dense: true,
            enabled: canEdit,
            leading: const Icon(Icons.edit_outlined),
            title: Text(canEdit ? 'Edit message (${_fmtCountdown(_editRemainSec)})' : 'Edit expired (15m limit)'),
            onTap: canEdit
                ? () {
                    Navigator.of(context).pop();
                    widget.onEdit();
                  }
                : null,
          ),
        ListTile(
          key: const ValueKey('wa_action_forward_tile'),
          dense: true,
          leading: const Icon(Icons.forward_outlined),
          title: const Text('Forward (max 5 chats)'),
          onTap: () {
            Navigator.of(context).pop();
            widget.onForward();
          },
        ),
        ListTile(
          dense: true,
          leading: Icon(widget.message.starred ? Icons.star : Icons.star_border),
          title: Text(widget.message.starred ? 'Unstar message' : 'Star message'),
          onTap: () {
            Navigator.of(context).pop();
            widget.onToggleStar();
          },
        ),
        if (widget.message.body.isNotEmpty)
          ListTile(
            dense: true,
            leading: const Icon(Icons.copy_outlined),
            title: const Text('Copy text'),
            onTap: () {
              Navigator.of(context).pop();
              widget.onCopy();
            },
          ),
        ListTile(
          key: const ValueKey('wa_action_delete_tile'),
          dense: true,
          leading: const Icon(Icons.delete_outline, color: Color(0xFFD16969)),
          title: const Text('Delete message', style: TextStyle(color: Color(0xFFD16969))),
          onTap: () => setState(() => _confirmingDelete = true),
        ),
      ],
    );
  }
}

/// Voice Note player bubble with waveform bars, real playback toggle, live speed toggle (1x / 1.5x / 2x), and "Transkrip via Nara".
class WhatsAppVoiceNoteBubble extends StatefulWidget {
  final WaMessage message;
  final String? transcript;
  final bool isPlaying;
  final Future<void> Function() onTranscribe;
  final Future<void> Function(double speed) onPlayToggle;
  final Future<void> Function(double speed)? onSpeedChanged;

  const WhatsAppVoiceNoteBubble({
    super.key,
    required this.message,
    this.transcript,
    this.isPlaying = false,
    required this.onTranscribe,
    required this.onPlayToggle,
    this.onSpeedChanged,
  });

  @override
  State<WhatsAppVoiceNoteBubble> createState() => _WhatsAppVoiceNoteBubbleState();
}

class _WhatsAppVoiceNoteBubbleState extends State<WhatsAppVoiceNoteBubble> {
  static const _speeds = [1.0, 1.5, 2.0];
  int _speedIdx = 0;
  bool _transcribing = false;

  String _fmtDuration(int sec) {
    final m = (sec ~/ 60).toString().padLeft(1, '0');
    final s = (sec % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    final speed = _speeds[_speedIdx];
    final speedLabel = speed == 1.0 ? '1x' : (speed == 1.5 ? '1.5x' : '2x');
    final playing = widget.isPlaying;
    final bars = const [6.0, 12.0, 18.0, 10.0, 20.0, 14.0, 8.0, 16.0, 19.0, 11.0, 15.0, 7.0, 13.0, 9.0];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              key: ValueKey('wa_vn_play_${widget.message.id}'),
              constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
              padding: EdgeInsets.zero,
              tooltip: playing ? 'Stop voice note' : 'Play voice note',
              onPressed: () => widget.onPlayToggle(speed),
              icon: Icon(playing ? Icons.stop_circle : Icons.play_circle_filled, color: accent, size: 30),
            ),
            const SizedBox(width: 6),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                for (final h in bars)
                  Container(
                    width: 3,
                    height: h,
                    margin: const EdgeInsets.symmetric(horizontal: 1.5),
                    decoration: BoxDecoration(
                      color: accent.withValues(alpha: playing ? 0.9 : 0.45),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
              ],
            ),
            const SizedBox(width: 8),
            Text(
              _fmtDuration(widget.message.mediaDurationSec),
              style: const TextStyle(fontSize: 11, color: GlassDialogTokens.textMuted),
            ),
            const SizedBox(width: 6),
            InkWell(
              key: ValueKey('wa_vn_speed_${widget.message.id}'),
              borderRadius: BorderRadius.circular(8),
              onTap: () {
                setState(() => _speedIdx = (_speedIdx + 1) % _speeds.length);
                final nextSpeed = _speeds[_speedIdx];
                if (playing) {
                  widget.onSpeedChanged?.call(nextSpeed);
                }
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: GlassDialogTokens.cardFill,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: GlassDialogTokens.hairline),
                ),
                child: Text(
                  speedLabel,
                  style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: GlassDialogTokens.textPrimary),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (widget.transcript != null && widget.transcript!.isNotEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: GlassDialogTokens.cardFill,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: GlassDialogTokens.hairline),
            ),
            child: Text(
              widget.transcript!,
              style: const TextStyle(fontSize: 12, color: GlassDialogTokens.textPrimary),
            ),
          )
        else
          TextButton.icon(
            key: ValueKey('wa_vn_transcribe_${widget.message.id}'),
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              minimumSize: const Size(0, 28),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: _transcribing
                ? null
                : () async {
                    setState(() => _transcribing = true);
                    try {
                      await widget.onTranscribe();
                    } finally {
                      if (mounted) setState(() => _transcribing = false);
                    }
                  },
            icon: const Icon(Icons.subtitles_outlined, size: 14),
            label: Text(_transcribing ? 'Transcribing...' : 'Transcribe with Nara', style: const TextStyle(fontSize: 12)),
          ),
      ],
    );
  }
}

/// ClipDrop PC File Picker sheet so users can attach any safe PC file to a WhatsApp chat.
class WhatsAppPcFilePickerSheet extends StatefulWidget {
  final ConnectionManager connectionManager;
  final Future<void> Function(String root, String relativePath, String fileName) onSelectFile;

  const WhatsAppPcFilePickerSheet({
    super.key,
    required this.connectionManager,
    required this.onSelectFile,
  });

  @override
  State<WhatsAppPcFilePickerSheet> createState() => _WhatsAppPcFilePickerSheetState();
}

class _WhatsAppPcFilePickerSheetState extends State<WhatsAppPcFilePickerSheet> {
  late final ClipDropService _clipDrop = ClipDropService(widget.connectionManager);
  String _root = 'downloads';
  String _subPath = '';
  bool _loading = true;
  List<Map<String, dynamic>> _entries = const [];
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final base = widget.connectionManager.status.activeBaseUrl;
      final creds = widget.connectionManager.credentials;
      if (base == null || creds == null) {
        setState(() {
          _error = 'PC is offline.';
          _loading = false;
        });
        return;
      }
      final q = '/api/v1/files/browse?root=${Uri.encodeQueryComponent(_root)}&path=${Uri.encodeQueryComponent(_subPath)}&limit=40';
      final resp = await widget.connectionManager.apiClient.signedGet(
        baseUrl: base,
        pathAndQuery: q,
        creds: creds,
      );
      final raw = resp['entries'];
      if (!mounted) return;
      setState(() {
        _entries = raw is List ? raw.whereType<Map<String, dynamic>>().toList() : const [];
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    // Keep clipDrop reference warm for ClipDrop shared folder compatibility
    final _ = _clipDrop;
    const roots = [('downloads', 'Downloads'), ('documents', 'Documents'), ('pictures', 'Pictures'), ('desktop', 'Desktop'), ('coredeck', 'CoreDeck')];
    return GlassDialogShell(
      maxWidth: 480,
      child: Material(
        type: MaterialType.transparency,
        child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Attach PC file',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: GlassDialogTokens.textPrimary),
                ),
              ),
              IconButton(
                tooltip: 'Close',
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close, size: 18),
              ),
            ],
          ),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final r in roots)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ChoiceChip(
                      label: Text(r.$2),
                      selected: _root == r.$1,
                      onSelected: (_) {
                        HapticFeedback.selectionClick();
                        _root = r.$1;
                        _subPath = '';
                        _load();
                      },
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          if (_loading)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (_error != null)
            Text(_error!, style: const TextStyle(color: Color(0xFFD16969), fontSize: 13))
          else
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 300),
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: _entries.length,
                itemBuilder: (context, idx) {
                  final e = _entries[idx];
                  final isDir = e['isDirectory'] == true;
                  final name = (e['name'] ?? '').toString();
                  final rel = (e['relativePath'] ?? name).toString();
                  return ListTile(
                    dense: true,
                    leading: Icon(isDir ? Icons.folder_outlined : Icons.insert_drive_file_outlined, size: 18),
                    title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
                    onTap: () async {
                      if (isDir) {
                        _subPath = rel;
                        await _load();
                      } else {
                        Navigator.of(context).pop();
                        await widget.onSelectFile(_root, rel, name);
                      }
                    },
                  );
                },
              ),
            ),
        ],
      ),
      ),
    );
  }
}

/// Circular WhatsApp profile avatar with lazy HTTP fetch, in-memory LRU/negative cache,
/// tasteful monogram initials fallback, and real-state online dot indicator.
class WhatsAppAvatar extends StatefulWidget {
  final WhatsAppController controller;
  final WaChat chat;
  final double size;
  final bool showOnlineDot;

  const WhatsAppAvatar({
    super.key,
    required this.controller,
    required this.chat,
    this.size = 48,
    this.showOnlineDot = true,
  });

  @override
  State<WhatsAppAvatar> createState() => _WhatsAppAvatarState();
}

class _WhatsAppAvatarState extends State<WhatsAppAvatar> {
  static const List<Color> _monogramPalette = [
    Color(0xFF1E3A5F),
    Color(0xFF1E463A),
    Color(0xFF3E2D5A),
    Color(0xFF4A3524),
    Color(0xFF23414A),
    Color(0xFF472A3E),
  ];

  @override
  void initState() {
    super.initState();
    _maybeLoadAvatar();
  }

  @override
  void didUpdateWidget(covariant WhatsAppAvatar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.chat.jid != widget.chat.jid) {
      _maybeLoadAvatar();
    }
  }

  void _maybeLoadAvatar() {
    final jid = widget.chat.jid;
    if (jid.isEmpty) return;
    if (widget.controller.cachedAvatarFor(jid) == null &&
        !widget.controller.isAvatarMissing(jid)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(widget.controller.fetchAvatarLazy(jid));
        }
      });
    }
  }

  String _initials(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return '?';
    final parts = trimmed.split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
    if (parts.length >= 2) {
      return '${parts[0].characters.first}${parts[1].characters.first}'.toUpperCase();
    }
    return trimmed.characters.first.toUpperCase();
  }

  Color _toneForJid(String jid) {
    var hash = 0;
    for (final code in jid.codeUnits) {
      hash = (hash * 31 + code) & 0x7fffffff;
    }
    return _monogramPalette[hash % _monogramPalette.length];
  }

  Widget _buildFallback() {
    final tone = _toneForJid(widget.chat.jid);
    return Container(
      width: widget.size,
      height: widget.size,
      decoration: BoxDecoration(
        color: tone,
        shape: BoxShape.circle,
        border: Border.all(
          color: const Color(0xFFEDE6DA).withValues(alpha: 0.10),
          width: 0.8,
        ),
      ),
      alignment: Alignment.center,
      child: widget.chat.isGroup
          ? Icon(
              Icons.group_outlined,
              size: widget.size * 0.44,
              color: const Color(0xFFEDE6DA),
            )
          : Text(
              _initials(widget.chat.displayName),
              style: TextStyle(
                fontSize: widget.size * 0.34,
                fontWeight: FontWeight.w600,
                color: const Color(0xFFEDE6DA),
                letterSpacing: -0.2,
              ),
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bytes = widget.controller.cachedAvatarFor(widget.chat.jid);
    final isOnline = widget.showOnlineDot && widget.controller.isChatOnline(widget.chat.jid);

    Widget avatar;
    if (bytes != null && bytes.isNotEmpty) {
      avatar = ClipOval(
        child: Image.memory(
          bytes,
          width: widget.size,
          height: widget.size,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          errorBuilder: (_, __, ___) => _buildFallback(),
        ),
      );
    } else {
      avatar = _buildFallback();
    }

    if (!isOnline) return avatar;

    final dotSize = (widget.size * 0.24).clamp(9.0, 12.0);
    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          avatar,
          Positioned(
            right: -1,
            bottom: -1,
            child: Container(
              key: ValueKey('wa_online_dot_${widget.chat.jid}'),
              width: dotSize,
              height: dotSize,
              decoration: BoxDecoration(
                color: const Color(0xFF8FB573),
                shape: BoxShape.circle,
                border: Border.all(color: const Color(0xFF1C1B1A), width: 2),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

typedef WaImportFilePicker = Future<({String fileName, Uint8List bytes})?> Function();

/// Dark frosted glass modal guiding users to export a WhatsApp chat (.txt / .zip)
/// and upload it to `/api/v1/whatsapp/import-export`.
class WhatsAppImportChatDialog extends StatefulWidget {
  final WhatsAppController controller;
  final WaImportFilePicker? filePickerOverride;

  const WhatsAppImportChatDialog({
    super.key,
    required this.controller,
    this.filePickerOverride,
  });

  @override
  State<WhatsAppImportChatDialog> createState() => _WhatsAppImportChatDialogState();
}

class _WhatsAppImportChatDialogState extends State<WhatsAppImportChatDialog> {
  bool _busy = false;
  WaImportExportResult? _result;
  String? _error;

  Future<({String fileName, Uint8List bytes})?> _pickFile() async {
    if (widget.filePickerOverride != null) {
      return widget.filePickerOverride!();
    }
    final picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['txt', 'zip'],
      withData: true,
    );
    if (picked == null || picked.files.isEmpty) return null;
    final f = picked.files.first;
    Uint8List? bytes = f.bytes;
    if (bytes == null && f.path != null && f.path!.isNotEmpty) {
      bytes = await File(f.path!).readAsBytes();
    }
    if (bytes == null || bytes.isEmpty) return null;
    return (fileName: f.name, bytes: bytes);
  }

  Future<void> _onPickAndUpload() async {
    setState(() {
      _busy = true;
      _error = null;
      _result = null;
    });
    try {
      final chosen = await _pickFile();
      if (chosen == null) {
        if (mounted) setState(() => _busy = false);
        return;
      }
      final res = await widget.controller.importChatExport(
        fileName: chosen.fileName,
        bytes: chosen.bytes,
      );
      if (!mounted) return;
      setState(() {
        _result = res;
        _error = res.ok ? null : (res.error ?? 'Failed to import chat file.');
        _busy = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _busy = false;
      });
    }
  }

  Widget _buildStep(int number, String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 20,
            height: 20,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.08),
              shape: BoxShape.circle,
            ),
            child: Text(
              '$number',
              style: const TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: GlassDialogTokens.textPrimary,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                fontSize: 13,
                height: 1.4,
                color: GlassDialogTokens.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return GlassDialogShell(
      key: const ValueKey('wa_import_chat_dialog'),
      maxWidth: 440,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.upload_file_outlined, size: 20, color: accent),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'Import WhatsApp chat',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: GlassDialogTokens.textPrimary,
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Close',
                onPressed: _busy ? null : () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close, size: 18),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
            decoration: BoxDecoration(
              color: GlassDialogTokens.cardFill,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: GlassDialogTokens.hairline),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'How to export from WhatsApp',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: GlassDialogTokens.textMuted,
                  ),
                ),
                const SizedBox(height: 10),
                _buildStep(1, 'Open the chat you want to export in WhatsApp'),
                _buildStep(2, 'Tap menu ⋮ -> More -> Export chat'),
                _buildStep(3, 'Save the .txt or .zip file to Downloads, then select it below'),
              ],
            ),
          ),
          if (_result != null && _result!.ok) ...[
            const SizedBox(height: 12),
            Container(
              key: const ValueKey('wa_import_result_banner'),
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: accent.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: accent.withValues(alpha: 0.35)),
              ),
              child: Text(
                'Imported ${_result!.importedCount} messages into ${_result!.displayName.isNotEmpty ? _result!.displayName : _result!.chatJid} (${_result!.skippedDuplicates} duplicates skipped).',
                style: const TextStyle(fontSize: 13, color: GlassDialogTokens.textPrimary),
              ),
            ),
          ],
          if (_error != null && _error!.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              _error!,
              style: const TextStyle(fontSize: 12.5, color: Color(0xFFD16969)),
            ),
          ],
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            child: Wrap(
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 8,
              children: [
                TextButton(
                  onPressed: _busy ? null : () => Navigator.of(context).pop(),
                  child: Text(_result?.ok == true ? 'Done' : 'Cancel'),
                ),
                FilledButton.icon(
                  key: const ValueKey('wa_import_pick_file_btn'),
                  onPressed: _busy ? null : _onPickAndUpload,
                  icon: _busy
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.folder_open_rounded, size: 17),
                  label: Text(_busy ? 'Importing...' : 'Choose file (.txt / .zip)'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Sticker picker panel (Recent & Favorite tabs) for the WhatsApp chat composer.
/// Solid matte surface inside scrolling GridView.builder.
class WhatsAppStickerPickerPanel extends StatefulWidget {
  final WhatsAppController controller;
  final Future<void> Function(WaStickerItem sticker) onSelectSticker;

  const WhatsAppStickerPickerPanel({
    super.key,
    required this.controller,
    required this.onSelectSticker,
  });

  @override
  State<WhatsAppStickerPickerPanel> createState() => _WhatsAppStickerPickerPanelState();
}

class _WhatsAppStickerPickerPanelState extends State<WhatsAppStickerPickerPanel> {
  int _tabIndex = 0; // 0 = Recent, 1 = Favorite

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(widget.controller.loadStickers());
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final accent = Theme.of(context).colorScheme.primary;
    final items = _tabIndex == 0 ? ctrl.recentStickers : ctrl.favoriteStickers;

    return Container(
      key: const ValueKey('wa_sticker_picker_panel'),
      height: 248,
      decoration: const BoxDecoration(
        color: Color(0xFF10141C),
        border: Border(top: BorderSide(color: GlassDialogTokens.hairline)),
      ),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
            child: Row(
              children: [
                _buildTabButton(
                  key: const ValueKey('wa_sticker_tab_recent'),
                  label: 'Recent',
                  selected: _tabIndex == 0,
                  accent: accent,
                  onTap: () => setState(() => _tabIndex = 0),
                ),
                const SizedBox(width: 8),
                _buildTabButton(
                  key: const ValueKey('wa_sticker_tab_favorite'),
                  label: 'Favorites',
                  selected: _tabIndex == 1,
                  accent: accent,
                  onTap: () => setState(() => _tabIndex = 1),
                ),
              ],
            ),
          ),
          Expanded(
            child: ctrl.loadingStickers && items.isEmpty
                ? const Center(child: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)))
                : items.isEmpty
                    ? Center(
                        child: Text(
                          _tabIndex == 0 ? 'No recent stickers yet.' : 'No favorite stickers yet.',
                          style: const TextStyle(fontSize: 12.5, color: GlassDialogTokens.textMuted),
                        ),
                      )
                    : GridView.builder(
                        key: ValueKey('wa_sticker_grid_$_tabIndex'),
                        padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
                        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: 4,
                          mainAxisSpacing: 8,
                          crossAxisSpacing: 8,
                        ),
                        itemCount: items.length,
                        itemBuilder: (context, idx) {
                          final sticker = items[idx];
                          return _WhatsAppStickerGridTile(
                            controller: ctrl,
                            sticker: sticker,
                            onTap: () => widget.onSelectSticker(sticker),
                            onToggleFavorite: () => ctrl.toggleStickerFavorite(sticker.id),
                          );
                        },
                      ),
          ),
        ],
      ),
    );
  }

  Widget _buildTabButton({
    required Key key,
    required String label,
    required bool selected,
    required Color accent,
    required VoidCallback onTap,
  }) {
    return TactilePress(
      onTap: onTap,
      pressedScale: 0.96,
      child: Container(
        key: key,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? accent.withValues(alpha: 0.2) : Colors.white.withValues(alpha: 0.045),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: selected ? accent.withValues(alpha: 0.5) : GlassDialogTokens.hairline,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w500,
            color: selected ? accent : GlassDialogTokens.textMuted,
          ),
        ),
      ),
    );
  }
}

class _WhatsAppStickerGridTile extends StatefulWidget {
  final WhatsAppController controller;
  final WaStickerItem sticker;
  final VoidCallback onTap;
  final VoidCallback onToggleFavorite;

  const _WhatsAppStickerGridTile({
    required this.controller,
    required this.sticker,
    required this.onTap,
    required this.onToggleFavorite,
  });

  @override
  State<_WhatsAppStickerGridTile> createState() => _WhatsAppStickerGridTileState();
}

class _WhatsAppStickerGridTileState extends State<_WhatsAppStickerGridTile> {
  @override
  void initState() {
    super.initState();
    _maybeFetch();
  }

  @override
  void didUpdateWidget(covariant _WhatsAppStickerGridTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sticker.id != widget.sticker.id) {
      _maybeFetch();
    }
  }

  void _maybeFetch() {
    if (widget.controller.cachedStickerBytes(widget.sticker.id) == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(widget.controller.downloadStickerFileLazy(widget.sticker.id));
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final bytes = widget.controller.cachedStickerBytes(widget.sticker.id);
    final isFav = widget.controller.isStickerFavorite(widget.sticker.id) || widget.sticker.favorite;

    return Stack(
      children: [
        Positioned.fill(
          child: TactilePress(
            onTap: widget.onTap,
            onLongPress: widget.onToggleFavorite,
            pressedScale: 0.94,
            child: Container(
              key: ValueKey('wa_sticker_item_${widget.sticker.id}'),
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.03),
                borderRadius: BorderRadius.circular(12),
              ),
              child: bytes != null && bytes.isNotEmpty
                  ? Image.memory(
                      bytes,
                      fit: BoxFit.contain,
                      gaplessPlayback: true,
                      errorBuilder: (_, __, ___) => const Center(
                        child: Icon(Icons.sticky_note_2_outlined, size: 28, color: GlassDialogTokens.textMuted),
                      ),
                    )
                  : const Center(
                      child: Icon(Icons.sticky_note_2_outlined, size: 24, color: GlassDialogTokens.textMuted),
                    ),
            ),
          ),
        ),
        Positioned(
          top: 2,
          right: 2,
          child: GestureDetector(
            key: ValueKey('wa_sticker_fav_${widget.sticker.id}'),
            onTap: widget.onToggleFavorite,
            child: Container(
              width: 22,
              height: 22,
              decoration: BoxDecoration(
                color: const Color(0xAA0A0D12),
                shape: BoxShape.circle,
              ),
              child: Icon(
                isFav ? Icons.star_rounded : Icons.star_border_rounded,
                size: 13,
                color: isFav ? const Color(0xFFD9A773) : GlassDialogTokens.textMuted,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Lightweight shimmer loading skeleton shaped like alternating chat bubbles.
/// Respects platform reduced-motion setting.
class WhatsAppChatShimmerSkeleton extends StatefulWidget {
  const WhatsAppChatShimmerSkeleton({super.key});

  @override
  State<WhatsAppChatShimmerSkeleton> createState() => _WhatsAppChatShimmerSkeletonState();
}

class _WhatsAppChatShimmerSkeletonState extends State<WhatsAppChatShimmerSkeleton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulseCtrl;

  @override
  void initState() {
    super.initState();
    _pulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 950),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _pulseCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.disableAnimationsOf(context);
    const specs = [
      (false, 210.0, 48.0),
      (false, 150.0, 38.0),
      (true, 190.0, 44.0),
      (false, 230.0, 56.0),
      (true, 160.0, 40.0),
      (true, 220.0, 52.0),
    ];

    return AnimatedBuilder(
      animation: _pulseCtrl,
      builder: (context, _) {
        final alpha = reduced ? 0.065 : (0.04 + 0.06 * _pulseCtrl.value);
        return ListView.builder(
          key: const ValueKey('wa_chat_shimmer_skeleton'),
          reverse: true,
          physics: const NeverScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
          itemCount: specs.length,
          itemBuilder: (context, idx) {
            final s = specs[idx];
            return Align(
              alignment: s.$1 ? Alignment.centerRight : Alignment.centerLeft,
              child: Container(
                width: s.$2,
                height: s.$3,
                margin: const EdgeInsets.only(bottom: 10),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: alpha),
                  borderRadius: BorderRadius.circular(16),
                ),
              ),
            );
          },
        );
      },
    );
  }
}
