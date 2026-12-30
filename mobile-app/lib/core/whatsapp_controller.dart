import 'dart:async';

import 'package:flutter/foundation.dart';

import 'connection_manager.dart';
import 'whatsapp_service.dart';

enum WaChatFilter { all, unread, groups, pinned, archived }

class WhatsAppController extends ChangeNotifier {
  static const int maxForwardTargets = 5;

  final WhatsAppApi api;
  final ConnectionManager? connectionManager;

  WaStatus _status = const WaStatus();
  bool _loadingStatus = false;
  bool _loadingChats = false;
  bool _loadingMessages = false;
  String? _error;

  String? _pendingQr;
  String? _pairingCode;
  bool _disclaimerAccepted = false;

  WaChatFilter _filter = WaChatFilter.all;
  List<WaChat> _chats = const [];
  String _searchQuery = '';
  WaSearchResult? _searchResult;
  bool _searching = false;

  String? _activeChatJid;
  List<WaMessage> _messages = const [];
  final Map<String, String> _typingStatusByChat = {};
  final Map<String, String> _transcriptByMsgId = {};
  final Map<String, Uint8List> _mediaCache = {};

  WaMessage? _replyingTo;
  WaMessage? _editingMessage;
  List<WaSmartReplyDraft> _smartReplies = const [];
  bool _loadingSmartReplies = false;

  StreamSubscription<Map<String, dynamic>>? _wsSub;

  WhatsAppController({
    required this.api,
    this.connectionManager,
  }) {
    _wsSub = connectionManager?.wsEvents.listen(_onWsEvent);
  }

  WaStatus get status => _status;
  bool get loadingStatus => _loadingStatus;
  bool get loadingChats => _loadingChats;
  bool get loadingMessages => _loadingMessages;
  String? get error => _error;
  String? get pendingQr => _pendingQr ?? _status.pendingQr;
  String? get pairingCode => _pairingCode;
  bool get disclaimerAccepted => _disclaimerAccepted;
  WaChatFilter get filter => _filter;
  List<WaChat> get chats => _chats;
  String get searchQuery => _searchQuery;
  WaSearchResult? get searchResult => _searchResult;
  bool get searching => _searching;
  String? get activeChatJid => _activeChatJid;
  List<WaMessage> get messages => _messages;
  WaMessage? get replyingTo => _replyingTo;
  WaMessage? get editingMessage => _editingMessage;
  List<WaSmartReplyDraft> get smartReplies => _smartReplies;
  bool get loadingSmartReplies => _loadingSmartReplies;

  WaChat? chatByJid(String jid) {
    for (final c in _chats) {
      if (c.jid == jid) return c;
    }
    return null;
  }

  String? typingStatusFor(String chatJid) => _typingStatusByChat[chatJid];
  String? transcriptFor(String messageId) => _transcriptByMsgId[messageId];
  Uint8List? cachedMediaFor(String messageId) => _mediaCache[messageId];

  void setDisclaimerAccepted(bool value) {
    if (_disclaimerAccepted == value) return;
    _disclaimerAccepted = value;
    notifyListeners();
  }

  void setReplyingTo(WaMessage? msg) {
    _replyingTo = msg;
    if (msg != null) _editingMessage = null;
    notifyListeners();
  }

  void setEditingMessage(WaMessage? msg) {
    _editingMessage = msg;
    if (msg != null) _replyingTo = null;
    notifyListeners();
  }

  Future<void> refreshStatus() async {
    _loadingStatus = true;
    _error = null;
    notifyListeners();
    try {
      _status = await api.getStatus();
      if (_status.pendingQr != null && _status.pendingQr!.isNotEmpty) {
        _pendingQr = _status.pendingQr;
      }
      if (_status.paired) {
        _pendingQr = null;
        _pairingCode = null;
        await loadChats();
      }
    } catch (e) {
      _error = e.toString();
    } finally {
      _loadingStatus = false;
      notifyListeners();
    }
  }

