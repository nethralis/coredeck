import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_tts/flutter_tts.dart';

import '../../core/clipdrop_service.dart';
import '../../core/connection_manager.dart';
import '../../core/whatsapp_controller.dart';
import '../../core/whatsapp_service.dart';
import '../../widgets/glass_dialog.dart';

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
                  'Konfirmasi kirim ke ${widget.pending.contactName}',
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
              decoration: const InputDecoration(labelText: 'Isi pesan'),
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
                child: const Text('Batal'),
              ),
              TextButton(
                key: const ValueKey('wa_confirm_edit_btn'),
                onPressed: _sending ? null : () => setState(() => _editing = !_editing),
                child: Text(_editing ? 'Selesai edit' : 'Edit'),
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
                child: Text(_sending ? 'Mengirim...' : 'Konfirmasi kirim'),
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
                    'Ringkasan ${summary.chatName}',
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
                  tooltip: 'Tutup',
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
                  summary.error ?? 'Gagal meringkas chat.',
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
                  'Tindak lanjut',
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
                  'Tautan terkait',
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
                          const SnackBar(content: Text('Tautan disalin.')),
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
                    'Ringkasan belum dibaca',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: GlassDialogTokens.textPrimary),
                  ),
                ),
                IconButton(
                  key: const ValueKey('wa_digest_tts_btn'),
                  tooltip: _speaking ? 'Hentikan suara' : 'Bacakan ringkasan',
                  onPressed: _toggleSpeak,
                  icon: Icon(_speaking ? Icons.stop_circle_outlined : Icons.volume_up_outlined, color: accent),
                ),
                IconButton(
                  tooltip: 'Tutup',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close, size: 18),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              widget.digest.summary.isNotEmpty ? widget.digest.summary : 'Semua pesan sudah dibaca.',
              style: const TextStyle(color: GlassDialogTokens.textPrimary, fontSize: 14, height: 1.45),
            ),
            if (widget.digest.skippedPrivacyCount > 0) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  const Icon(Icons.lock_outline, size: 14, color: GlassDialogTokens.textMuted),
                  const SizedBox(width: 6),
                  Text(
                    '${widget.digest.skippedPrivacyCount} chat dikunci dari Nara AI dilewati.',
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
                            '${item.unreadCount} baru',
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
                  'Teruskan pesan',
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
              'Batas maksimal 5 chat tercapai.',
              style: TextStyle(fontSize: 12, color: Color(0xFFFBBF24)),
            ),
          ],
          const SizedBox(height: 12),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 300),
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
                  value: checked,
                  onChanged: disabled ? null : (_) => _toggle(c.jid),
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
                child: const Text('Batal'),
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
                child: Text(_submitting ? 'Mengirim...' : 'Teruskan (${_selected.length})'),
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
          'Hapus pesan',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: GlassDialogTokens.textPrimary),
        ),
        const SizedBox(height: 8),
        const Text(
          'Pilih apakah pesan dihapus hanya di perangkat ini atau untuk semua peserta chat.',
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
                child: const Text('Batal'),
              ),
              OutlinedButton(
                key: const ValueKey('wa_delete_for_me_btn'),
                onPressed: () async {
                  Navigator.of(context).pop();
                  await widget.onDelete(false);
                },
                child: const Text('Hapus untuk saya'),
              ),
              if (widget.message.fromMe)
                FilledButton(
                  key: const ValueKey('wa_delete_for_everyone_btn'),
                  style: FilledButton.styleFrom(backgroundColor: const Color(0xFFDC2626)),
                  onPressed: () async {
                    Navigator.of(context).pop();
                    await widget.onDelete(true);
                  },
                  child: const Text('Untuk semua'),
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
          title: const Text('Balas'),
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
            title: Text(canEdit ? 'Edit pesan (${_fmtCountdown(_editRemainSec)})' : 'Edit kedaluwarsa (batas 15m)'),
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
          title: const Text('Teruskan (maks 5 chat)'),
          onTap: () {
            Navigator.of(context).pop();
            widget.onForward();
          },
        ),
        ListTile(
          dense: true,
          leading: Icon(widget.message.starred ? Icons.star : Icons.star_border),
          title: Text(widget.message.starred ? 'Hapus bintang' : 'Bintangi pesan'),
          onTap: () {
            Navigator.of(context).pop();
            widget.onToggleStar();
          },
        ),
        if (widget.message.body.isNotEmpty)
          ListTile(
            dense: true,
            leading: const Icon(Icons.copy_outlined),
            title: const Text('Salin teks'),
            onTap: () {
              Navigator.of(context).pop();
              widget.onCopy();
            },
          ),
        ListTile(
          key: const ValueKey('wa_action_delete_tile'),
          dense: true,
          leading: const Icon(Icons.delete_outline, color: Color(0xFFF87171)),
          title: const Text('Hapus pesan', style: TextStyle(color: Color(0xFFF87171))),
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
              tooltip: playing ? 'Hentikan voice note' : 'Putar voice note',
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
            label: Text(_transcribing ? 'Mentranskrip...' : 'Transkrip via Nara', style: const TextStyle(fontSize: 12)),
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
          _error = 'PC sedang offline.';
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
                  'Lampirkan file PC',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: GlassDialogTokens.textPrimary),
                ),
              ),
              IconButton(
                tooltip: 'Tutup',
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
            Text(_error!, style: const TextStyle(color: Color(0xFFF87171), fontSize: 13))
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
