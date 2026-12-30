import 'dart:convert';
import 'dart:typed_data';

import 'api_client.dart';
import 'connection_manager.dart';

class WaStatus {
  final bool running;
  final bool connected;
  final bool paired;
  final String? jid;
  final String? lid;
  final String? phone;
  final String? pushName;
  final String? pendingQr;
  final String? lastError;

  const WaStatus({
    this.running = false,
    this.connected = false,
    this.paired = false,
    this.jid,
    this.lid,
    this.phone,
    this.pushName,
    this.pendingQr,
    this.lastError,
  });

  factory WaStatus.fromJson(Map<String, dynamic> j) => WaStatus(
        running: j['running'] == true,
        connected: j['connected'] == true,
        paired: j['paired'] == true,
        jid: j['jid']?.toString(),
        lid: j['lid']?.toString(),
        phone: j['phone']?.toString(),
        pushName: j['pushName']?.toString(),
        pendingQr: j['pendingQr']?.toString(),
        lastError: j['lastError']?.toString(),
      );
}

class WaChat {
  final String jid;
  final String lid;
  final String phone;
  final String displayName;
  final bool isGroup;
  final int unreadCount;
  final bool pinned;
  final int pinnedAt;
  final bool muted;
  final bool archived;
  final bool excludeFromNara;
  final int lastMessageTs;
  final String lastMessagePreview;
  final String pinnedMessageId;
  final String pinnedMessageText;
  final bool online;

  const WaChat({
    required this.jid,
    this.lid = '',
    this.phone = '',
    required this.displayName,
    this.isGroup = false,
    this.unreadCount = 0,
    this.pinned = false,
    this.pinnedAt = 0,
    this.muted = false,
    this.archived = false,
    this.excludeFromNara = false,
    this.lastMessageTs = 0,
    this.lastMessagePreview = '',
    this.pinnedMessageId = '',
    this.pinnedMessageText = '',
    this.online = false,
  });

  factory WaChat.fromJson(Map<String, dynamic> j) => WaChat(
        jid: (j['jid'] ?? '').toString(),
        lid: (j['lid'] ?? '').toString(),
        phone: (j['phone'] ?? '').toString(),
        displayName: (j['displayName'] ?? j['jid'] ?? '').toString(),
        isGroup: j['isGroup'] == true,
        unreadCount: (j['unreadCount'] is num) ? (j['unreadCount'] as num).toInt() : 0,
        pinned: j['pinned'] == true,
        pinnedAt: (j['pinnedAt'] is num) ? (j['pinnedAt'] as num).toInt() : 0,
        muted: j['muted'] == true,
        archived: j['archived'] == true,
        excludeFromNara: j['excludeFromNara'] == true,
        lastMessageTs: (j['lastMessageTs'] is num) ? (j['lastMessageTs'] as num).toInt() : 0,
        lastMessagePreview: (j['lastMessagePreview'] ?? '').toString(),
        pinnedMessageId: (j['pinnedMessageId'] ?? '').toString(),
        pinnedMessageText: (j['pinnedMessageText'] ?? '').toString(),
        online: j['online'] == true,
      );

  WaChat copyWith({
    String? displayName,
    int? unreadCount,
    bool? pinned,
    int? pinnedAt,
    bool? muted,
    bool? archived,
    bool? excludeFromNara,
    int? lastMessageTs,
    String? lastMessagePreview,
    String? pinnedMessageId,
    String? pinnedMessageText,
    bool? online,
  }) =>
      WaChat(
        jid: jid,
        lid: lid,
        phone: phone,
        displayName: displayName ?? this.displayName,
        isGroup: isGroup,
        unreadCount: unreadCount ?? this.unreadCount,
        pinned: pinned ?? this.pinned,
        pinnedAt: pinnedAt ?? this.pinnedAt,
        muted: muted ?? this.muted,
        archived: archived ?? this.archived,
        excludeFromNara: excludeFromNara ?? this.excludeFromNara,
        lastMessageTs: lastMessageTs ?? this.lastMessageTs,
        lastMessagePreview: lastMessagePreview ?? this.lastMessagePreview,
        pinnedMessageId: pinnedMessageId ?? this.pinnedMessageId,
        pinnedMessageText: pinnedMessageText ?? this.pinnedMessageText,
        online: online ?? this.online,
      );
}

class WaPinnedMessage {
  final String id;
  final String text;

  const WaPinnedMessage({
    required this.id,
    required this.text,
  });

  factory WaPinnedMessage.fromJson(Map<String, dynamic> j) => WaPinnedMessage(
        id: (j['id'] ?? '').toString(),
        text: (j['text'] ?? '').toString(),
      );
}

class WaSyncMetadataResult {
  final bool ok;
  final int updatedContacts;
  final int updatedGroups;
  final int updatedPinned;
  final String? error;

  const WaSyncMetadataResult({
    required this.ok,
    this.updatedContacts = 0,
    this.updatedGroups = 0,
    this.updatedPinned = 0,
    this.error,
  });

  factory WaSyncMetadataResult.fromJson(Map<String, dynamic> j) => WaSyncMetadataResult(
        ok: j['ok'] == true,
        updatedContacts: (j['updatedContacts'] is num) ? (j['updatedContacts'] as num).toInt() : 0,
        updatedGroups: (j['updatedGroups'] is num) ? (j['updatedGroups'] as num).toInt() : 0,
        updatedPinned: (j['updatedPinned'] is num) ? (j['updatedPinned'] as num).toInt() : 0,
        error: j['error']?.toString(),
      );
}

class WaStickerItem {
  final String id;
  final String sha256;
  final String mimeType;
  final bool animated;
  final bool favorite;
  final int lastUsedTs;

  const WaStickerItem({
    required this.id,
    this.sha256 = '',
    this.mimeType = 'image/webp',
    this.animated = false,
    this.favorite = false,
    this.lastUsedTs = 0,
  });

