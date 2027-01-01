import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import 'connection_manager.dart';
import 'whatsapp_service.dart';

enum WaChatFilter { all, unread, groups, pinned, archived }

class WhatsAppController extends ChangeNotifier {
  static const int maxForwardTargets = 5;
  static const int _maxAvatarCacheEntries = 120;

  final WhatsAppApi api;
  final ConnectionManager? connectionManager;

  WaStatus _status = const WaStatus();
  bool _loadingStatus = false;
  bool _loadingChats = false;
  bool _loadingMessages = false;
  bool _loadingOlder = false;
  bool _noMoreHistory = false;
  bool _backfillRequested = false;
  bool _syncingMetadata = false;
  bool _importingChat = false;
  String? _error;

  String? _pendingQr;
  String? _pairingCode;
  bool _disclaimerAccepted = false;

  WaChatFilter _filter = WaChatFilter.all;
  List<WaChat> _chats = const [];
  int _unreadChatsCount = 0;
  String _searchQuery = '';
  WaSearchResult? _searchResult;
  bool _searching = false;

  String? _activeChatJid;
  List<WaMessage> _messages = const [];
  WaPinnedMessage? _activePinnedMessage;
  final Map<String, String> _typingStatusByChat = {};
  final Map<String, bool> _onlineByChat = {};
  final Map<String, String> _transcriptByMsgId = {};
  final Map<String, Uint8List> _mediaCache = {};

  // Avatar LRU cache + negative cache (404s are remembered so we never spam refetch)
  final LinkedHashMap<String, Uint8List> _avatarCache = LinkedHashMap();
  final Set<String> _avatarMissing = {};
  final Set<String> _avatarLoading = {};

  // Sticker library cache
  List<WaStickerItem> _recentStickers = const [];
  List<WaStickerItem> _favoriteStickers = const [];
  bool _loadingStickers = false;
  final Map<String, Uint8List> _stickerBytesCache = {};
  final Set<String> _stickerMissing = {};
  final Set<String> _stickerLoading = {};
  final Set<String> _favoriteStickerIds = {};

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
  bool get loadingOlder => _loadingOlder;
  bool get noMoreHistory => _noMoreHistory;
  bool get syncingMetadata => _syncingMetadata;
  bool get importingChat => _importingChat;
  String? get error => _error;
  String? get pendingQr => _pendingQr ?? _status.pendingQr;
  String? get pairingCode => _pairingCode;
  bool get disclaimerAccepted => _disclaimerAccepted;
  WaChatFilter get filter => _filter;
  List<WaChat> get chats => _chats;
  int get unreadChatsCount => _unreadChatsCount;
  String get searchQuery => _searchQuery;
  WaSearchResult? get searchResult => _searchResult;
  bool get searching => _searching;
  String? get activeChatJid => _activeChatJid;
  List<WaMessage> get messages => _messages;
  WaPinnedMessage? get activePinnedMessage => _activePinnedMessage;
  WaMessage? get replyingTo => _replyingTo;
  WaMessage? get editingMessage => _editingMessage;
  List<WaSmartReplyDraft> get smartReplies => _smartReplies;
  bool get loadingSmartReplies => _loadingSmartReplies;
  List<WaStickerItem> get recentStickers => _recentStickers;
  List<WaStickerItem> get favoriteStickers => _favoriteStickers;
  bool get loadingStickers => _loadingStickers;

  WaChat? chatByJid(String jid) {
    for (final c in _chats) {
      if (c.jid == jid) return c;
    }
    return null;
  }

  String? typingStatusFor(String chatJid) => _typingStatusByChat[chatJid];
  bool isChatOnline(String chatJid) =>
      _onlineByChat[chatJid] == true || (chatByJid(chatJid)?.online == true);
  String? transcriptFor(String messageId) => _transcriptByMsgId[messageId];
  Uint8List? cachedMediaFor(String messageId) => _mediaCache[messageId];

  Uint8List? cachedAvatarFor(String jid) {
    final existing = _avatarCache.remove(jid);
    if (existing != null) {
      _avatarCache[jid] = existing;
    }
    return existing;
  }

  bool isAvatarMissing(String jid) => _avatarMissing.contains(jid);

