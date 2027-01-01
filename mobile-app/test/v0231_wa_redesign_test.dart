import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:coredeck_mobile/core/whatsapp_controller.dart';
import 'package:coredeck_mobile/core/whatsapp_service.dart';
import 'package:coredeck_mobile/screens/whatsapp/whatsapp_chat_list_view.dart';
import 'package:coredeck_mobile/screens/whatsapp/whatsapp_chat_room_screen.dart';
import 'package:coredeck_mobile/screens/whatsapp/whatsapp_pairing_view.dart';
import 'package:coredeck_mobile/screens/whatsapp/whatsapp_screen.dart';

// Valid 1x1 transparent PNG bytes so Image.memory decodes cleanly in widget tests.
final Uint8List _kValidPng1x1 = Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
]);

class MockRedesignWhatsAppApi implements WhatsAppApi {
  WaStatus status;
  List<WaChat> chats;
  Map<String, List<WaMessage>> messagesByChat;
  Map<String, List<WaMessage>> olderMessagesByChat;
  Map<String, WaPinnedMessage> pinnedByChat;
  Map<String, Uint8List?> avatarsByJid;
  Map<String, Uint8List> stickerBytesById;
  List<WaStickerItem> recentStickers;
  List<WaStickerItem> favoriteStickers;

  bool throwOnMarkRead;
  Completer<List<WaMessage>>? initialMessagesCompleter;
  Completer<List<WaMessage>>? olderMessagesCompleter;
  bool backfillSucceeds;

  int syncMetadataCalls = 0;
  int backfillCalls = 0;
  final Map<String, int> avatarFetchCount = {};
  final List<(String stickerId, bool fav)> stickerFavCalls = [];
  final List<(String chatJid, String? stickerId)> sentStickers = [];
  final List<(String fileName, int byteLen)> importCalls = [];

  MockRedesignWhatsAppApi({
    this.status = const WaStatus(running: true, connected: true, paired: true),
    List<WaChat>? chats,
    Map<String, List<WaMessage>>? messagesByChat,
    Map<String, List<WaMessage>>? olderMessagesByChat,
    Map<String, WaPinnedMessage>? pinnedByChat,
    Map<String, Uint8List?>? avatarsByJid,
    Map<String, Uint8List>? stickerBytesById,
    List<WaStickerItem>? recentStickers,
    List<WaStickerItem>? favoriteStickers,
    this.throwOnMarkRead = false,
    this.backfillSucceeds = true,
  })  : chats = List<WaChat>.from(chats ?? const []),
        messagesByChat = Map<String, List<WaMessage>>.from(messagesByChat ?? const {}),
        olderMessagesByChat = Map<String, List<WaMessage>>.from(olderMessagesByChat ?? const {}),
        pinnedByChat = Map<String, WaPinnedMessage>.from(pinnedByChat ?? const {}),
        avatarsByJid = Map<String, Uint8List?>.from(avatarsByJid ?? const {}),
        stickerBytesById = Map<String, Uint8List>.from(stickerBytesById ?? const {}),
        recentStickers = List<WaStickerItem>.from(recentStickers ?? const []),
        favoriteStickers = List<WaStickerItem>.from(favoriteStickers ?? const []);

  @override
  Future<WaStatus> getStatus() async => status;

  @override
  Future<({bool ok, String? qr, String? error})> startQrPairing() async =>
      (ok: true, qr: '2@mock-qr', error: null);

  @override
  Future<({bool ok, String? code, String? error})> requestPairingCode(String phone) async =>
      (ok: true, code: 'WXYZ-9876', error: null);

  @override
  Future<bool> logout() async => true;

  @override
  Future<List<WaChat>> listChats({String filter = 'all', int limit = 50, int offset = 0}) async {
    return switch (filter) {
      'unread' => chats.where((c) => !c.archived && c.unreadCount > 0).toList(),
      'groups' => chats.where((c) => !c.archived && c.isGroup).toList(),
      'pinned' => chats.where((c) => !c.archived && c.pinned).toList(),
      'archived' => chats.where((c) => c.archived).toList(),
      _ => chats.where((c) => !c.archived).toList(),
    };
  }

  @override
  Future<WaSearchResult> search(String query, {int limit = 30}) async => WaSearchResult(query: query);