  factory WaStickerItem.fromJson(Map<String, dynamic> j) => WaStickerItem(
        id: (j['id'] ?? '').toString(),
        sha256: (j['sha256'] ?? '').toString(),
        mimeType: (j['mimeType'] ?? 'image/webp').toString(),
        animated: j['animated'] == true,
        favorite: j['favorite'] == true,
        lastUsedTs: (j['lastUsedTs'] is num) ? (j['lastUsedTs'] as num).toInt() : 0,
      );

  WaStickerItem copyWith({bool? favorite, int? lastUsedTs}) => WaStickerItem(
        id: id,
        sha256: sha256,
        mimeType: mimeType,
        animated: animated,
        favorite: favorite ?? this.favorite,
        lastUsedTs: lastUsedTs ?? this.lastUsedTs,
      );
}

class WaStickersResult {
  final bool ok;
  final List<WaStickerItem> recent;
  final List<WaStickerItem> favorite;
  final String? error;

  const WaStickersResult({
    required this.ok,
    this.recent = const [],
    this.favorite = const [],
    this.error,
  });

  factory WaStickersResult.fromJson(Map<String, dynamic> j) => WaStickersResult(
        ok: j['ok'] == true,
        recent: (j['recent'] is List)
            ? (j['recent'] as List).whereType<Map<String, dynamic>>().map(WaStickerItem.fromJson).toList()
            : const [],
        favorite: (j['favorite'] is List)
            ? (j['favorite'] as List).whereType<Map<String, dynamic>>().map(WaStickerItem.fromJson).toList()
            : const [],
        error: j['error']?.toString(),
      );
}

class WaImportExportResult {
  final bool ok;
  final int importedCount;
  final int skippedDuplicates;
  final String chatJid;
  final String displayName;
  final String? error;

  const WaImportExportResult({
    required this.ok,
    this.importedCount = 0,
    this.skippedDuplicates = 0,
    this.chatJid = '',
    this.displayName = '',
    this.error,
  });

  factory WaImportExportResult.fromJson(Map<String, dynamic> j) => WaImportExportResult(
        ok: j['ok'] == true,
        importedCount: (j['importedCount'] is num) ? (j['importedCount'] as num).toInt() : 0,
        skippedDuplicates: (j['skippedDuplicates'] is num) ? (j['skippedDuplicates'] as num).toInt() : 0,
        chatJid: (j['chatJid'] ?? '').toString(),
        displayName: (j['displayName'] ?? '').toString(),
        error: j['error']?.toString(),
      );
}

class WaMessage {
  final String id;
  final String chatJid;
  final String senderJid;
  final String senderLid;
  final String senderName;
  final bool fromMe;
  final int timestamp;
  final String msgType; // text, image, document, sticker, audio, ptt, video
  final String body;
  final String caption;
  final String quotedId;
  final String quotedBody;
  final String quotedSender;
  final String mediaMime;
  final String mediaFilename;
  final int mediaSize;
  final int mediaDurationSec;
  final String status; // pending, sent, delivered, read
  final bool starred;
  final bool edited;
  final int editedAt;
  final bool deletedForEveryone;
  final bool deletedForMe;
  final Map<String, String> reactions;
  final String stickerId;

  const WaMessage({
    required this.id,
    required this.chatJid,
    this.senderJid = '',
    this.senderLid = '',
    this.senderName = '',
    this.fromMe = false,
    required this.timestamp,
    this.msgType = 'text',
    this.body = '',
    this.caption = '',
    this.quotedId = '',
    this.quotedBody = '',
    this.quotedSender = '',
    this.mediaMime = '',
    this.mediaFilename = '',
    this.mediaSize = 0,
    this.mediaDurationSec = 0,
    this.status = 'sent',
    this.starred = false,
    this.edited = false,
    this.editedAt = 0,
    this.deletedForEveryone = false,
    this.deletedForMe = false,
    this.reactions = const {},
    this.stickerId = '',
  });