  Future<bool> startQrPairing() async {
    if (!_disclaimerAccepted) {
      _error = 'Setujui disclaimer keamanan terlebih dahulu.';
      notifyListeners();
      return false;
    }
    _error = null;
    _pairingCode = null;
    notifyListeners();
    final res = await api.startQrPairing();
    if (res.ok && res.qr != null) {
      _pendingQr = res.qr;
      notifyListeners();
      return true;
    }
    _error = res.error ?? 'Gagal membuat QR pairing';
    notifyListeners();
    return false;
  }

  Future<bool> requestPairingCode(String phoneNumber) async {
    if (!_disclaimerAccepted) {
      _error = 'Setujui disclaimer keamanan terlebih dahulu.';
      notifyListeners();
      return false;
    }
    _error = null;
    _pendingQr = null;
    notifyListeners();
    final res = await api.requestPairingCode(phoneNumber);
    if (res.ok && res.code != null) {
      _pairingCode = res.code;
      notifyListeners();
      return true;
    }
    _error = res.error ?? 'Gagal meminta kode 8 digit';
    notifyListeners();
    return false;
  }

  Future<void> logout() async {
    await api.logout();
    _status = const WaStatus(running: true, connected: false, paired: false);
    _chats = const [];
    _messages = const [];
    _activeChatJid = null;
    _pendingQr = null;
    _pairingCode = null;
    notifyListeners();
  }

  Future<void> setFilter(WaChatFilter next) async {
    if (_filter == next) return;
    _filter = next;
    notifyListeners();
    await loadChats();
  }

  Future<void> loadChats() async {
    _loadingChats = true;
    notifyListeners();
    try {
      _chats = await api.listChats(filter: _filter.name, limit: 80);
    } catch (e) {
      _error = e.toString();
    } finally {
      _loadingChats = false;
      notifyListeners();
    }
  }

  Future<void> search(String query) async {
    _searchQuery = query.trim();
    if (_searchQuery.isEmpty) {
      _searchResult = null;
      _searching = false;
      notifyListeners();
      return;
    }
    _searching = true;
    notifyListeners();
    try {
      _searchResult = await api.search(_searchQuery);
    } finally {
      _searching = false;
      notifyListeners();
    }
  }

  Future<void> openChat(String chatJid) async {
    _activeChatJid = chatJid;
    _replyingTo = null;
    _editingMessage = null;
    _smartReplies = const [];
    _loadingMessages = true;
    notifyListeners();
    try {
      _messages = await api.getMessages(chatJid, limit: 50);
      // Explicit human-driven read receipt ONLY when user opens the chat
      await api.markRead(chatJid);
      _chats = _chats
          .map((c) => c.jid == chatJid ? c.copyWith(unreadCount: 0) : c)
          .toList();
    } finally {
      _loadingMessages = false;
      notifyListeners();
    }
  }

  Future<void> loadOlderMessages() async {
    final jid = _activeChatJid;
    if (jid == null || _loadingMessages) return;
    final oldestTs = _messages.isNotEmpty ? _messages.first.timestamp : 0;
    final older = await api.getMessages(jid, beforeTs: oldestTs, limit: 40);
    if (older.isEmpty) {
      await api.requestBackfill(jid);
      return;
    }
    final existingIds = _messages.map((m) => m.id).toSet();
    final merged = [...older.where((m) => !existingIds.contains(m.id)), ..._messages];
    _messages = merged;
    notifyListeners();
  }