  Future<Uint8List?> fetchAvatarLazy(String jid) async {
    if (jid.isEmpty) return null;
    final cached = cachedAvatarFor(jid);
    if (cached != null) return cached;
    if (_avatarMissing.contains(jid) || _avatarLoading.contains(jid)) return null;

    _avatarLoading.add(jid);
    try {
      final bytes = await api.getAvatar(jid);
      if (bytes != null && bytes.isNotEmpty) {
        _avatarMissing.remove(jid);
        _avatarCache.remove(jid);
        _avatarCache[jid] = bytes;
        while (_avatarCache.length > _maxAvatarCacheEntries) {
          _avatarCache.remove(_avatarCache.keys.first);
        }
        notifyListeners();
        return bytes;
      } else {
        _avatarMissing.add(jid);
        return null;
      }
    } catch (_) {
      _avatarMissing.add(jid);
      return null;
    } finally {
      _avatarLoading.remove(jid);
    }
  }

  Uint8List? cachedStickerBytes(String stickerId) => _stickerBytesCache[stickerId];

  Future<Uint8List?> downloadStickerFileLazy(String stickerId) async {
    if (stickerId.isEmpty) return null;
    if (_stickerBytesCache.containsKey(stickerId)) return _stickerBytesCache[stickerId];
    if (_stickerMissing.contains(stickerId) || _stickerLoading.contains(stickerId)) return null;

    _stickerLoading.add(stickerId);
    try {
      final bytes = await api.downloadStickerFile(stickerId);
      if (bytes != null && bytes.isNotEmpty) {
        _stickerBytesCache[stickerId] = bytes;
        notifyListeners();
        return bytes;
      }
      _stickerMissing.add(stickerId);
      return null;
    } catch (_) {
      _stickerMissing.add(stickerId);
      return null;
    } finally {
      _stickerLoading.remove(stickerId);
    }
  }

  bool isStickerFavorite(String stickerId) => _favoriteStickerIds.contains(stickerId);

  static List<WaChat> _sortChatsPinnedFirst(List<WaChat> list) {
    final sorted = List<WaChat>.from(list);
    sorted.sort((a, b) {
      if (a.pinned != b.pinned) {
        return a.pinned ? -1 : 1;
      }
      if (a.pinned && b.pinned && a.pinnedAt != b.pinnedAt) {
        return b.pinnedAt.compareTo(a.pinnedAt);
      }
      return b.lastMessageTs.compareTo(a.lastMessageTs);
    });
    return sorted;
  }

