import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/connection_manager.dart';
import '../../core/whatsapp_controller.dart';
import '../../core/whatsapp_service.dart';
import '../../widgets/glass_dialog.dart';
import '../../widgets/undo_toast.dart';
import 'whatsapp_reveal_swipe_row.dart';
import 'whatsapp_widgets.dart';

/// 120fps Edge-to-Edge Dark Glass Chat List View (CoreDeck v0.23.1):
/// - Full-bleed edge-to-edge rows with subtle hairline dividers indented past avatars
/// - Real circular avatars with LRU + negative cache, monogram fallback & online dot
/// - Pinned chats always sorted to the top
/// - Animated sliding filter pill (`All · Unread · Groups · Pinned · Archived`) + unread count badge
/// - Custom spring-driven 2-button reveal swipe (Left: Mute + Archive, Right: Pin + Read/Unread)
///   with single-open coordinator and 4-second reversible UndoToast on every swipe action
/// - Overflow menu (⋮) with Sync Kontak & Grup + Import Chat (.txt/.zip) guide modal
/// - STRICTLY ZERO `BackdropFilter` inside scrolling `ListView.builder`!
class WhatsAppChatListView extends StatefulWidget {
  final WhatsAppController controller;
  final ConnectionManager? connectionManager;
  final void Function(WaChat chat) onOpenChat;
  final WaImportFilePicker? importFilePickerOverride;

  const WhatsAppChatListView({
    super.key,
    required this.controller,
    this.connectionManager,
    required this.onOpenChat,
    this.importFilePickerOverride,
  });

  @override
  State<WhatsAppChatListView> createState() => _WhatsAppChatListViewState();
}

class _WhatsAppChatListViewState extends State<WhatsAppChatListView> {
  static const _filters = [
    (WaChatFilter.all, 'All'),
    (WaChatFilter.unread, 'Unread'),
    (WaChatFilter.groups, 'Groups'),
    (WaChatFilter.pinned, 'Pinned'),
    (WaChatFilter.archived, 'Archived'),
  ];

  final TextEditingController _searchCtrl = TextEditingController();
  final WhatsAppSwipeCoordinator _swipeCoordinator = WhatsAppSwipeCoordinator();
  Timer? _debounce;
  bool _loadingDigest = false;

  @override
  void dispose() {
    _debounce?.cancel();
    _searchCtrl.dispose();
    _swipeCoordinator.dispose();
    super.dispose();
  }