  /// Returns remaining seconds inside WhatsApp's 15-minute edit window (0 if expired or not own text message).
  int editRemainingSeconds([DateTime? now]) {
    if (!fromMe || deletedForEveryone || msgType != 'text') return 0;
    final current = (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
    const windowSec = 15 * 60;
    final elapsed = current - timestamp;
    if (elapsed < 0) return windowSec;
    final rem = windowSec - elapsed;
    return rem > 0 ? rem : 0;
  }

  bool canEdit([DateTime? now]) => editRemainingSeconds(now) > 0;

  factory WaMessage.fromJson(Map<String, dynamic> j) {
    final rx = <String, String>{};
    if (j['reactions'] is Map) {
      (j['reactions'] as Map).forEach((k, v) {
        if (k != null && v != null && v.toString().isNotEmpty) {
          rx[k.toString()] = v.toString();
        }
      });
    }
    return WaMessage(
      id: (j['id'] ?? '').toString(),
      chatJid: (j['chatJid'] ?? '').toString(),
      senderJid: (j['senderJid'] ?? '').toString(),
      senderLid: (j['senderLid'] ?? '').toString(),
      senderName: (j['senderName'] ?? '').toString(),
      fromMe: j['fromMe'] == true,
      timestamp: (j['timestamp'] is num) ? (j['timestamp'] as num).toInt() : 0,
      msgType: (j['msgType'] ?? 'text').toString(),
      body: (j['body'] ?? '').toString(),
      caption: (j['caption'] ?? '').toString(),
      quotedId: (j['quotedId'] ?? '').toString(),
      quotedBody: (j['quotedBody'] ?? '').toString(),
      quotedSender: (j['quotedSender'] ?? '').toString(),
      mediaMime: (j['mediaMime'] ?? '').toString(),
      mediaFilename: (j['mediaFilename'] ?? '').toString(),
      mediaSize: (j['mediaSize'] is num) ? (j['mediaSize'] as num).toInt() : 0,
      mediaDurationSec: (j['mediaDurationSec'] is num) ? (j['mediaDurationSec'] as num).toInt() : 0,
      status: (j['status'] ?? 'sent').toString(),
      starred: j['starred'] == true,
      edited: j['edited'] == true,
      editedAt: (j['editedAt'] is num) ? (j['editedAt'] as num).toInt() : 0,
      deletedForEveryone: j['deletedForEveryone'] == true,
      deletedForMe: j['deletedForMe'] == true,
      reactions: rx,
      stickerId: (j['stickerId'] ?? '').toString(),
    );
  }

  WaMessage copyWith({
    String? body,
    String? status,
    bool? starred,
    bool? edited,
    int? editedAt,
    bool? deletedForEveryone,
    bool? deletedForMe,
    Map<String, String>? reactions,
    String? stickerId,
  }) =>
      WaMessage(
        id: id,
        chatJid: chatJid,
        senderJid: senderJid,
        senderLid: senderLid,
        senderName: senderName,
        fromMe: fromMe,
        timestamp: timestamp,
        msgType: msgType,
        body: body ?? this.body,
        caption: caption,
        quotedId: quotedId,
        quotedBody: quotedBody,
        quotedSender: quotedSender,
        mediaMime: mediaMime,
        mediaFilename: mediaFilename,
        mediaSize: mediaSize,
        mediaDurationSec: mediaDurationSec,
        status: status ?? this.status,
        starred: starred ?? this.starred,
        edited: edited ?? this.edited,
        editedAt: editedAt ?? this.editedAt,
        deletedForEveryone: deletedForEveryone ?? this.deletedForEveryone,
        deletedForMe: deletedForMe ?? this.deletedForMe,
        reactions: reactions ?? this.reactions,
        stickerId: stickerId ?? this.stickerId,
      );
}

class WaSearchResult {
  final String query;
  final List<WaChat> chats;
  final List<WaMessage> messages;

  const WaSearchResult({
    required this.query,
    this.chats = const [],
    this.messages = const [],
  });

  factory WaSearchResult.fromJson(Map<String, dynamic> j) => WaSearchResult(
        query: (j['query'] ?? '').toString(),
        chats: (j['chats'] is List)
            ? (j['chats'] as List).whereType<Map<String, dynamic>>().map(WaChat.fromJson).toList()
            : const [],
        messages: (j['messages'] is List)
            ? (j['messages'] as List).whereType<Map<String, dynamic>>().map(WaMessage.fromJson).toList()
            : const [],
      );
}

class WaChatSummary {
  final bool ok;
  final String chatJid;
  final String chatName;
  final String summary;
  final List<String> actionItems;
  final List<String> links;
  final String? error;
  final int statusCode;

  const WaChatSummary({
    required this.ok,
    required this.chatJid,
    this.chatName = '',
    this.summary = '',
    this.actionItems = const [],
    this.links = const [],
    this.error,
    this.statusCode = 200,
  });

  factory WaChatSummary.fromJson(Map<String, dynamic> j) => WaChatSummary(
        ok: j['ok'] == true,
        chatJid: (j['chatJid'] ?? '').toString(),
        chatName: (j['chatName'] ?? '').toString(),
        summary: (j['summary'] ?? '').toString(),
        actionItems: (j['actionItems'] is List) ? (j['actionItems'] as List).map((e) => e.toString()).toList() : const [],
        links: (j['links'] is List) ? (j['links'] as List).map((e) => e.toString()).toList() : const [],
        error: j['error']?.toString(),
        statusCode: (j['statusCode'] is num) ? (j['statusCode'] as num).toInt() : 200,
      );
}

class WaUnreadDigestItem {
  final String chatJid;
  final String chatName;
  final int unreadCount;
  final String summary;

  const WaUnreadDigestItem({
    required this.chatJid,
    required this.chatName,
    required this.unreadCount,
    required this.summary,
  });

  factory WaUnreadDigestItem.fromJson(Map<String, dynamic> j) => WaUnreadDigestItem(
        chatJid: (j['chatJid'] ?? '').toString(),
        chatName: (j['chatName'] ?? '').toString(),
        unreadCount: (j['unreadCount'] is num) ? (j['unreadCount'] as num).toInt() : 0,
        summary: (j['summary'] ?? '').toString(),
      );
}

class WaUnreadDigest {
  final bool ok;
  final int totalUnreadChats;
  final int skippedPrivacyCount;
  final List<WaUnreadDigestItem> items;
  final String summary;
  final String spokenText;
  final String? error;

  const WaUnreadDigest({
    required this.ok,
    this.totalUnreadChats = 0,
    this.skippedPrivacyCount = 0,
    this.items = const [],
    this.summary = '',
    this.spokenText = '',
    this.error,
  });

  factory WaUnreadDigest.fromJson(Map<String, dynamic> j) => WaUnreadDigest(
        ok: j['ok'] == true,
        totalUnreadChats: (j['totalUnreadChats'] is num) ? (j['totalUnreadChats'] as num).toInt() : 0,
        skippedPrivacyCount: (j['skippedPrivacyCount'] is num) ? (j['skippedPrivacyCount'] as num).toInt() : 0,
        items: (j['items'] is List)
            ? (j['items'] as List).whereType<Map<String, dynamic>>().map(WaUnreadDigestItem.fromJson).toList()
            : const [],
        summary: (j['summary'] ?? '').toString(),
        spokenText: (j['spokenText'] ?? '').toString(),
        error: j['error']?.toString(),
      );
}

class WaSmartReplyDraft {
  final String style;
  final String label;
  final String text;