  void _syncUnreadCountFromChats() {
    if (_filter == WaChatFilter.all) {
      _unreadChatsCount = _chats.where((c) => !c.archived && c.unreadCount > 0).length;
    } else if (_filter == WaChatFilter.unread) {
      _unreadChatsCount = _chats.where((c) => !c.archived && c.unreadCount > 0).length;
    }
  }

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
      _error = 'Accept the security disclaimer first.';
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
    _error = res.error ?? 'Failed to create pairing QR';
    notifyListeners();
    return false;
  }

  Future<bool> requestPairingCode(String phoneNumber) async {
    if (!_disclaimerAccepted) {
      _error = 'Accept the security disclaimer first.';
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
    _error = res.error ?? 'Failed to request 8-digit code';
    notifyListeners();
    return false;
  }

  Future<void> logout() async {
    await api.logout();
    _status = const WaStatus(running: true, connected: false, paired: false);
    _chats = const [];
    _unreadChatsCount = 0;
    _messages = const [];
    _activeChatJid = null;
    _activePinnedMessage = null;
    _pendingQr = null;
    _pairingCode = null;
    _avatarCache.clear();
    _avatarMissing.clear();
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
      final fetched = await api.listChats(filter: _filter.name, limit: 80);
      _chats = _sortChatsPinnedFirst(fetched);
      _syncUnreadCountFromChats();
    } catch (e) {
      _error = e.toString();
    } finally {
      _loadingChats = false;
      notifyListeners();
    }
  }

  Future<WaSyncMetadataResult> syncMetadata() async {
    _syncingMetadata = true;
    notifyListeners();
    try {
      final res = await api.syncMetadata();
      if (res.ok) {
        _avatarMissing.clear();
        await loadChats();
      }
      return res;
    } finally {
      _syncingMetadata = false;
      notifyListeners();
    }
  }

  Future<WaImportExportResult> importChatExport({
    required String fileName,
    required Uint8List bytes,
    String? chatName,
    String? jid,
  }) async {
    _importingChat = true;
    notifyListeners();
    try {
      final res = await api.importChatExport(
        fileName: fileName,
        bytes: bytes,
        chatName: chatName,
        jid: jid,
      );
      if (res.ok) {
        await loadChats();
      }
      return res;
    } finally {
      _importingChat = false;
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

  WaPinnedMessage? _initialPinnedFromChat(String chatJid) {
    final c = chatByJid(chatJid);
    if (c != null && c.pinnedMessageText.isNotEmpty) {
      return WaPinnedMessage(id: c.pinnedMessageId, text: c.pinnedMessageText);
    }
    return null;
  }

  Future<void> openChat(String chatJid) async {
    _activeChatJid = chatJid;
    _replyingTo = null;
    _editingMessage = null;
    _smartReplies = const [];
    _loadingMessages = true;
    _loadingOlder = false;
    _noMoreHistory = false;
    _backfillRequested = false;
    _activePinnedMessage = _initialPinnedFromChat(chatJid);
    notifyListeners();
    try {
      _messages = await api.getMessages(chatJid, limit: 50);
      final apiPinned = api.lastPinnedMessage(chatJid);
      if (apiPinned != null && apiPinned.text.isNotEmpty) {
        _activePinnedMessage = apiPinned;
      }
      // Isolated human-driven read receipt: failure MUST NEVER block or error out rendering the chat!
      try {
        await api.markRead(chatJid);
        _chats = _chats
            .map((c) => c.jid == chatJid ? c.copyWith(unreadCount: 0) : c)
            .toList();
        _syncUnreadCountFromChats();
      } catch (_) {
        // Intentionally ignored so read-receipt errors never break message rendering.
      }
    } finally {
      _loadingMessages = false;
      notifyListeners();
    }
  }

  Future<({int addedCount, bool backfillSent, bool noMoreHistory})> loadOlderMessages() async {
    final jid = _activeChatJid;
    if (jid == null || _loadingMessages || _loadingOlder) {
      return (addedCount: 0, backfillSent: false, noMoreHistory: _noMoreHistory);
    }
    _loadingOlder = true;
    notifyListeners();
    try {
      final oldestTs = _messages.isNotEmpty ? _messages.first.timestamp : 0;
      final older = await api.getMessages(jid, beforeTs: oldestTs, limit: 40);
      final existingIds = _messages.map((m) => m.id).toSet();
      final freshOlder = older.where((m) => !existingIds.contains(m.id)).toList();

      if (freshOlder.isNotEmpty) {
        _messages = [...freshOlder, ..._messages];
        _backfillRequested = false;
        _noMoreHistory = false;
        return (addedCount: freshOlder.length, backfillSent: false, noMoreHistory: false);
      }

      if (!_backfillRequested) {
        final ok = await api.requestBackfill(jid);
        _backfillRequested = true;
        if (ok) {
          return (addedCount: 0, backfillSent: true, noMoreHistory: false);
        }
      }

      _noMoreHistory = true;
      return (addedCount: 0, backfillSent: false, noMoreHistory: true);
    } catch (_) {
      return (addedCount: 0, backfillSent: false, noMoreHistory: _noMoreHistory);
    } finally {
      _loadingOlder = false;
      notifyListeners();
    }
  }

  Future<({bool ok, String? error})> sendText(String chatJid, String text) async {
    final clean = text.trim();
    if (clean.isEmpty) return (ok: false, error: 'Message is empty');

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
    return (ok: false, error: res.error ?? 'Failed to send message');
  }

  Future<void> loadStickers() async {
    _loadingStickers = true;
    notifyListeners();
    try {
      final res = await api.listStickers();
      if (res.ok) {
        _recentStickers = res.recent;
        _favoriteStickers = res.favorite;
        _favoriteStickerIds
          ..clear()
          ..addAll(res.favorite.map((s) => s.id))
          ..addAll(res.recent.where((s) => s.favorite).map((s) => s.id));
      }
    } finally {
      _loadingStickers = false;
      notifyListeners();
    }
  }

  Future<bool> toggleStickerFavorite(String stickerId, {bool? favorite}) async {
    if (stickerId.isEmpty) return false;
    final nextFav = favorite ?? !_favoriteStickerIds.contains(stickerId);
    final ok = await api.setStickerFavorite(stickerId, nextFav);
    if (ok) {
      if (nextFav) {
        _favoriteStickerIds.add(stickerId);
      } else {
        _favoriteStickerIds.remove(stickerId);
      }
      _recentStickers = _recentStickers
          .map((s) => s.id == stickerId ? s.copyWith(favorite: nextFav) : s)
          .toList();
      if (nextFav) {
        if (!_favoriteStickers.any((s) => s.id == stickerId)) {
          final existing = _recentStickers.where((s) => s.id == stickerId).firstOrNull;
          _favoriteStickers = [
            (existing ?? WaStickerItem(id: stickerId, favorite: true)).copyWith(favorite: true),
            ..._favoriteStickers,
          ];
        }
      } else {
        _favoriteStickers = _favoriteStickers.where((s) => s.id != stickerId).toList();
      }
      notifyListeners();
    }
    return ok;
  }

  Future<({bool ok, String? error})> sendSticker(
    String chatJid, {
    String? stickerId,
    Uint8List? bytes,
    String mimeType = 'image/webp',
    bool animated = false,
  }) async {
    final quoted = _replyingTo;
    final res = await api.sendSticker(
      chatJid,
      stickerId: stickerId,
      bytes: bytes,
      mimeType: mimeType,
      animated: animated,
      replyToId: quoted?.id,
    );
    if (res.ok) {
      _replyingTo = null;
      final msgId = res.messageId ?? 'sticker-${DateTime.now().millisecondsSinceEpoch}';
      final cachedBytes = bytes ?? (stickerId != null ? _stickerBytesCache[stickerId] : null);
      if (cachedBytes != null) {
        _mediaCache[msgId] = cachedBytes;
      }
      final newMsg = WaMessage(
        id: msgId,
        chatJid: chatJid,
        fromMe: true,
        timestamp: res.timestamp > 0 ? res.timestamp : DateTime.now().millisecondsSinceEpoch ~/ 1000,
        msgType: 'sticker',
        mediaMime: mimeType,
        stickerId: stickerId ?? '',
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
    return (ok: false, error: res.error ?? 'Failed to send sticker');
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
      return (ok: false, error: 'The 15-minute edit window has passed.');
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
      return (ok: false, forwardedCount: 0, error: 'Forward up to $maxForwardTargets chats at a time.');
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

  bool _matchesCurrentFilter(WaChat c) {
    return switch (_filter) {
      WaChatFilter.all => !c.archived,
      WaChatFilter.unread => !c.archived && c.unreadCount > 0,
      WaChatFilter.groups => !c.archived && c.isGroup,
      WaChatFilter.pinned => !c.archived && c.pinned,
      WaChatFilter.archived => c.archived,
    };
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
    final nextChat = updated ??
        chat.copyWith(
          pinned: pinned,
          muted: muted,
          archived: archived,
          excludeFromNara: excludeFromNara,
          unreadCount: unreadCount,
        );

    final nextList = List<WaChat>.from(_chats);
    final idx = nextList.indexWhere((c) => c.jid == chat.jid);
    if (_matchesCurrentFilter(nextChat)) {
      if (idx >= 0) {
        nextList[idx] = nextChat;
      } else {
        nextList.add(nextChat);
      }
    } else if (idx >= 0) {
      nextList.removeAt(idx);
    }

    _chats = _sortChatsPinnedFirst(nextList);
    _syncUnreadCountFromChats();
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
        _unreadChatsCount = 0;
        _messages = const [];
        _activePinnedMessage = null;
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
            _typingStatusByChat[chatJid] = 'Typing...';
            _onlineByChat[chatJid] = true;
          } else if (state == 'available') {
            _typingStatusByChat.remove(chatJid);
            _onlineByChat[chatJid] = true;
          } else {
            _typingStatusByChat.remove(chatJid);
            _onlineByChat[chatJid] = false;
          }
          notifyListeners();
        }
        break;
      case 'chat_updated':
        final chatJid = (data['jid'] ?? data['chatJid'] ?? '').toString();
        if (chatJid.isNotEmpty && chatJid == _activeChatJid) {
          final hasPinnedKey =
              data.containsKey('pinnedMessageText') || data.containsKey('pinnedMessageId');
          if (hasPinnedKey) {
            final pmId = (data['pinnedMessageId'] ?? '').toString();
            final pmText = (data['pinnedMessageText'] ?? '').toString();
            _activePinnedMessage = pmText.isNotEmpty
                ? WaPinnedMessage(id: pmId, text: pmText)
                : null;
            notifyListeners();
          }
        }
        unawaited(loadChats());
        break;
      case 'metadata_synced':
        _avatarMissing.clear();
        unawaited(loadChats());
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