  @override
  Future<List<WaMessage>> getMessages(String chatJid, {int beforeTs = 0, int limit = 50}) async {
    if (beforeTs > 0) {
      if (olderMessagesCompleter != null && !olderMessagesCompleter!.isCompleted) {
        return olderMessagesCompleter!.future;
      }
      final older = olderMessagesByChat.remove(chatJid) ?? const [];
      return older;
    }
    if (initialMessagesCompleter != null && !initialMessagesCompleter!.isCompleted) {
      return initialMessagesCompleter!.future;
    }
    return List<WaMessage>.from(messagesByChat[chatJid] ?? const []);
  }

  @override
  WaPinnedMessage? lastPinnedMessage(String chatJid) => pinnedByChat[chatJid];

  @override
  Future<bool> requestBackfill(String chatJid) async {
    backfillCalls++;
    return backfillSucceeds;
  }

  @override
  Future<({bool ok, String? messageId, int timestamp, String? error})> sendText(
    String chatJid,
    String text, {
    String? quotedId,
  }) async =>
      (ok: true, messageId: 'txt-1', timestamp: 1700000900, error: null);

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
  }) async =>
      (ok: true, messageId: 'med-1', timestamp: 1700000900, error: null);

  @override
  Future<({bool ok, String? messageId, String? error})> attachPcFile(
    String chatJid, {
    String? root,
    String? path,
    String? clipDropFileName,
    String? caption,
    String? quotedId,
  }) async =>
      (ok: true, messageId: 'pc-1', error: null);

  @override
  Future<bool> react(String messageId, String chatJid, String emoji) async => true;

  @override
  Future<({bool ok, String? error})> editMessage(
    String messageId,
    String chatJid,
    String newText, {
    int? sentTimestamp,
  }) async =>
      (ok: true, error: null);

  @override
  Future<bool> deleteMessage(String messageId, String chatJid, {bool forEveryone = false}) async => true;

  @override
  Future<({bool ok, int forwardedCount, String? error})> forwardMessage(
    String messageId,
    String chatJid,
    List<String> targetJids,
  ) async =>
      (ok: true, forwardedCount: targetJids.length, error: null);

  @override
  Future<bool> starMessage(String messageId, String chatJid, bool starred) async => true;

  @override
  Future<WaChat?> patchChatFlags(
    String chatJid, {
    bool? pinned,
    bool? muted,
    bool? archived,
    bool? excludeFromNara,
    int? unreadCount,
  }) async {
    final idx = chats.indexWhere((c) => c.jid == chatJid);
    if (idx < 0) return null;
    chats[idx] = chats[idx].copyWith(
      pinned: pinned,
      muted: muted,
      archived: archived,
      excludeFromNara: excludeFromNara,
      unreadCount: unreadCount,
    );
    return chats[idx];
  }

  @override
  Future<bool> markRead(String chatJid) async {
    if (throwOnMarkRead) {
      throw Exception('Simulated markRead 500 error');
    }
    return true;
  }

  @override
  Future<bool> sendTyping(String chatJid, bool typing) async => true;

  @override
  Future<Uint8List?> downloadMedia(String messageId, {String? chatJid}) async => _kValidPng1x1;

  @override
  Future<WaChatSummary> summarizeChat(String chatJid, {int limit = 40}) async =>
      WaChatSummary(ok: true, chatJid: chatJid, chatName: 'Test', summary: 'Ringkas');

  @override
  Future<WaUnreadDigest> getUnreadDigest() async => const WaUnreadDigest(ok: true, summary: 'Digest');

  @override
  Future<({bool ok, List<WaSmartReplyDraft> drafts, String? error})> getSmartReplies(String chatJid) async =>
      (ok: true, drafts: const <WaSmartReplyDraft>[], error: null);

  @override
  Future<({bool ok, String text, String? error})> transcribeVoiceNote(String messageId, String chatJid) async =>
      (ok: true, text: 'Transkrip', error: null);

  @override
  Future<WaSyncMetadataResult> syncMetadata() async {
    syncMetadataCalls++;
    return const WaSyncMetadataResult(
      ok: true,
      updatedContacts: 12,
      updatedGroups: 4,
      updatedPinned: 2,
    );
  }

  @override
  Future<Uint8List?> getAvatar(String jid) async {
    avatarFetchCount[jid] = (avatarFetchCount[jid] ?? 0) + 1;
    return avatarsByJid[jid];
  }

  @override
  Future<WaStickersResult> listStickers() async => WaStickersResult(
        ok: true,
        recent: recentStickers,
        favorite: favoriteStickers,
      );

  @override
  Future<Uint8List?> downloadStickerFile(String stickerId) async => stickerBytesById[stickerId];

  @override
  Future<bool> setStickerFavorite(String stickerId, bool favorite) async {
    stickerFavCalls.add((stickerId, favorite));
    return true;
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
    sentStickers.add((chatJid, stickerId));
    return (
      ok: true,
      messageId: 'sent-stk-${sentStickers.length}',
      timestamp: 1700001000,
      error: null,
    );
  }

  @override
  Future<WaImportExportResult> importChatExport({
    required String fileName,
    required Uint8List bytes,
    String? chatName,
    String? jid,
  }) async {
    importCalls.add((fileName, bytes.length));
    return const WaImportExportResult(
      ok: true,
      importedCount: 42,
      skippedDuplicates: 3,
      chatJid: 'imported@s.whatsapp.net',
      displayName: 'Arsip Budi',
    );
  }
}