  const WaSmartReplyDraft({
    required this.style,
    required this.label,
    required this.text,
  });

  factory WaSmartReplyDraft.fromJson(Map<String, dynamic> j) => WaSmartReplyDraft(
        style: (j['style'] ?? '').toString(),
        label: (j['label'] ?? '').toString(),
        text: (j['text'] ?? '').toString(),
      );
}

class WaPendingSendAction {
  final String type;
  final String jid;
  final String contactName;
  final String text;

  const WaPendingSendAction({
    this.type = 'wa_send',
    required this.jid,
    required this.contactName,
    required this.text,
  });

  factory WaPendingSendAction.fromJson(Map<String, dynamic> j) => WaPendingSendAction(
        type: (j['type'] ?? 'wa_send').toString(),
        jid: (j['jid'] ?? '').toString(),
        contactName: (j['contactName'] ?? j['jid'] ?? '').toString(),
        text: (j['text'] ?? '').toString(),
      );

  WaPendingSendAction copyWith({String? text}) => WaPendingSendAction(
        type: type,
        jid: jid,
        contactName: contactName,
        text: text ?? this.text,
      );
}

/// Abstract backend interface for WhatsApp operations (mockable cleanly in widget/unit tests).
abstract class WhatsAppApi {
  Future<WaStatus> getStatus();
  Future<({bool ok, String? qr, String? error})> startQrPairing();
  Future<({bool ok, String? code, String? error})> requestPairingCode(String phone);
  Future<bool> logout();

  Future<List<WaChat>> listChats({String filter = 'all', int limit = 50, int offset = 0});
  Future<WaSearchResult> search(String query, {int limit = 30});
  Future<List<WaMessage>> getMessages(String chatJid, {int beforeTs = 0, int limit = 50});
  Future<bool> requestBackfill(String chatJid);

  Future<({bool ok, String? messageId, int timestamp, String? error})> sendText(
    String chatJid,
    String text, {
    String? quotedId,
  });

  Future<({bool ok, String? messageId, int timestamp, String? error})> sendMedia(
    String chatJid, {
    required Uint8List bytes,
    required String mediaType,
    required String mimeType,
    required String fileName,
    String? caption,
    bool ptt = false,
    int durationSec = 0,
    String? quotedId,
  });

  Future<({bool ok, String? messageId, String? error})> attachPcFile(
    String chatJid, {
    String? root,
    String? path,
    String? clipDropFileName,
    String? caption,
    String? quotedId,
  });

  Future<bool> react(String messageId, String chatJid, String emoji);
  Future<({bool ok, String? error})> editMessage(String messageId, String chatJid, String newText, {int? sentTimestamp});
  Future<bool> deleteMessage(String messageId, String chatJid, {bool forEveryone = false});
  Future<({bool ok, int forwardedCount, String? error})> forwardMessage(
    String messageId,
    String chatJid,
    List<String> targetJids,
  );
  Future<bool> starMessage(String messageId, String chatJid, bool starred);
  Future<WaChat?> patchChatFlags(
    String chatJid, {
    bool? pinned,
    bool? muted,
    bool? archived,
    bool? excludeFromNara,
    int? unreadCount,
  });
  Future<bool> markRead(String chatJid);
  Future<bool> sendTyping(String chatJid, bool typing);
  Future<Uint8List?> downloadMedia(String messageId, {String? chatJid});

  Future<WaChatSummary> summarizeChat(String chatJid, {int limit = 40});
  Future<WaUnreadDigest> getUnreadDigest();
  Future<({bool ok, List<WaSmartReplyDraft> drafts, String? error})> getSmartReplies(String chatJid);
  Future<({bool ok, String text, String? error})> transcribeVoiceNote(String messageId, String chatJid);

  // v0.23.1 endpoints
  WaPinnedMessage? lastPinnedMessage(String chatJid) => null;
  Future<WaSyncMetadataResult> syncMetadata();
  Future<Uint8List?> getAvatar(String jid);
  Future<WaStickersResult> listStickers();
  Future<Uint8List?> downloadStickerFile(String stickerId);
  Future<bool> setStickerFavorite(String stickerId, bool favorite);
  Future<({bool ok, String? messageId, int timestamp, String? error})> sendSticker(
    String chatJid, {
    String? stickerId,
    Uint8List? bytes,
    String mimeType = 'image/webp',
    bool animated = false,
    String? replyToId,
  });
  Future<WaImportExportResult> importChatExport({
    required String fileName,
    required Uint8List bytes,
    String? chatName,
    String? jid,
  });
}

class WhatsAppService implements WhatsAppApi {
  final ConnectionManager connectionManager;
  final Map<String, WaPinnedMessage> _lastPinnedByChat = {};

  WhatsAppService(this.connectionManager);

  @override
  WaPinnedMessage? lastPinnedMessage(String chatJid) => _lastPinnedByChat[chatJid];

  ({String baseUrl, dynamic creds})? _requireOnline() {
    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;
    if (baseUrl == null || creds == null || !connectionManager.status.isOnline) {
      return null;
    }
    return (baseUrl: baseUrl, creds: creds);
  }

  @override
  Future<WaStatus> getStatus() async {
    final ctx = _requireOnline();
    if (ctx == null) return const WaStatus(lastError: 'PC offline');
    final resp = await connectionManager.apiClient.signedGet(
      baseUrl: ctx.baseUrl,
      pathAndQuery: '/api/v1/whatsapp/status',
      creds: ctx.creds,
      timeout: const Duration(seconds: 8),
    );
    final st = resp['status'];
    if (st is Map<String, dynamic>) return WaStatus.fromJson(st);
    return const WaStatus();
  }

