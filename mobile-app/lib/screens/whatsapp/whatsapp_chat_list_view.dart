import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/connection_manager.dart';
import '../../core/whatsapp_controller.dart';
import '../../core/whatsapp_service.dart';
import '../../widgets/glass_dialog.dart';
import 'whatsapp_widgets.dart';

/// 120fps Glass Chat List View:
/// - Filter chips (`All`, `Unread`, `Groups`, `Pinned`, `Archived`)
/// - Instant FTS5 search bar (contact names + message contents)
/// - Swipe actions (Mark Read/Unread, Archive) + long-press quick menu (Pin, Mute, Archive, Read/Unread)
/// - Header button for Ringkas Semua Unread (Daily Digest + TTS)
/// - STRICTLY ZERO `BackdropFilter` inside scrolling `ListView.builder`!
class WhatsAppChatListView extends StatefulWidget {
  final WhatsAppController controller;
  final ConnectionManager? connectionManager;
  final void Function(WaChat chat) onOpenChat;

  const WhatsAppChatListView({
    super.key,
    required this.controller,
    this.connectionManager,
    required this.onOpenChat,
  });

  @override
  State<WhatsAppChatListView> createState() => _WhatsAppChatListViewState();
}

class _WhatsAppChatListViewState extends State<WhatsAppChatListView> {
  final TextEditingController _searchCtrl = TextEditingController();
  Timer? _debounce;
  bool _loadingDigest = false;