void main() {
  testWidgets('Edge-to-edge chat list: zero BackdropFilter/Card, pinned-first order, avatar LRU + negative cache, sliding filter pill + unread badge', (tester) async {
    final api = MockRedesignWhatsAppApi(
      chats: const [
        WaChat(
          jid: 'newer@s.whatsapp.net',
          displayName: 'Andi Terbaru',
          unreadCount: 3,
          pinned: false,
          online: true,
          lastMessageTs: 1700000900,
          lastMessagePreview: 'Halo bro',
        ),
        WaChat(
          jid: 'pinned@s.whatsapp.net',
          displayName: 'Sinta Pinned',
          unreadCount: 0,
          pinned: true,
          muted: true,
          excludeFromNara: true,
          lastMessageTs: 1700000100,
          lastMessagePreview: 'Pesan lama tapi disematkan',
        ),
      ],
      avatarsByJid: {
        'pinned@s.whatsapp.net': _kValidPng1x1,
        'newer@s.whatsapp.net': null, // 404 -> initials fallback + negative cache
      },
    );
    final ctrl = WhatsAppController(api: api);
    await ctrl.refreshStatus();

    await tester.pumpWidget(MaterialApp(home: WhatsAppScreen(controllerOverride: ctrl)));
    await tester.pumpAndSettle();

    // ZERO BackdropFilter & ZERO Card inside scrolling chat list
    final listFinder = find.byKey(const ValueKey('wa_chat_list_view'));
    expect(find.descendant(of: listFinder, matching: find.byType(BackdropFilter)), findsNothing);
    expect(find.descendant(of: listFinder, matching: find.byType(Card)), findsNothing);

    // Pinned chat MUST be sorted strictly above newer unpinned chat
    final pinnedPos = tester.getTopLeft(find.byKey(const ValueKey('wa_chat_tile_pinned@s.whatsapp.net')));
    final newerPos = tester.getTopLeft(find.byKey(const ValueKey('wa_chat_tile_newer@s.whatsapp.net')));
    expect(pinnedPos.dy, lessThan(newerPos.dy));

    // Hairline divider exists under first row (indented past avatar)
    expect(find.byKey(const ValueKey('wa_chat_divider_pinned@s.whatsapp.net')), findsOneWidget);

    // Avatar loaded for pinned, fallback monogram 'AT' + online dot for newer
    expect(find.descendant(of: find.byKey(const ValueKey('wa_chat_tile_pinned@s.whatsapp.net')), matching: find.byType(Image)), findsOneWidget);
    expect(find.text('AT'), findsOneWidget);
    expect(find.byKey(const ValueKey('wa_online_dot_newer@s.whatsapp.net')), findsOneWidget);

    // Negative cache: calling fetchAvatarLazy again for 404 JID does NOT hit API a second time
    expect(api.avatarFetchCount['newer@s.whatsapp.net'], 1);
    await ctrl.fetchAvatarLazy('newer@s.whatsapp.net');
    expect(api.avatarFetchCount['newer@s.whatsapp.net'], 1);

    // Sliding filter pill & dynamic unread badge
    expect(find.byKey(const ValueKey('wa_sliding_filter_bar')), findsOneWidget);
    expect(find.byKey(const ValueKey('wa_sliding_filter_pill')), findsOneWidget);
    expect(find.byKey(const ValueKey('wa_filter_unread_badge')), findsOneWidget);
  });

  testWidgets('Custom 2-button reveal swipe stays open, enforces single-open rule, and UndoToast reverses actions', (tester) async {
    final api = MockRedesignWhatsAppApi(
      chats: const [
        WaChat(jid: 'c1@s.whatsapp.net', displayName: 'Budi', unreadCount: 2, lastMessageTs: 1700000500),
        WaChat(jid: 'c2@s.whatsapp.net', displayName: 'Citra', unreadCount: 0, lastMessageTs: 1700000400),
      ],
    );
    final ctrl = WhatsAppController(api: api);
    await ctrl.refreshStatus();

    await tester.pumpWidget(MaterialApp(home: WhatsAppScreen(controllerOverride: ctrl)));
    await tester.pumpAndSettle();

    // 1. Swipe RIGHT on Budi -> reveals persistent Pin + Read buttons that STAY open
    await tester.drag(find.byKey(const ValueKey('wa_chat_swipe_c1@s.whatsapp.net')), const Offset(160, 0));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('wa_swipe_pin_c1@s.whatsapp.net')), findsOneWidget);
    expect(find.byKey(const ValueKey('wa_swipe_read_c1@s.whatsapp.net')), findsOneWidget);

    // 2. Single-open coordinator: swiping LEFT on Citra closes Budi's open swipe row
    await tester.drag(find.byKey(const ValueKey('wa_chat_swipe_c2@s.whatsapp.net')), const Offset(-160, 0));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('wa_swipe_pin_c1@s.whatsapp.net')), findsNothing);
    expect(find.byKey(const ValueKey('wa_swipe_mute_c2@s.whatsapp.net')), findsOneWidget);
    expect(find.byKey(const ValueKey('wa_swipe_archive_c2@s.whatsapp.net')), findsOneWidget);

    // 3. Tap Archive on Citra -> removes from All filter + shows UndoToast -> tap Undo reverses archive!
    await tester.tap(find.byKey(const ValueKey('wa_swipe_archive_c2@s.whatsapp.net')));
    await tester.pumpAndSettle();
    expect(find.text('Citra'), findsNothing);
    expect(find.descendant(of: find.byType(SnackBar), matching: find.text('Archived')), findsOneWidget);
    expect(find.text('Undo'), findsOneWidget);

    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(find.text('Citra'), findsOneWidget);
    expect(ctrl.chatByJid('c2@s.whatsapp.net')?.archived, isFalse);

    // 4. Swipe RIGHT on Budi -> tap Pin -> UndoToast reverses Pin!
    await tester.drag(find.byKey(const ValueKey('wa_chat_swipe_c1@s.whatsapp.net')), const Offset(160, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('wa_swipe_pin_c1@s.whatsapp.net')));
    await tester.pumpAndSettle();
    expect(ctrl.chatByJid('c1@s.whatsapp.net')?.pinned, isTrue);
    expect(find.descendant(of: find.byType(SnackBar), matching: find.text('Pinned')), findsOneWidget);

    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(ctrl.chatByJid('c1@s.whatsapp.net')?.pinned, isFalse);

    // 5. Swipe LEFT on Budi -> tap Mute -> UndoToast reverses Mute!
    await tester.drag(find.byKey(const ValueKey('wa_chat_swipe_c1@s.whatsapp.net')), const Offset(-160, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('wa_swipe_mute_c1@s.whatsapp.net')));
    await tester.pumpAndSettle();
    expect(ctrl.chatByJid('c1@s.whatsapp.net')?.muted, isTrue);
    expect(find.descendant(of: find.byType(SnackBar), matching: find.text('Muted')), findsOneWidget);

    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(ctrl.chatByJid('c1@s.whatsapp.net')?.muted, isFalse);
  });

  testWidgets('Overflow menu: Sync Kontak & Grup + Import Chat (.txt/.zip) guide modal & upload', (tester) async {
    final api = MockRedesignWhatsAppApi(
      chats: const [
        WaChat(jid: 'c1@s.whatsapp.net', displayName: 'Budi', lastMessageTs: 1700000500),
      ],
    );
    final ctrl = WhatsAppController(api: api);
    await ctrl.refreshStatus();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WhatsAppChatListView(
            controller: ctrl,
            onOpenChat: (_) {},
            importFilePickerOverride: () async => (
              fileName: 'WhatsApp Chat with Budi.txt',
              bytes: Uint8List.fromList('12/30/26, 10:00 - Budi: Halo'.codeUnits),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1. Sync Kontak & Grup
    await tester.tap(find.byKey(const ValueKey('wa_chat_list_overflow_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('wa_menu_sync_metadata')));
    await tester.pumpAndSettle();
    expect(api.syncMetadataCalls, 1);
    expect(find.textContaining('12 contacts'), findsOneWidget);

    // 2. Import Chat modal guide + file upload
    await tester.tap(find.byKey(const ValueKey('wa_chat_list_overflow_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('wa_menu_import_chat')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('wa_import_chat_dialog')), findsOneWidget);
    expect(find.textContaining('Export chat'), findsOneWidget);
    expect(find.byKey(const ValueKey('wa_import_pick_file_btn')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('wa_import_pick_file_btn')));
    await tester.pumpAndSettle();
    expect(api.importCalls.length, 1);
    expect(api.importCalls.single.$1, 'WhatsApp Chat with Budi.txt');
    expect(find.byKey(const ValueKey('wa_import_result_banner')), findsOneWidget);
    expect(find.textContaining('42 messages'), findsOneWidget);
    expect(find.textContaining('3 duplicates'), findsOneWidget);
  });

  testWidgets('Chat room: reverse ListView, shimmer skeleton, markRead error isolation, pinned banner, grouped bubbles, date pills, loadingOlder spinner', (tester) async {
    final now = DateTime(2026, 12, 30, 14, 0, 0);
    final yesterdayTs = DateTime(2026, 12, 29, 18, 0, 0).millisecondsSinceEpoch ~/ 1000;
    final todayTs1 = DateTime(2026, 12, 30, 10, 0, 0).millisecondsSinceEpoch ~/ 1000;
    final todayTs2 = DateTime(2026, 12, 30, 10, 1, 0).millisecondsSinceEpoch ~/ 1000;

    final initCompleter = Completer<List<WaMessage>>();
    final olderCompleter = Completer<List<WaMessage>>();

    const chat = WaChat(
      jid: 'room@s.whatsapp.net',
      displayName: 'Tim CoreDeck',
      pinnedMessageId: 'm1',
      pinnedMessageText: 'Meeting rilis v0.23.1 jam 20:00 WIB',
    );
    final api = MockRedesignWhatsAppApi(
      chats: const [chat],
      throwOnMarkRead: true, // MUST NOT block or crash chat rendering!
    )
      ..initialMessagesCompleter = initCompleter
      ..olderMessagesCompleter = olderCompleter;

    final ctrl = WhatsAppController(api: api);
    await ctrl.refreshStatus();

    await tester.pumpWidget(
      MaterialApp(
        home: WhatsAppChatRoomScreen(
          controller: ctrl,
          chat: chat,
          nowOverride: now,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    // Shimmer loading skeleton visible while initial messages are loading
    expect(find.byKey(const ValueKey('wa_chat_shimmer_skeleton')), findsOneWidget);

    // Complete initial messages load (markRead throws internally, must be isolated!)
    initCompleter.complete([
      WaMessage(id: 'm1', chatJid: chat.jid, fromMe: false, timestamp: yesterdayTs, body: 'Pesan kemarin'),
      WaMessage(id: 'm2', chatJid: chat.jid, fromMe: true, timestamp: todayTs1, body: 'Pesan pertama grup'),
      WaMessage(id: 'm3', chatJid: chat.jid, fromMe: true, timestamp: todayTs2, body: 'Pesan kedua grup'),
    ]);
    await tester.pumpAndSettle();

    // Messages rendered despite markRead throwing!
    expect(find.text('Pesan kemarin'), findsOneWidget);
    expect(find.text('Pesan pertama grup'), findsOneWidget);
    expect(find.text('Pesan kedua grup'), findsOneWidget);

    // ListView.builder uses reverse: true & ZERO BackdropFilter
    final listView = tester.widget<ListView>(find.byKey(const ValueKey('wa_messages_list_view')));
    expect(listView.reverse, isTrue);
    expect(
      find.descendant(of: find.byKey(const ValueKey('wa_messages_list_view')), matching: find.byType(BackdropFilter)),
      findsNothing,
    );

    // Pinned Message Banner visible under AppBar
    expect(find.byKey(const ValueKey('wa_pinned_message_banner')), findsOneWidget);
    expect(find.text('Meeting rilis v0.23.1 jam 20:00 WIB'), findsOneWidget);

    // Floating Date Pills ("Today" & "Yesterday")
    expect(find.text('Today'), findsOneWidget);
    expect(find.text('Yesterday'), findsOneWidget);

    // Grouped bubbles: m2 & m3 are from same sender 1 min apart -> tight vertical margin (2.5)
    final m2Container = tester.widget<AnimatedContainer>(
      find.descendant(
        of: find.byKey(const ValueKey('wa_msg_bubble_m2')),
        matching: find.byType(AnimatedContainer),
      ),
    );
    expect(m2Container.margin, const EdgeInsets.only(bottom: 2.5));

    // Loading older messages -> shows compact spinner while pending, then triggers backfill feedback
    await tester.tap(find.byKey(const ValueKey('wa_load_older_btn')));
    await tester.pump();
    expect(find.byKey(const ValueKey('wa_load_older_spinner')), findsOneWidget);
    expect(ctrl.loadingOlder, isTrue);

    olderCompleter.complete(const []);
    await tester.pumpAndSettle();
    expect(api.backfillCalls, 1);
    expect(find.textContaining('Requesting older message history'), findsOneWidget);

    // Second tap when still empty -> marks noMoreHistory ("Start of conversation")
    await tester.tap(find.byKey(const ValueKey('wa_load_older_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('wa_no_more_history_label')), findsOneWidget);
    expect(find.text('Start of conversation'), findsOneWidget);
  });

  testWidgets('Transparent WebP stickers (no bubble frame, tap to favorite) + Sticker Picker (Recent & Favorite tabs)', (tester) async {
    const chat = WaChat(jid: 'stk@s.whatsapp.net', displayName: 'Dina');
    final api = MockRedesignWhatsAppApi(
      chats: const [chat],
      messagesByChat: {
        chat.jid: [
          const WaMessage(
            id: 'm-stk',
            chatJid: 'stk@s.whatsapp.net',
            fromMe: false,
            timestamp: 1700000500,
            msgType: 'sticker',
            stickerId: 'stk-recent-1',
          ),
        ],
      },
      recentStickers: const [
        WaStickerItem(id: 'stk-recent-1', favorite: false, lastUsedTs: 1700000500),
      ],
      favoriteStickers: const [
        WaStickerItem(id: 'stk-fav-1', favorite: true, lastUsedTs: 1700000400),
      ],
      stickerBytesById: {
        'stk-recent-1': _kValidPng1x1,
        'stk-fav-1': _kValidPng1x1,
      },
    );
    final ctrl = WhatsAppController(api: api);
    await ctrl.refreshStatus();

    await tester.pumpWidget(
      MaterialApp(
        home: WhatsAppChatRoomScreen(controller: ctrl, chat: chat),
      ),
    );
    await tester.pumpAndSettle();

    // Sticker renders transparently (no AnimatedContainer bubble frame)
    final stickerFinder = find.byKey(const ValueKey('wa_sticker_msg_m-stk'));
    expect(stickerFinder, findsOneWidget);
    expect(find.descendant(of: stickerFinder, matching: find.byType(AnimatedContainer)), findsNothing);

    // Tapping sticker message toggles favorite
    await tester.tap(stickerFinder);
    await tester.pumpAndSettle();
    expect(api.stickerFavCalls, contains(('stk-recent-1', true)));

    // Open Sticker Picker from composer
    await tester.tap(find.byKey(const ValueKey('wa_sticker_picker_toggle_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('wa_sticker_picker_panel')), findsOneWidget);
    expect(find.byKey(const ValueKey('wa_sticker_item_stk-recent-1')), findsOneWidget);

    // Switch to Favorit tab
    await tester.tap(find.byKey(const ValueKey('wa_sticker_tab_favorite')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('wa_sticker_item_stk-fav-1')), findsOneWidget);

    // Tap sticker to send
    await tester.tap(find.byKey(const ValueKey('wa_sticker_item_stk-fav-1')));
    await tester.pumpAndSettle();
    expect(api.sentStickers, contains(('stk@s.whatsapp.net', 'stk-fav-1')));
  });

  testWidgets('8-Digit Pairing Guide: 1-tap Salin Kode copies raw code to clipboard + 4-step guide visible', (tester) async {
    String? copiedText;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          copiedText = (call.arguments as Map)['text']?.toString();
        }
        return null;
      },
    );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    final api = MockRedesignWhatsAppApi(
      status: const WaStatus(running: true, connected: false, paired: false),
    );
    final ctrl = WhatsAppController(api: api);
    await ctrl.refreshStatus();

    await tester.pumpWidget(MaterialApp(home: Scaffold(body: WhatsAppPairingView(controller: ctrl))));
    await tester.pumpAndSettle();

    // Accept disclaimer & switch to 8-digit code mode
    await tester.tap(find.byKey(const ValueKey('wa_disclaimer_checkbox')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('8-digit code'));
    await tester.pumpAndSettle();

    // Verify 4-step guide is visible
    expect(find.byKey(const ValueKey('wa_pair_code_guide')), findsOneWidget);
    expect(find.textContaining('Linked devices'), findsOneWidget);
    expect(find.textContaining('Link with phone number instead'), findsOneWidget);

    // Request 8-digit pairing code
    await tester.enterText(find.byKey(const ValueKey('wa_phone_input')), '6281234567890');
    await tester.ensureVisible(find.byKey(const ValueKey('wa_request_code_btn')));
    await tester.tap(find.byKey(const ValueKey('wa_request_code_btn')));
    await tester.pumpAndSettle();

    expect(find.text('WXYZ-9876'), findsOneWidget);
    expect(find.byKey(const ValueKey('wa_copy_pair_code_btn')), findsOneWidget);

    // Tap Copy code -> copies raw code without dash + switches label to Copied
    await tester.ensureVisible(find.byKey(const ValueKey('wa_copy_pair_code_btn')));
    await tester.tap(find.byKey(const ValueKey('wa_copy_pair_code_btn')));
    await tester.pump();
    expect(copiedText, 'WXYZ9876');
    expect(find.text('Copied'), findsOneWidget);

    // Flush the 2s copied reset timer before test ends
    await tester.pump(const Duration(seconds: 3));
  });

  test('pinnedAt DESC sort order + live WS chat_updated & metadata_synced handling', () async {
    final api = MockRedesignWhatsAppApi(
      chats: [
        WaChat.fromJson({
          'jid': 'pin-old@s.whatsapp.net',
          'displayName': 'Pinned Lama',
          'pinned': true,
          'pinnedAt': 1700000100,
          'lastMessageTs': 1700000900,
        }),
        WaChat.fromJson({
          'jid': 'pin-new@s.whatsapp.net',
          'displayName': 'Pinned Baru',
          'pinned': true,
          'pinnedAt': 1700000500,
          'lastMessageTs': 1700000200,
        }),
        WaChat.fromJson({
          'jid': 'normal@s.whatsapp.net',
          'displayName': 'Biasa Terbaru',
          'pinned': false,
          'lastMessageTs': 1700001000,
        }),
      ],
    );
    final ctrl = WhatsAppController(api: api);
    await ctrl.loadChats();

    // Exact match to Go/C#: pinned DESC -> pinnedAt DESC -> lastMessageTs DESC
    expect(
      ctrl.chats.map((c) => c.jid).toList(),
      ['pin-new@s.whatsapp.net', 'pin-old@s.whatsapp.net', 'normal@s.whatsapp.net'],
    );

    // Open chat & receive live chat_updated with pinnedMessageText
    await ctrl.openChat('pin-new@s.whatsapp.net');
    expect(ctrl.activePinnedMessage, isNull);

    ctrl.handleWsEventForTest({
      'type': 'wa_event',
      'eventType': 'chat_updated',
      'data': {
        'jid': 'pin-new@s.whatsapp.net',
        'pinnedMessageId': 'pm-99',
        'pinnedMessageText': 'Agenda rilis diperbarui',
      },
    });
    expect(ctrl.activePinnedMessage?.id, 'pm-99');
    expect(ctrl.activePinnedMessage?.text, 'Agenda rilis diperbarui');

    // Receiving metadata_synced refreshes chats and clears negative avatar cache
    await ctrl.fetchAvatarLazy('normal@s.whatsapp.net');
    expect(ctrl.isAvatarMissing('normal@s.whatsapp.net'), isTrue);
    ctrl.handleWsEventForTest({
      'type': 'wa_event',
      'eventType': 'metadata_synced',
      'data': {'updatedContacts': 3},
    });
    expect(ctrl.isAvatarMissing('normal@s.whatsapp.net'), isFalse);
  });
}