  @override
  Future<({bool ok, String? qr, String? error})> startQrPairing() async {
    final ctx = _requireOnline();
    if (ctx == null) return (ok: false, qr: null, error: 'PC offline');
    try {
      final resp = await connectionManager.apiClient.signedPost(
        baseUrl: ctx.baseUrl,
        pathAndQuery: '/api/v1/whatsapp/pair/qr',
        creds: ctx.creds,
        payload: const {},
        timeout: const Duration(seconds: 15),
      );
      return (ok: resp['ok'] == true, qr: resp['qr']?.toString(), error: resp['error']?.toString());
    } on CoreDeckApiException catch (e) {
      return (ok: false, qr: null, error: e.message);
    }
  }

  @override
  Future<({bool ok, String? code, String? error})> requestPairingCode(String phone) async {
    final ctx = _requireOnline();
    if (ctx == null) return (ok: false, code: null, error: 'PC offline');
    try {
      final resp = await connectionManager.apiClient.signedPost(
        baseUrl: ctx.baseUrl,
        pathAndQuery: '/api/v1/whatsapp/pair/code',
        creds: ctx.creds,
        payload: {'phone': phone},
        timeout: const Duration(seconds: 15),
      );
      return (ok: resp['ok'] == true, code: resp['code']?.toString(), error: resp['error']?.toString());
    } on CoreDeckApiException catch (e) {
      return (ok: false, code: null, error: e.message);
    }
  }

  @override
  Future<bool> logout() async {
    final ctx = _requireOnline();
    if (ctx == null) return false;
    final resp = await connectionManager.apiClient.signedPost(
      baseUrl: ctx.baseUrl,
      pathAndQuery: '/api/v1/whatsapp/logout',
      creds: ctx.creds,
      payload: const {},
      timeout: const Duration(seconds: 10),
    );
    return resp['ok'] == true;
  }

  @override
  Future<List<WaChat>> listChats({String filter = 'all', int limit = 50, int offset = 0}) async {
    final ctx = _requireOnline();
    if (ctx == null) return const [];
    final q = '/api/v1/whatsapp/chats?filter=${Uri.encodeQueryComponent(filter)}&limit=$limit&offset=$offset';
    final resp = await connectionManager.apiClient.signedGet(
      baseUrl: ctx.baseUrl,
      pathAndQuery: q,
      creds: ctx.creds,
      timeout: const Duration(seconds: 8),
    );
    final raw = resp['chats'];
    if (raw is List) {
      return raw.whereType<Map<String, dynamic>>().map(WaChat.fromJson).toList();
    }
    return const [];
  }

  @override
  Future<WaSearchResult> search(String query, {int limit = 30}) async {
    final ctx = _requireOnline();
    if (ctx == null) return WaSearchResult(query: query);
    final q = '/api/v1/whatsapp/search?q=${Uri.encodeQueryComponent(query)}&limit=$limit';
    final resp = await connectionManager.apiClient.signedGet(
      baseUrl: ctx.baseUrl,
      pathAndQuery: q,
      creds: ctx.creds,
      timeout: const Duration(seconds: 8),
    );
    return WaSearchResult.fromJson(resp);
  }

  @override
  Future<List<WaMessage>> getMessages(String chatJid, {int beforeTs = 0, int limit = 50}) async {
    final ctx = _requireOnline();
    if (ctx == null) return const [];
    final enc = Uri.encodeComponent(chatJid);
    final resp = await connectionManager.apiClient.signedGet(
      baseUrl: ctx.baseUrl,
      pathAndQuery: '/api/v1/whatsapp/chats/$enc/messages?before=$beforeTs&limit=$limit',
      creds: ctx.creds,
      timeout: const Duration(seconds: 8),
    );
    if (resp['pinnedMessage'] is Map<String, dynamic>) {
      final pm = WaPinnedMessage.fromJson(resp['pinnedMessage'] as Map<String, dynamic>);
      if (pm.text.isNotEmpty) {
        _lastPinnedByChat[chatJid] = pm;
      }
    } else if (beforeTs == 0 && resp.containsKey('pinnedMessage') && resp['pinnedMessage'] == null) {
      _lastPinnedByChat.remove(chatJid);
    }
    final raw = resp['messages'];
    if (raw is List) {
      return raw.whereType<Map<String, dynamic>>().map(WaMessage.fromJson).toList();
    }
    return const [];
  }

  @override
  Future<bool> requestBackfill(String chatJid) async {
    final ctx = _requireOnline();
    if (ctx == null) return false;
    final enc = Uri.encodeComponent(chatJid);
    final resp = await connectionManager.apiClient.signedPost(
      baseUrl: ctx.baseUrl,
      pathAndQuery: '/api/v1/whatsapp/chats/$enc/backfill',
      creds: ctx.creds,
      payload: const {},
    );
    return resp['ok'] == true;
  }

  @override
  Future<({bool ok, String? messageId, int timestamp, String? error})> sendText(
    String chatJid,
    String text, {
    String? quotedId,
  }) async {
    final ctx = _requireOnline();
    if (ctx == null) return (ok: false, messageId: null, timestamp: 0, error: 'PC offline');
    try {
      final enc = Uri.encodeComponent(chatJid);
      final resp = await connectionManager.apiClient.signedPost(
        baseUrl: ctx.baseUrl,
        pathAndQuery: '/api/v1/whatsapp/chats/$enc/send',
        creds: ctx.creds,
        payload: {'text': text, if (quotedId != null && quotedId.isNotEmpty) 'quotedId': quotedId},
        timeout: const Duration(seconds: 12),
      );
      return (
        ok: resp['ok'] == true,
        messageId: resp['messageId']?.toString(),
        timestamp: (resp['timestamp'] is num) ? (resp['timestamp'] as num).toInt() : 0,
        error: resp['error']?.toString(),
      );
    } on CoreDeckApiException catch (e) {
      return (ok: false, messageId: null, timestamp: 0, error: e.message);
    }
  }