  Future<({bool ok, String? error})> sendText(String chatJid, String text) async {
    final clean = text.trim();
    if (clean.isEmpty) return (ok: false, error: 'Pesan kosong');

    if (_editingMessage != null) {
      final target = _editingMessage!;
      final editRes = await editMessage(target, clean);
      if (editRes.ok) {
        _editingMessage = null;
        notifyListeners();
      }
      return editRes;
    }

    final quoted = _replyingTo;
    final res = await api.sendText(chatJid, clean, quotedId: quoted?.id);
    if (res.ok) {
      _replyingTo = null;
      final newMsg = WaMessage(
        id: res.messageId ?? 'local-${DateTime.now().millisecondsSinceEpoch}',
        chatJid: chatJid,
        fromMe: true,
        timestamp: res.timestamp > 0 ? res.timestamp : DateTime.now().millisecondsSinceEpoch ~/ 1000,
        msgType: 'text',
        body: clean,
        quotedId: quoted?.id ?? '',
        quotedBody: quoted?.body ?? '',
        quotedSender: quoted?.senderName ?? '',
        status: 'sent',
      );
      if (_activeChatJid == chatJid && !_messages.any((m) => m.id == newMsg.id)) {
        _messages = [..._messages, newMsg];
      }
      notifyListeners();
      return (ok: true, error: null);
    }
    return (ok: false, error: res.error ?? 'Gagal mengirim pesan');
  }

  Future<({bool ok, String? error})> sendVoiceNote(
    String chatJid,
    Uint8List audioBytes,
    int durationSec, {
    String mimeType = 'audio/ogg; codecs=opus',
  }) async {
    final ext = mimeType.toLowerCase().contains('mp4') ? 'm4a' : 'ogg';
    final res = await api.sendMedia(
      chatJid,
      bytes: audioBytes,
      mediaType: 'ptt',
      mimeType: mimeType,
      fileName: 'ptt_${DateTime.now().millisecondsSinceEpoch}.$ext',
      ptt: true,
      durationSec: durationSec,
      quotedId: _replyingTo?.id,
    );
    if (res.ok) {
      _replyingTo = null;
      await openChat(chatJid);
      return (ok: true, error: null);
    }
    return (ok: false, error: res.error);
  }

  Future<({bool ok, String? error})> attachPcFile(
    String chatJid, {
    String? root,
    String? path,
    String? clipDropFileName,
    String? caption,
  }) async {
    final res = await api.attachPcFile(
      chatJid,
      root: root,
      path: path,
      clipDropFileName: clipDropFileName,
      caption: caption,
      quotedId: _replyingTo?.id,
    );
    if (res.ok) {
      _replyingTo = null;
      await openChat(chatJid);
      return (ok: true, error: null);
    }
    return (ok: false, error: res.error);
  }

  Future<bool> react(WaMessage msg, String emoji) async {
    final ok = await api.react(msg.id, msg.chatJid, emoji);
    if (ok) {
      _messages = _messages.map((m) {
        if (m.id != msg.id) return m;
        final nextRx = Map<String, String>.from(m.reactions);
        if (emoji.isEmpty) {
          nextRx.remove('me');
        } else {
          nextRx['me'] = emoji;
        }
        return m.copyWith(reactions: nextRx);
      }).toList();
      notifyListeners();
    }
    return ok;
  }

  Future<({bool ok, String? error})> editMessage(WaMessage msg, String newText) async {
    if (!msg.canEdit()) {
      return (ok: false, error: 'Batas edit 15 menit sudah lewat.');
    }
    final res = await api.editMessage(msg.id, msg.chatJid, newText, sentTimestamp: msg.timestamp);
    if (res.ok) {
      _messages = _messages
          .map((m) => m.id == msg.id
              ? m.copyWith(body: newText, edited: true, editedAt: DateTime.now().millisecondsSinceEpoch ~/ 1000)
              : m)
          .toList();
      notifyListeners();
    }
    return res;
  }

  Future<bool> deleteMessage(WaMessage msg, {bool forEveryone = false}) async {
    final ok = await api.deleteMessage(msg.id, msg.chatJid, forEveryone: forEveryone);
    if (ok) {
      if (forEveryone) {
        _messages = _messages
            .map((m) => m.id == msg.id ? m.copyWith(deletedForEveryone: true, body: '') : m)
            .toList();
      } else {
        _messages = _messages.where((m) => m.id != msg.id).toList();
      }
      notifyListeners();
    }
    return ok;
  }