  @override
  void dispose() {
    _debounce?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _onSearchChanged(String val) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 220), () {
      widget.controller.search(val);
    });
  }

  Future<void> _openUnreadDigest() async {
    setState(() => _loadingDigest = true);
    try {
      final digest = await widget.controller.fetchUnreadDigest();
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (_) => WhatsAppUnreadDigestSheet(digest: digest),
      );
    } finally {
      if (mounted) setState(() => _loadingDigest = false);
    }
  }

  Future<void> _showChatActions(WaChat chat) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => GlassDialogShell(
        maxWidth: 360,
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                chat.displayName,
                style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: GlassDialogTokens.textPrimary),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              const Divider(height: 16),
              ListTile(
                dense: true,
                leading: Icon(chat.unreadCount > 0 ? Icons.mark_chat_read_outlined : Icons.mark_chat_unread_outlined),
                title: Text(chat.unreadCount > 0 ? 'Tandai sudah dibaca' : 'Tandai belum dibaca'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  widget.controller.toggleChatFlag(chat, unreadCount: chat.unreadCount > 0 ? 0 : 1);
                },
              ),
              ListTile(
                dense: true,
                leading: Icon(chat.pinned ? Icons.push_pin : Icons.push_pin_outlined),
                title: Text(chat.pinned ? 'Lepas sematan' : 'Sematkan chat'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  widget.controller.toggleChatFlag(chat, pinned: !chat.pinned);
                },
              ),
              ListTile(
                dense: true,
                leading: Icon(chat.muted ? Icons.notifications_active_outlined : Icons.notifications_off_outlined),
                title: Text(chat.muted ? 'Bunyikan notifikasi' : 'Bisukan notifikasi'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  widget.controller.toggleChatFlag(chat, muted: !chat.muted);
                },
              ),
              ListTile(
                dense: true,
                leading: Icon(chat.archived ? Icons.unarchive_outlined : Icons.archive_outlined),
                title: Text(chat.archived ? 'Keluarkan dari arsip' : 'Arsipkan chat'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  widget.controller.toggleChatFlag(chat, archived: !chat.archived);
                },
              ),
              SwitchListTile(
                dense: true,
                secondary: const Icon(Icons.lock_outline),
                title: const Text('Exclude from Nara AI'),
                value: chat.excludeFromNara,
                onChanged: (v) {
                  Navigator.of(ctx).pop();
                  widget.controller.toggleChatFlag(chat, excludeFromNara: v);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _formatTime(int ts) {
    if (ts <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(ts * 1000);
    final h = dt.hour.toString().padLeft(2, '0');
    final m = dt.minute.toString().padLeft(2, '0');
    return '$h:$m';
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final accent = Theme.of(context).colorScheme.primary;
    final isSearching = ctrl.searchQuery.isNotEmpty;

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  key: const ValueKey('wa_fts_search_field'),
                  controller: _searchCtrl,
                  onChanged: _onSearchChanged,
                  style: const TextStyle(color: GlassDialogTokens.textPrimary, fontSize: 14),
                  decoration: InputDecoration(
                    hintText: 'Cari kontak atau isi pesan',
                    prefixIcon: const Icon(Icons.search, size: 18),
                    suffixIcon: _searchCtrl.text.isNotEmpty
                        ? IconButton(
                            tooltip: 'Bersihkan pencarian',
                            icon: const Icon(Icons.close, size: 16),
                            onPressed: () {
                              _searchCtrl.clear();
                              ctrl.search('');
                              setState(() {});
                            },
                          )
                        : null,
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                key: const ValueKey('wa_daily_digest_btn'),
                onPressed: _loadingDigest ? null : _openUnreadDigest,
                icon: const Icon(Icons.summarize_outlined, size: 16),
                label: Text(_loadingDigest ? 'Memuat...' : 'Ringkas Unread'),
              ),
            ],
          ),
        ),
        SizedBox(
          height: 40,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            children: [
              for (final f in const [
                (WaChatFilter.all, 'All'),
                (WaChatFilter.unread, 'Unread'),
                (WaChatFilter.groups, 'Groups'),
                (WaChatFilter.pinned, 'Pinned'),
                (WaChatFilter.archived, 'Archived'),
              ])
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    key: ValueKey('wa_filter_${f.$1.name}'),
                    label: Text(f.$2),
                    selected: ctrl.filter == f.$1,
                    onSelected: (_) => ctrl.setFilter(f.$1),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Expanded(
          child: isSearching ? _buildSearchResults(ctrl, accent) : _buildChatList(ctrl, accent),
        ),
      ],
    );
  }

  Widget _buildSearchResults(WhatsAppController ctrl, Color accent) {
    if (ctrl.searching) {
      return const Center(child: CircularProgressIndicator());
    }
    final res = ctrl.searchResult;
    if (res == null || (res.chats.isEmpty && res.messages.isEmpty)) {
      return const Center(
        child: Text(
          'Tidak ada chat atau pesan yang cocok.',
          style: TextStyle(color: GlassDialogTokens.textMuted, fontSize: 13),
        ),
      );
    }

    final total = res.chats.length + res.messages.length;
    return ListView.builder(
      key: const ValueKey('wa_search_results_list'),
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
      itemCount: total,
      itemBuilder: (context, idx) {
        if (idx < res.chats.length) {
          return _buildChatTile(res.chats[idx], accent);
        }
        final m = res.messages[idx - res.chats.length];
        return Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Material(
            color: GlassDialogTokens.cardFill,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: const BorderSide(color: GlassDialogTokens.hairline),
            ),
            clipBehavior: Clip.antiAlias,
            child: ListTile(
              dense: true,
              title: Text(
                m.senderName.isNotEmpty ? m.senderName : m.chatJid,
                style: const TextStyle(color: GlassDialogTokens.textPrimary, fontSize: 13, fontWeight: FontWeight.w600),
              ),
              subtitle: Text(
                m.body.isNotEmpty ? m.body : m.caption,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: GlassDialogTokens.textMuted, fontSize: 12),
              ),
              trailing: Text(_formatTime(m.timestamp), style: const TextStyle(fontSize: 11, color: GlassDialogTokens.textMuted)),
              onTap: () {
                final existing = ctrl.chatByJid(m.chatJid) ?? WaChat(jid: m.chatJid, displayName: m.senderName.isNotEmpty ? m.senderName : m.chatJid);
                widget.onOpenChat(existing);
              },
            ),
          ),
        );
      },
    );
  }

  Widget _buildChatList(WhatsAppController ctrl, Color accent) {
    if (ctrl.loadingChats && ctrl.chats.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (ctrl.chats.isEmpty) {
      return const Center(
        child: Text(
          'Belum ada percakapan di filter ini.',
          style: TextStyle(color: GlassDialogTokens.textMuted, fontSize: 13),
        ),
      );
    }

    // STRICTLY ZERO BackdropFilter inside ListView.builder (120fps Glass Rule)
    return RefreshIndicator(
      onRefresh: ctrl.loadChats,
      child: ListView.builder(
        key: const ValueKey('wa_chat_list_view'),
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
        itemCount: ctrl.chats.length,
        itemBuilder: (context, index) {
          final chat = ctrl.chats[index];
          return Dismissible(
            key: ValueKey('wa_chat_dismiss_${chat.jid}'),
            background: Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 16),
              alignment: Alignment.centerLeft,
              decoration: BoxDecoration(
                color: accent.withValues(alpha: 0.22),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Icon(
                chat.unreadCount > 0 ? Icons.mark_chat_read_outlined : Icons.mark_chat_unread_outlined,
                color: accent,
              ),
            ),
            secondaryBackground: Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 16),
              alignment: Alignment.centerRight,
              decoration: BoxDecoration(
                color: const Color(0x3394A3B8),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Icon(
                chat.archived ? Icons.unarchive_outlined : Icons.archive_outlined,
                color: GlassDialogTokens.textPrimary,
              ),
            ),
            confirmDismiss: (direction) async {
              if (direction == DismissDirection.startToEnd) {
                await ctrl.toggleChatFlag(chat, unreadCount: chat.unreadCount > 0 ? 0 : 1);
              } else {
                await ctrl.toggleChatFlag(chat, archived: !chat.archived);
              }
              return false;
            },
            child: _buildChatTile(chat, accent),
          );
        },
      ),
    );
  }

  Widget _buildChatTile(WaChat chat, Color accent) {
    final typing = widget.controller.typingStatusFor(chat.jid);
    final initial = chat.displayName.isNotEmpty ? chat.displayName.characters.first.toUpperCase() : '?';

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: GlassDialogTokens.cardFill,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: const BorderSide(color: GlassDialogTokens.hairline),
        ),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
          key: ValueKey('wa_chat_tile_${chat.jid}'),
          onTap: () => widget.onOpenChat(chat),
          onLongPress: () => _showChatActions(chat),
          leading: CircleAvatar(
            backgroundColor: accent.withValues(alpha: 0.18),
            foregroundColor: accent,
            child: chat.isGroup ? const Icon(Icons.group_outlined, size: 18) : Text(initial),
          ),
          title: Row(
            children: [
              Expanded(
                child: Text(
                  chat.displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: GlassDialogTokens.textPrimary,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (chat.excludeFromNara)
                const Padding(
                  padding: EdgeInsets.only(left: 4),
                  child: Icon(Icons.lock_outline, size: 14, color: GlassDialogTokens.textMuted),
                ),
              if (chat.pinned)
                const Padding(
                  padding: EdgeInsets.only(left: 4),
                  child: Icon(Icons.push_pin_outlined, size: 14, color: GlassDialogTokens.textMuted),
                ),
              if (chat.muted)
                const Padding(
                  padding: EdgeInsets.only(left: 4),
                  child: Icon(Icons.notifications_off_outlined, size: 14, color: GlassDialogTokens.textMuted),
                ),
            ],
          ),
          subtitle: Text(
            typing ?? (chat.lastMessagePreview.isNotEmpty ? chat.lastMessagePreview : chat.phone),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: typing != null ? accent : GlassDialogTokens.textMuted,
              fontSize: 12,
            ),
          ),
          trailing: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                _formatTime(chat.lastMessageTs),
                style: const TextStyle(fontSize: 11, color: GlassDialogTokens.textMuted),
              ),
              if (chat.unreadCount > 0) ...[
                const SizedBox(height: 4),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: accent,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '${chat.unreadCount}',
                    style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: Color(0xFF04150E)),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