  @override
  Future<({bool ok, String? messageId, int timestamp, String? error})> sendMedia(
    String chatJid, {
    required Uint8List bytes,
    required String mediaType,
    required String mimeType,
    required String fileName,
    String? caption,
    bool ptt = false,
    int durationSec = 0,
    String? quotedId,
  }) async {
    final ctx = _requireOnline();
    if (ctx == null) return (ok: false, messageId: null, timestamp: 0, error: 'PC offline');
    try {
      final enc = Uri.encodeComponent(chatJid);
      final resp = await connectionManager.apiClient.signedPost(
        baseUrl: ctx.baseUrl,
        pathAndQuery: '/api/v1/whatsapp/chats/$enc/send-media',
        creds: ctx.creds,
        payload: {
          'dataBase64': base64Encode(bytes),
          'mediaType': mediaType,
          'mimeType': mimeType,
          'fileName': fileName,
          if (caption != null) 'caption': caption,
          'ptt': ptt,
          'durationSec': durationSec,
          if (quotedId != null && quotedId.isNotEmpty) 'quotedId': quotedId,
        },
        timeout: const Duration(seconds: 30),
      );
      return (
        ok: resp['ok'] == true,
        messageId: resp['messageId']?.toString(),
        timestamp: (resp['timestamp'] is num) ? (resp['timestamp'] as num).toInt() : 0,
        error: resp['error']?.toString(),
      );
    } on CoreDeckApiException catch (e) {
      return (ok: false, messageId: null, timestamp: 0, error: e.message);
    }
  }

  @override
  Future<({bool ok, String? messageId, String? error})> attachPcFile(
    String chatJid, {
    String? root,
    String? path,
    String? clipDropFileName,
    String? caption,
    String? quotedId,
  }) async {
    final ctx = _requireOnline();
    if (ctx == null) return (ok: false, messageId: null, error: 'PC offline');
    try {
      final enc = Uri.encodeComponent(chatJid);
      final resp = await connectionManager.apiClient.signedPost(
        baseUrl: ctx.baseUrl,
        pathAndQuery: '/api/v1/whatsapp/chats/$enc/attach-pc-file',
        creds: ctx.creds,
        payload: {
          if (root != null) 'root': root,
          if (path != null) 'path': path,
          if (clipDropFileName != null) 'clipDropFileName': clipDropFileName,
          if (caption != null) 'caption': caption,
          if (quotedId != null) 'quotedId': quotedId,
        },
        timeout: const Duration(seconds: 30),
      );
      return (ok: resp['ok'] == true, messageId: resp['messageId']?.toString(), error: resp['error']?.toString());
    } on CoreDeckApiException catch (e) {
      return (ok: false, messageId: null, error: e.message);
    }
  }

  @override
  Future<bool> react(String messageId, String chatJid, String emoji) async {
    final ctx = _requireOnline();
    if (ctx == null) return false;
    final enc = Uri.encodeComponent(messageId);
    final resp = await connectionManager.apiClient.signedPost(
      baseUrl: ctx.baseUrl,
      pathAndQuery: '/api/v1/whatsapp/messages/$enc/react',
      creds: ctx.creds,
      payload: {'chatJid': chatJid, 'emoji': emoji},
    );
    return resp['ok'] == true;
  }

  @override
  Future<({bool ok, String? error})> editMessage(
    String messageId,
    String chatJid,
    String newText, {
    int? sentTimestamp,
  }) async {
    final ctx = _requireOnline();
    if (ctx == null) return (ok: false, error: 'PC offline');
    try {
      final enc = Uri.encodeComponent(messageId);
      final resp = await connectionManager.apiClient.signedPost(
        baseUrl: ctx.baseUrl,
        pathAndQuery: '/api/v1/whatsapp/messages/$enc/edit',
        creds: ctx.creds,
        payload: {
          'chatJid': chatJid,
          'text': newText,
          if (sentTimestamp != null) 'sentTimestamp': sentTimestamp,
        },
      );
      return (ok: resp['ok'] == true, error: resp['error']?.toString());
    } on CoreDeckApiException catch (e) {
      return (ok: false, error: e.message);
    }
  }

  @override
  Future<bool> deleteMessage(String messageId, String chatJid, {bool forEveryone = false}) async {
    final ctx = _requireOnline();
    if (ctx == null) return false;
    final enc = Uri.encodeComponent(messageId);
    final resp = await connectionManager.apiClient.signedPost(
      baseUrl: ctx.baseUrl,
      pathAndQuery: '/api/v1/whatsapp/messages/$enc/delete',
      creds: ctx.creds,
      payload: {'chatJid': chatJid, 'forEveryone': forEveryone},
    );
    return resp['ok'] == true;
  }

  @override
  Future<({bool ok, int forwardedCount, String? error})> forwardMessage(
    String messageId,
    String chatJid,
    List<String> targetJids,
  ) async {
    final ctx = _requireOnline();
    if (ctx == null) return (ok: false, forwardedCount: 0, error: 'PC offline');
    try {
      final enc = Uri.encodeComponent(messageId);
      final resp = await connectionManager.apiClient.signedPost(
        baseUrl: ctx.baseUrl,
        pathAndQuery: '/api/v1/whatsapp/messages/$enc/forward',
        creds: ctx.creds,
        payload: {'chatJid': chatJid, 'targetJids': targetJids},
      );
      return (
        ok: resp['ok'] == true,
        forwardedCount: (resp['forwardedCount'] is num) ? (resp['forwardedCount'] as num).toInt() : 0,
        error: resp['error']?.toString(),
      );
    } on CoreDeckApiException catch (e) {
      return (ok: false, forwardedCount: 0, error: e.message);
    }
  }