  Future<({bool ok, int forwardedCount, String? error})> forwardMessage(
    WaMessage msg,
    List<String> targetJids,
  ) async {
    final unique = targetJids.toSet().toList();
    if (unique.isEmpty || unique.length > maxForwardTargets) {
      return (ok: false, forwardedCount: 0, error: 'Maksimal forward ke $maxForwardTargets chat.');
    }
    return api.forwardMessage(msg.id, msg.chatJid, unique);
  }

  Future<bool> toggleStar(WaMessage msg) async {
    final next = !msg.starred;
    final ok = await api.starMessage(msg.id, msg.chatJid, next);
    if (ok) {
      _messages = _messages.map((m) => m.id == msg.id ? m.copyWith(starred: next) : m).toList();
      notifyListeners();
    }
    return ok;
  }

  Future<void> toggleChatFlag(
    WaChat chat, {
    bool? pinned,
    bool? muted,
    bool? archived,
    bool? excludeFromNara,
    int? unreadCount,
  }) async {
    final updated = await api.patchChatFlags(
      chat.jid,
      pinned: pinned,
      muted: muted,
      archived: archived,
      excludeFromNara: excludeFromNara,
      unreadCount: unreadCount,
    );
    _chats = _chats.map((c) {
      if (c.jid != chat.jid) return c;
      return updated ??
          c.copyWith(
            pinned: pinned,
            muted: muted,
            archived: archived,
            excludeFromNara: excludeFromNara,
            unreadCount: unreadCount,
          );
    }).toList();
    notifyListeners();
  }

  Future<Uint8List?> downloadMediaLazy(WaMessage msg) async {
    if (_mediaCache.containsKey(msg.id)) return _mediaCache[msg.id];
    final bytes = await api.downloadMedia(msg.id, chatJid: msg.chatJid);
    if (bytes != null) {
      _mediaCache[msg.id] = bytes;
      notifyListeners();
    }
    return bytes;
  }

  // --- Nara AI Superpowers ---

  Future<WaChatSummary> summarizeActiveChat(String chatJid) => api.summarizeChat(chatJid);

  Future<WaUnreadDigest> fetchUnreadDigest() => api.getUnreadDigest();

  /// Loads 3 Smart Reply Draft chips (Jaksel / Ringkas / Formal) — strictly inserts into composer, NEVER sends!
  Future<({bool ok, String? error})> loadSmartReplies(String chatJid) async {
    _loadingSmartReplies = true;
    notifyListeners();
    try {
      final res = await api.getSmartReplies(chatJid);
      if (res.ok) {
        _smartReplies = res.drafts;
      } else {
        _smartReplies = const [];
      }
      return (ok: res.ok, error: res.error);
    } finally {
      _loadingSmartReplies = false;
      notifyListeners();
    }
  }

  Future<({bool ok, String text, String? error})> transcribeVoiceNote(WaMessage msg) async {
    final res = await api.transcribeVoiceNote(msg.id, msg.chatJid);
    if (res.ok && res.text.isNotEmpty) {
      _transcriptByMsgId[msg.id] = res.text;
      notifyListeners();
    }
    return res;
  }

  @visibleForTesting
  void handleWsEventForTest(Map<String, dynamic> event) => _onWsEvent(event);