  void _onSearchChanged(String val) {
    _swipeCoordinator.closeAll();
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 220), () {
      widget.controller.search(val);
    });
    setState(() {});
  }

  Future<void> _openUnreadDigest() async {
    _swipeCoordinator.closeAll();
    setState(() => _loadingDigest = true);
    try {
      final digest = await widget.controller.fetchUnreadDigest();
      if (!mounted) return;
      await showGlassDialog<void>(
        context: context,
        builder: (_) => WhatsAppUnreadDigestSheet(digest: digest),
      );
    } finally {
      if (mounted) setState(() => _loadingDigest = false);
    }
  }

  Future<void> _handleSyncMetadata() async {
    _swipeCoordinator.closeAll();
    final res = await widget.controller.syncMetadata();
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          res.ok
              ? 'Sinkronisasi selesai: ${res.updatedContacts} kontak, ${res.updatedGroups} grup, ${res.updatedPinned} sematan.'
              : (res.error ?? 'Gagal menyinkronkan kontak & grup.'),
        ),
      ),
    );
  }

  Future<void> _openImportChatModal() async {
    _swipeCoordinator.closeAll();
    await showGlassDialog<void>(
      context: context,
      builder: (_) => WhatsAppImportChatDialog(
        controller: widget.controller,
        filePickerOverride: widget.importFilePickerOverride,
      ),
    );
  }

  Future<void> _togglePinWithUndo(WaChat chat) async {
    final nextPinned = !chat.pinned;
    await widget.controller.toggleChatFlag(chat, pinned: nextPinned);
    if (!mounted) return;
    showUndoBar(
      context,
      message: nextPinned ? 'Disematkan' : 'Sematan dilepas',
      actionLabel: 'Batal',
      icon: nextPinned ? Icons.push_pin_rounded : Icons.push_pin_outlined,
      onUndo: () => unawaited(widget.controller.toggleChatFlag(chat, pinned: !nextPinned)),
    );
  }

  Future<void> _toggleReadWithUndo(WaChat chat) async {
    final prevUnread = chat.unreadCount;
    final markAsRead = prevUnread > 0;
    final nextUnread = markAsRead ? 0 : 1;
    await widget.controller.toggleChatFlag(chat, unreadCount: nextUnread);
    if (!mounted) return;
    showUndoBar(
      context,
      message: markAsRead ? 'Ditandai dibaca' : 'Ditandai belum dibaca',
      actionLabel: 'Batal',
      icon: markAsRead ? Icons.mark_chat_read_outlined : Icons.mark_chat_unread_outlined,
      onUndo: () => unawaited(widget.controller.toggleChatFlag(chat, unreadCount: prevUnread)),
    );
  }

  Future<void> _toggleMuteWithUndo(WaChat chat) async {
    final nextMuted = !chat.muted;
    await widget.controller.toggleChatFlag(chat, muted: nextMuted);
    if (!mounted) return;
    showUndoBar(
      context,
      message: nextMuted ? 'Dibisukan' : 'Notifikasi dibunyikan',
      actionLabel: 'Batal',
      icon: nextMuted ? Icons.notifications_off_outlined : Icons.notifications_active_outlined,
      onUndo: () => unawaited(widget.controller.toggleChatFlag(chat, muted: !nextMuted)),
    );
  }

  Future<void> _toggleArchiveWithUndo(WaChat chat) async {
    final nextArchived = !chat.archived;
    await widget.controller.toggleChatFlag(chat, archived: nextArchived);
    if (!mounted) return;
    showUndoBar(
      context,
      message: nextArchived ? 'Diarsipkan' : 'Dikeluarkan dari arsip',
      actionLabel: 'Batal',
      icon: nextArchived ? Icons.archive_outlined : Icons.unarchive_outlined,
      onUndo: () => unawaited(widget.controller.toggleChatFlag(chat, archived: !nextArchived)),
    );
  }

  Future<void> _showChatActions(WaChat chat) async {
    _swipeCoordinator.closeAll();
    await showGlassDialog<void>(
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
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: GlassDialogTokens.textPrimary,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              const Divider(height: 16),
              ListTile(
                dense: true,
                leading: Icon(
                  chat.unreadCount > 0 ? Icons.mark_chat_read_outlined : Icons.mark_chat_unread_outlined,
                ),
                title: Text(chat.unreadCount > 0 ? 'Tandai sudah dibaca' : 'Tandai belum dibaca'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(_toggleReadWithUndo(chat));
                },
              ),
              ListTile(
                dense: true,
                leading: Icon(chat.pinned ? Icons.push_pin : Icons.push_pin_outlined),
                title: Text(chat.pinned ? 'Lepas sematan' : 'Sematkan chat'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(_togglePinWithUndo(chat));
                },
              ),
              ListTile(
                dense: true,
                leading: Icon(
                  chat.muted ? Icons.notifications_active_outlined : Icons.notifications_off_outlined,
                ),
                title: Text(chat.muted ? 'Bunyikan notifikasi' : 'Bisukan notifikasi'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(_toggleMuteWithUndo(chat));
                },
              ),
              ListTile(
                dense: true,
                leading: Icon(chat.archived ? Icons.unarchive_outlined : Icons.archive_outlined),
                title: Text(chat.archived ? 'Keluarkan dari arsip' : 'Arsipkan chat'),
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(_toggleArchiveWithUndo(chat));
                },
              ),
              SwitchListTile(
                dense: true,
                secondary: const Icon(Icons.lock_outline),
                title: const Text('Exclude from Nara AI'),
                value: chat.excludeFromNara,
                onChanged: (v) {
                  Navigator.of(ctx).pop();
                  unawaited(widget.controller.toggleChatFlag(chat, excludeFromNara: v));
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

  Widget _buildSlidingFilterBar(WhatsAppController ctrl, Color accent) {
    final activeIdx = _filters.indexWhere((f) => f.$1 == ctrl.filter).clamp(0, _filters.length - 1);
    final disableAnim = MediaQuery.disableAnimationsOf(context);
    final unreadCount = ctrl.unreadChatsCount;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Container(
        key: const ValueKey('wa_sliding_filter_bar'),
        height: 38,
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.05),
          borderRadius: BorderRadius.circular(19),
          border: Border.all(color: GlassDialogTokens.hairline, width: 0.9),
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            const inset = 3.0;
            final usableWidth = (constraints.maxWidth - inset * 2).clamp(0.0, double.infinity);
            final slotWidth = usableWidth / _filters.length;

            return Stack(
              children: [
                AnimatedPositioned(
                  key: const ValueKey('wa_sliding_filter_pill'),
                  duration: disableAnim ? Duration.zero : const Duration(milliseconds: 220),
                  curve: GlassDialogTokens.enterCurve,
                  left: inset + activeIdx * slotWidth,
                  top: inset,
                  bottom: inset,
                  width: slotWidth,
                  child: Container(
                    decoration: BoxDecoration(
                      color: accent.withValues(alpha: 0.20),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: accent.withValues(alpha: 0.44),
                        width: 0.9,
                      ),
                    ),
                  ),
                ),
                Row(
                  children: [
                    for (int i = 0; i < _filters.length; i++)
                      Expanded(
                        child: GestureDetector(
                          key: ValueKey('wa_filter_${_filters[i].$1.name}'),
                          behavior: HitTestBehavior.opaque,
                          onTap: () {
                            HapticFeedback.selectionClick();
                            _swipeCoordinator.closeAll();
                            unawaited(ctrl.setFilter(_filters[i].$1));
                          },
                          child: Center(
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Flexible(
                                  child: Text(
                                    _filters[i].$2,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w500,
                                      color: i == activeIdx ? accent : GlassDialogTokens.textMuted,
                                    ),
                                  ),
                                ),
                                if (_filters[i].$1 == WaChatFilter.unread && unreadCount > 0) ...[
                                  const SizedBox(width: 4),
                                  Container(
                                    key: const ValueKey('wa_filter_unread_badge'),
                                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                    decoration: BoxDecoration(
                                      color: i == activeIdx ? accent : Colors.white.withValues(alpha: 0.14),
                                      borderRadius: BorderRadius.circular(999),
                                    ),
                                    child: Text(
                                      unreadCount > 99 ? '99+' : '$unreadCount',
                                      style: TextStyle(
                                        fontSize: 10,
                                        fontWeight: FontWeight.w600,
                                        color: i == activeIdx
                                            ? const Color(0xFF04150E)
                                            : GlassDialogTokens.textPrimary,
                                        fontFeatures: const [FontFeature.tabularFigures()],
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final accent = Theme.of(context).colorScheme.primary;
    final isSearching = ctrl.searchQuery.isNotEmpty;

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: () {
        if (_swipeCoordinator.hasOpenRow) {
          _swipeCoordinator.closeAll();
        }
      },
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 10, 10),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('wa_fts_search_field'),
                    controller: _searchCtrl,
                    onTap: _swipeCoordinator.closeAll,
                    onChanged: _onSearchChanged,
                    style: const TextStyle(color: GlassDialogTokens.textPrimary, fontSize: 14),
                    decoration: InputDecoration(
                      hintText: 'Cari kontak atau isi pesan',
                      prefixIcon: const Icon(Icons.search_rounded, size: 18),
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
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(0, 40),
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                  ),
                  icon: const Icon(Icons.summarize_outlined, size: 16),
                  label: Text(_loadingDigest ? 'Memuat...' : 'Ringkas'),
                ),
                const SizedBox(width: 2),
                PopupMenuButton<String>(
                  key: const ValueKey('wa_chat_list_overflow_btn'),
                  tooltip: 'Menu lainnya',
                  icon: ctrl.syncingMetadata
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.more_vert_rounded, size: 20),
                  onOpened: _swipeCoordinator.closeAll,
                  onSelected: (value) {
                    if (value == 'sync') {
                      unawaited(_handleSyncMetadata());
                    } else if (value == 'import') {
                      unawaited(_openImportChatModal());
                    }
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem<String>(
                      key: ValueKey('wa_menu_sync_metadata'),
                      value: 'sync',
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.sync_rounded, size: 18),
                          SizedBox(width: 10),
                          Flexible(
                            child: Text(
                              'Sync Kontak & Grup',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                    PopupMenuItem<String>(
                      key: ValueKey('wa_menu_import_chat'),
                      value: 'import',
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.upload_file_outlined, size: 18),
                          SizedBox(width: 10),
                          Flexible(
                            child: Text(
                              'Import Chat (.txt/.zip)',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          _buildSlidingFilterBar(ctrl, accent),
          const SizedBox(height: 8),
          Container(height: 0.5, color: Colors.white.withValues(alpha: 0.08)),
          Expanded(
            child: isSearching ? _buildSearchResults(ctrl, accent) : _buildChatList(ctrl, accent),
          ),
        ],
      ),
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
      padding: const EdgeInsets.only(bottom: 24),
      itemCount: total,
      itemBuilder: (context, idx) {
        final isLast = idx == total - 1;
        if (idx < res.chats.length) {
          final chat = res.chats[idx];
          return InkWell(
            onTap: () => widget.onOpenChat(chat),
            child: _buildChatRowContent(chat, accent, showDivider: !isLast),
          );
        }
        final m = res.messages[idx - res.chats.length];
        return Column(
          children: [
            InkWell(
              onTap: () {
                final existing = ctrl.chatByJid(m.chatJid) ??
                    WaChat(
                      jid: m.chatJid,
                      displayName: m.senderName.isNotEmpty ? m.senderName : m.chatJid,
                    );
                widget.onOpenChat(existing);
              },
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            m.senderName.isNotEmpty ? m.senderName : m.chatJid,
                            style: const TextStyle(
                              color: GlassDialogTokens.textPrimary,
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            m.body.isNotEmpty ? m.body : m.caption,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: GlassDialogTokens.textMuted, fontSize: 13),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      _formatTime(m.timestamp),
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: GlassDialogTokens.textMuted,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (!isLast)
              Container(
                margin: const EdgeInsets.only(left: 16),
                height: 0.5,
                color: Colors.white.withValues(alpha: 0.08),
              ),
          ],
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
    return NotificationListener<ScrollStartNotification>(
      onNotification: (_) {
        if (_swipeCoordinator.hasOpenRow) {
          _swipeCoordinator.closeAll();
        }
        return false;
      },
      child: RefreshIndicator(
        onRefresh: ctrl.loadChats,
        child: ListView.builder(
          key: const ValueKey('wa_chat_list_view'),
          padding: const EdgeInsets.only(bottom: 24),
          itemCount: ctrl.chats.length,
          itemBuilder: (context, index) {
            final chat = ctrl.chats[index];
            final isLast = index == ctrl.chats.length - 1;

            return WhatsAppRevealSwipeRow(
              key: ValueKey('wa_chat_swipe_${chat.jid}'),
              rowId: chat.jid,
              coordinator: _swipeCoordinator,
              leftActions: [
                WhatsAppSwipeAction(
                  key: ValueKey('wa_swipe_pin_${chat.jid}'),
                  icon: chat.pinned ? Icons.push_pin_rounded : Icons.push_pin_outlined,
                  label: chat.pinned ? 'Lepas' : 'Sematkan',
                  backgroundColor: const Color(0xFF1D4ED8),
                  onTap: () => unawaited(_togglePinWithUndo(chat)),
                ),
                WhatsAppSwipeAction(
                  key: ValueKey('wa_swipe_read_${chat.jid}'),
                  icon: chat.unreadCount > 0
                      ? Icons.mark_chat_read_outlined
                      : Icons.mark_chat_unread_outlined,
                  label: chat.unreadCount > 0 ? 'Dibaca' : 'Belum',
                  backgroundColor: const Color(0xFF0F766E),
                  onTap: () => unawaited(_toggleReadWithUndo(chat)),
                ),
              ],
              rightActions: [
                WhatsAppSwipeAction(
                  key: ValueKey('wa_swipe_mute_${chat.jid}'),
                  icon: chat.muted
                      ? Icons.notifications_active_outlined
                      : Icons.notifications_off_outlined,
                  label: chat.muted ? 'Bunyikan' : 'Bisukan',
                  backgroundColor: const Color(0xFF475569),
                  onTap: () => unawaited(_toggleMuteWithUndo(chat)),
                ),
                WhatsAppSwipeAction(
                  key: ValueKey('wa_swipe_archive_${chat.jid}'),
                  icon: chat.archived ? Icons.unarchive_outlined : Icons.archive_outlined,
                  label: chat.archived ? 'Buka arsip' : 'Arsipkan',
                  backgroundColor: const Color(0xFF334155),
                  onTap: () => unawaited(_toggleArchiveWithUndo(chat)),
                ),
              ],
              onTapForeground: () => widget.onOpenChat(chat),
              onLongPressForeground: () => _showChatActions(chat),
              child: _buildChatRowContent(chat, accent, showDivider: !isLast),
            );
          },
        ),
      ),
    );
  }

  Widget _buildChatRowContent(WaChat chat, Color accent, {required bool showDivider}) {
    final typing = widget.controller.typingStatusFor(chat.jid);
    final preview = typing ??
        (chat.lastMessagePreview.isNotEmpty
            ? chat.lastMessagePreview
            : (chat.phone.isNotEmpty ? chat.phone : 'Belum ada pesan'));

    return Column(
      key: ValueKey('wa_chat_tile_${chat.jid}'),
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              WhatsAppAvatar(
                controller: widget.controller,
                chat: chat,
                size: 48,
                showOnlineDot: true,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            chat.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: GlassDialogTokens.textPrimary,
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.15,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          _formatTime(chat.lastMessageTs),
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: chat.unreadCount > 0 ? FontWeight.w600 : FontWeight.w400,
                            color: chat.unreadCount > 0 ? accent : GlassDialogTokens.textMuted,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            preview,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: typing != null ? accent : GlassDialogTokens.textMuted,
                              fontSize: 13,
                              height: 1.25,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        if (chat.excludeFromNara)
                          const Padding(
                            padding: EdgeInsets.only(left: 4),
                            child: Icon(
                              Icons.lock_outline_rounded,
                              size: 14,
                              color: GlassDialogTokens.textMuted,
                            ),
                          ),
                        if (chat.muted)
                          const Padding(
                            padding: EdgeInsets.only(left: 4),
                            child: Icon(
                              Icons.notifications_off_outlined,
                              size: 14,
                              color: GlassDialogTokens.textMuted,
                            ),
                          ),
                        if (chat.pinned)
                          const Padding(
                            padding: EdgeInsets.only(left: 4),
                            child: Icon(
                              Icons.push_pin_rounded,
                              size: 14,
                              color: GlassDialogTokens.textMuted,
                            ),
                          ),
                        if (chat.unreadCount > 0)
                          Container(
                            margin: const EdgeInsets.only(left: 6),
                            constraints: const BoxConstraints(minWidth: 20, minHeight: 20),
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: accent,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              chat.unreadCount > 99 ? '99+' : '${chat.unreadCount}',
                              style: const TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: Color(0xFF04150E),
                                fontFeatures: [FontFeature.tabularFigures()],
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        if (showDivider)
          Container(
            key: ValueKey('wa_chat_divider_${chat.jid}'),
            margin: const EdgeInsets.only(left: 76),
            height: 0.5,
            color: Colors.white.withValues(alpha: 0.08),
          ),
      ],
    );
  }
}