  @override
  Future<bool> starMessage(String messageId, String chatJid, bool starred) async {
    final ctx = _requireOnline();
    if (ctx == null) return false;
    final enc = Uri.encodeComponent(messageId);
    final resp = await connectionManager.apiClient.signedPost(
      baseUrl: ctx.baseUrl,
      pathAndQuery: '/api/v1/whatsapp/messages/$enc/star',
      creds: ctx.creds,
      payload: {'chatJid': chatJid, 'starred': starred},
    );
    return resp['ok'] == true;
  }

  @override
  Future<WaChat?> patchChatFlags(
    String chatJid, {
    bool? pinned,
    bool? muted,
    bool? archived,
    bool? excludeFromNara,
    int? unreadCount,
  }) async {
    final ctx = _requireOnline();
    if (ctx == null) return null;
    final enc = Uri.encodeComponent(chatJid);
    final resp = await connectionManager.apiClient.signedPost(
      baseUrl: ctx.baseUrl,
      pathAndQuery: '/api/v1/whatsapp/chats/$enc/flags',
      creds: ctx.creds,
      payload: {
        if (pinned != null) 'pinned': pinned,
        if (muted != null) 'muted': muted,
        if (archived != null) 'archived': archived,
        if (excludeFromNara != null) 'excludeFromNara': excludeFromNara,
        if (unreadCount != null) 'unreadCount': unreadCount,
      },
    );
    if (resp['chat'] is Map<String, dynamic>) {
      return WaChat.fromJson(resp['chat'] as Map<String, dynamic>);
    }
    return null;
  }

  @override
  Future<bool> markRead(String chatJid) async {
    final ctx = _requireOnline();
    if (ctx == null) return false;
    final enc = Uri.encodeComponent(chatJid);
    final resp = await connectionManager.apiClient.signedPost(
      baseUrl: ctx.baseUrl,
      pathAndQuery: '/api/v1/whatsapp/chats/$enc/read',
      creds: ctx.creds,
      payload: const {},
    );
    return resp['ok'] == true;
  }

  @override
  Future<bool> sendTyping(String chatJid, bool typing) async {
    final ctx = _requireOnline();
    if (ctx == null) return false;
    final enc = Uri.encodeComponent(chatJid);
    final resp = await connectionManager.apiClient.signedPost(
      baseUrl: ctx.baseUrl,
      pathAndQuery: '/api/v1/whatsapp/chats/$enc/typing',
      creds: ctx.creds,
      payload: {'typing': typing},
    );
    return resp['ok'] == true;
  }