  void _onWsEvent(Map<String, dynamic> event) {
    if (event['type'] != 'wa_event') return;
    final evType = event['eventType']?.toString() ?? '';
    final outer = event['data'];
    final data = (outer is Map && outer['data'] is Map)
        ? Map<String, dynamic>.from(outer['data'] as Map)
        : (outer is Map ? Map<String, dynamic>.from(outer) : const <String, dynamic>{});

    switch (evType) {
      case 'qr':
        _pendingQr = data['code']?.toString();
        notifyListeners();
        break;
      case 'paired':
        _pendingQr = null;
        _pairingCode = null;
        unawaited(refreshStatus());
        break;
      case 'logged_out':
        _status = const WaStatus(running: true, connected: false, paired: false);
        _chats = const [];
        _messages = const [];
        notifyListeners();
        break;
      case 'message':
        final msg = WaMessage.fromJson(data);
        if (msg.id.isNotEmpty && msg.chatJid == _activeChatJid) {
          if (!_messages.any((m) => m.id == msg.id)) {
            _messages = [..._messages, msg];
          }
        }
        unawaited(loadChats());
        notifyListeners();
        break;
      case 'message_edited':
        final id = (data['id'] ?? '').toString();
        final chatJid = (data['chatJid'] ?? '').toString();
        final body = (data['body'] ?? data['text'] ?? '').toString();
        final editedAt = (data['editedAt'] is num)
            ? (data['editedAt'] as num).toInt()
            : DateTime.now().millisecondsSinceEpoch ~/ 1000;
        if (id.isNotEmpty && (chatJid.isEmpty || chatJid == _activeChatJid)) {
          var changed = false;
          _messages = _messages.map((m) {
            if (m.id != id) return m;
            changed = true;
            return m.copyWith(body: body, edited: true, editedAt: editedAt);
          }).toList();
          if (changed) notifyListeners();
        }
        break;
      case 'message_deleted':
        final id = (data['id'] ?? '').toString();
        final chatJid = (data['chatJid'] ?? '').toString();
        final forEveryone = data['forEveryone'] == true;
        if (id.isNotEmpty && (chatJid.isEmpty || chatJid == _activeChatJid)) {
          if (forEveryone) {
            _messages = _messages
                .map((m) => m.id == id ? m.copyWith(deletedForEveryone: true, body: '') : m)
                .toList();
          } else {
            _messages = _messages.where((m) => m.id != id).toList();
          }
          notifyListeners();
        }
        break;
      case 'message_reaction':
        final id = (data['id'] ?? '').toString();
        final chatJid = (data['chatJid'] ?? '').toString();
        if (id.isNotEmpty && (chatJid.isEmpty || chatJid == _activeChatJid)) {
          final updated = WaMessage.fromJson(data);
          var changed = false;
          _messages = _messages.map((m) {
            if (m.id != id) return m;
            changed = true;
            return m.copyWith(reactions: updated.reactions);
          }).toList();
          if (changed) notifyListeners();
        }
        break;
      case 'message_starred':
        final id = (data['id'] ?? '').toString();
        final chatJid = (data['chatJid'] ?? '').toString();
        final starred = data['starred'] == true;
        if (id.isNotEmpty && (chatJid.isEmpty || chatJid == _activeChatJid)) {
          var changed = false;
          _messages = _messages.map((m) {
            if (m.id != id) return m;
            changed = true;
            return m.copyWith(starred: starred);
          }).toList();
          if (changed) notifyListeners();
        }
        break;
      case 'receipt':
        final status = data['status']?.toString() ?? '';
        final ids = (data['messageIds'] is List)
            ? (data['messageIds'] as List).map((e) => e.toString()).toSet()
            : const <String>{};
        if (status.isNotEmpty && ids.isNotEmpty) {
          _messages = _messages.map((m) => ids.contains(m.id) ? m.copyWith(status: status) : m).toList();
          notifyListeners();
        }
        break;
      case 'presence':
        final chatJid = data['chatJid']?.toString() ?? '';
        final state = data['state']?.toString() ?? '';
        if (chatJid.isNotEmpty) {
          if (state == 'composing') {
            _typingStatusByChat[chatJid] = 'Mengetik...';
          } else {
            _typingStatusByChat.remove(chatJid);
          }
          notifyListeners();
        }
        break;
      case 'history_synced':
        unawaited(loadChats());
        break;
    }
  }

  @override
  void dispose() {
    _wsSub?.cancel();
    super.dispose();
  }
}