  @override
  Future<Uint8List?> downloadMedia(String messageId, {String? chatJid}) async {
    final ctx = _requireOnline();
    if (ctx == null) return null;
    try {
      final enc = Uri.encodeComponent(messageId);
      final q = chatJid != null ? '?chatJid=${Uri.encodeQueryComponent(chatJid)}' : '';
      return await connectionManager.apiClient.signedGetBytes(
        baseUrl: ctx.baseUrl,
        pathAndQuery: '/api/v1/whatsapp/messages/$enc/media$q',
        creds: ctx.creds,
        timeout: const Duration(seconds: 30),
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<WaChatSummary> summarizeChat(String chatJid, {int limit = 40}) async {
    final ctx = _requireOnline();
    if (ctx == null) return WaChatSummary(ok: false, chatJid: chatJid, error: 'PC offline');
    try {
      final enc = Uri.encodeComponent(chatJid);
      final resp = await connectionManager.apiClient.signedPost(
        baseUrl: ctx.baseUrl,
        pathAndQuery: '/api/v1/whatsapp/chats/$enc/summarize?limit=$limit',
        creds: ctx.creds,
        payload: const {},
        timeout: const Duration(seconds: 25),
      );
      return WaChatSummary.fromJson(resp);
    } on CoreDeckApiException catch (e) {
      return WaChatSummary(ok: false, chatJid: chatJid, error: e.message, statusCode: e.statusCode);
    }
  }

  @override
  Future<WaUnreadDigest> getUnreadDigest() async {
    final ctx = _requireOnline();
    if (ctx == null) return const WaUnreadDigest(ok: false, error: 'PC offline');
    try {
      final resp = await connectionManager.apiClient.signedPost(
        baseUrl: ctx.baseUrl,
        pathAndQuery: '/api/v1/whatsapp/digest/unread',
        creds: ctx.creds,
        payload: const {},
        timeout: const Duration(seconds: 25),
      );
      return WaUnreadDigest.fromJson(resp);
    } on CoreDeckApiException catch (e) {
      return WaUnreadDigest(ok: false, error: e.message);
    }
  }

  @override
  Future<({bool ok, List<WaSmartReplyDraft> drafts, String? error})> getSmartReplies(String chatJid) async {
    final ctx = _requireOnline();
    if (ctx == null) return (ok: false, drafts: const <WaSmartReplyDraft>[], error: 'PC offline');
    try {
      final enc = Uri.encodeComponent(chatJid);
      final resp = await connectionManager.apiClient.signedPost(
        baseUrl: ctx.baseUrl,
        pathAndQuery: '/api/v1/whatsapp/chats/$enc/smart-replies',
        creds: ctx.creds,
        payload: const {},
        timeout: const Duration(seconds: 20),
      );
      final drafts = (resp['drafts'] is List)
          ? (resp['drafts'] as List).whereType<Map<String, dynamic>>().map(WaSmartReplyDraft.fromJson).toList()
          : const <WaSmartReplyDraft>[];
      return (ok: resp['ok'] == true, drafts: drafts, error: resp['error']?.toString());
    } on CoreDeckApiException catch (e) {
      return (ok: false, drafts: const <WaSmartReplyDraft>[], error: e.message);
    }
  }

  @override
  Future<({bool ok, String text, String? error})> transcribeVoiceNote(String messageId, String chatJid) async {
    final ctx = _requireOnline();
    if (ctx == null) return (ok: false, text: '', error: 'PC offline');
    try {
      final enc = Uri.encodeComponent(messageId);
      final resp = await connectionManager.apiClient.signedPost(
        baseUrl: ctx.baseUrl,
        pathAndQuery: '/api/v1/whatsapp/messages/$enc/transcribe',
        creds: ctx.creds,
        payload: {'chatJid': chatJid},
        timeout: const Duration(seconds: 30),
      );
      return (
        ok: resp['ok'] == true,
        text: (resp['text'] ?? '').toString(),
        error: resp['error']?.toString(),
      );
    } on CoreDeckApiException catch (e) {
      return (ok: false, text: '', error: e.message);
    }
  }

  @override
  Future<WaSyncMetadataResult> syncMetadata() async {
    final ctx = _requireOnline();
    if (ctx == null) return const WaSyncMetadataResult(ok: false, error: 'PC offline');
    try {
      final resp = await connectionManager.apiClient.signedPost(
        baseUrl: ctx.baseUrl,
        pathAndQuery: '/api/v1/whatsapp/sync-metadata',
        creds: ctx.creds,
        payload: const {},
        timeout: const Duration(seconds: 25),
      );
      return WaSyncMetadataResult.fromJson(resp);
    } on CoreDeckApiException catch (e) {
      return WaSyncMetadataResult(ok: false, error: e.message);
    }
  }

  @override
  Future<Uint8List?> getAvatar(String jid) async {
    final ctx = _requireOnline();
    if (ctx == null) return null;
    try {
      final q = '/api/v1/whatsapp/avatar?jid=${Uri.encodeQueryComponent(jid)}';
      return await connectionManager.apiClient.signedGetBytes(
        baseUrl: ctx.baseUrl,
        pathAndQuery: q,
        creds: ctx.creds,
        timeout: const Duration(seconds: 10),
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<WaStickersResult> listStickers() async {
    final ctx = _requireOnline();
    if (ctx == null) return const WaStickersResult(ok: false, error: 'PC offline');
    try {
      final resp = await connectionManager.apiClient.signedGet(
        baseUrl: ctx.baseUrl,
        pathAndQuery: '/api/v1/whatsapp/stickers',
        creds: ctx.creds,
        timeout: const Duration(seconds: 10),
      );
      return WaStickersResult.fromJson(resp);
    } on CoreDeckApiException catch (e) {
      return WaStickersResult(ok: false, error: e.message);
    }
  }

  @override
  Future<Uint8List?> downloadStickerFile(String stickerId) async {
    final ctx = _requireOnline();
    if (ctx == null) return null;
    try {
      final enc = Uri.encodeComponent(stickerId);
      return await connectionManager.apiClient.signedGetBytes(
        baseUrl: ctx.baseUrl,
        pathAndQuery: '/api/v1/whatsapp/stickers/$enc/file',
        creds: ctx.creds,
        timeout: const Duration(seconds: 12),
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> setStickerFavorite(String stickerId, bool favorite) async {
    final ctx = _requireOnline();
    if (ctx == null) return false;
    try {
      final resp = await connectionManager.apiClient.signedPost(
        baseUrl: ctx.baseUrl,
        pathAndQuery: '/api/v1/whatsapp/stickers/favorite',
        creds: ctx.creds,
        payload: {'id': stickerId, 'favorite': favorite},
      );
      return resp['ok'] == true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<({bool ok, String? messageId, int timestamp, String? error})> sendSticker(
    String chatJid, {
    String? stickerId,
    Uint8List? bytes,
    String mimeType = 'image/webp',
    bool animated = false,
    String? replyToId,
  }) async {
    final ctx = _requireOnline();
    if (ctx == null) return (ok: false, messageId: null, timestamp: 0, error: 'PC offline');
    try {
      final enc = Uri.encodeComponent(chatJid);
      final resp = await connectionManager.apiClient.signedPost(
        baseUrl: ctx.baseUrl,
        pathAndQuery: '/api/v1/whatsapp/chats/$enc/send-sticker',
        creds: ctx.creds,
        payload: {
          if (stickerId != null && stickerId.isNotEmpty) 'stickerId': stickerId,
          if (bytes != null && bytes.isNotEmpty) 'dataBase64': base64Encode(bytes),
          'mimeType': mimeType,
          'animated': animated,
          if (replyToId != null && replyToId.isNotEmpty) 'replyToId': replyToId,
        },
        timeout: const Duration(seconds: 20),
      );
      return (
        ok: resp['ok'] == true,
        messageId: resp['messageId']?.toString(),
        timestamp: (resp['timestamp'] is num) ? (resp['timestamp'] as num).toInt() : 0,
        error: resp['error']?.toString(),
      );
    } on CoreDeckApiException catch (e) {
      return (ok: false, messageId: null, timestamp: 0, error: e.message);
    }
  }

  @override
  Future<WaImportExportResult> importChatExport({
    required String fileName,
    required Uint8List bytes,
    String? chatName,
    String? jid,
  }) async {
    final ctx = _requireOnline();
    if (ctx == null) return const WaImportExportResult(ok: false, error: 'PC offline');
    try {
      final resp = await connectionManager.apiClient.signedPost(
        baseUrl: ctx.baseUrl,
        pathAndQuery: '/api/v1/whatsapp/import-export',
        creds: ctx.creds,
        payload: {
          'fileName': fileName,
          'dataBase64': base64Encode(bytes),
          if (chatName != null && chatName.isNotEmpty) 'chatName': chatName,
          if (jid != null && jid.isNotEmpty) 'jid': jid,
        },
        timeout: const Duration(seconds: 45),
      );
      return WaImportExportResult.fromJson(resp);
    } on CoreDeckApiException catch (e) {
      return WaImportExportResult(ok: false, error: e.message);
    }
  }
}
