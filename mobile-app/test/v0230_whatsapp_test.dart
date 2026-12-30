import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:coredeck_mobile/core/whatsapp_controller.dart';
import 'package:coredeck_mobile/core/whatsapp_service.dart';
import 'package:coredeck_mobile/screens/whatsapp/whatsapp_chat_room_screen.dart';
import 'package:coredeck_mobile/screens/whatsapp/whatsapp_screen.dart';
import 'package:coredeck_mobile/screens/whatsapp/whatsapp_widgets.dart';

class FakeWhatsAppApi implements WhatsAppApi {
  WaStatus status;
  List<WaChat> chats;
  Map<String, List<WaMessage>> messagesByChat;
  final List<(String jid, String text, String? quotedId)> sentTexts = [];
  final List<(String msgId, List<String> targets)> forwardedCalls = [];
  final List<(String msgId, bool forEveryone)> deletedCalls = [];
  final List<(String jid, bool exclude)> privacyCalls = [];

  FakeWhatsAppApi({
    this.status = const WaStatus(running: true, connected: false, paired: false),
    List<WaChat>? chats,
    Map<String, List<WaMessage>>? messagesByChat,
  })  : chats = chats ?? [],
        messagesByChat = messagesByChat ?? {};

  @override
  Future<WaStatus> getStatus() async => status;

  @override
  Future<({bool ok, String? qr, String? error})> startQrPairing() async =>
      (ok: true, qr: '2@mock-qr-payload-coredeck', error: null);

  @override
  Future<({bool ok, String? code, String? error})> requestPairingCode(String phone) async =>
      (ok: true, code: 'ABCD-1234', error: null);

  @override
  Future<bool> logout() async {
    status = const WaStatus(running: true, connected: false, paired: false);
    return true;
  }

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
  Future<WaSearchResult> search(String query, {int limit = 30}) async {
    final q = query.toLowerCase();
    return WaSearchResult(
      query: query,
      chats: chats.where((c) => c.displayName.toLowerCase().contains(q)).toList(),
      messages: messagesByChat.values
          .expand((l) => l)
          .where((m) => m.body.toLowerCase().contains(q))
          .toList(),
    );
  }

  @override
  Future<List<WaMessage>> getMessages(String chatJid, {int beforeTs = 0, int limit = 50}) async =>
      List<WaMessage>.from(messagesByChat[chatJid] ?? const []);

  @override
  Future<bool> requestBackfill(String chatJid) async => true;

  @override
  Future<({bool ok, String? messageId, int timestamp, String? error})> sendText(
    String chatJid,
    String text, {
    String? quotedId,
  }) async {
    sentTexts.add((chatJid, text, quotedId));
    return (
      ok: true,
      messageId: 'sent-${sentTexts.length}',
      timestamp: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      error: null,
    );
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
  }) async =>
      (ok: true, messageId: 'media-1', timestamp: 1700000500, error: null);

  @override
  Future<({bool ok, String? messageId, String? error})> attachPcFile(
    String chatJid, {
    String? root,
    String? path,
    String? clipDropFileName,
    String? caption,
    String? quotedId,
  }) async =>
      (ok: true, messageId: 'pcfile-1', error: null);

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
  Future<bool> deleteMessage(String messageId, String chatJid, {bool forEveryone = false}) async {
    deletedCalls.add((messageId, forEveryone));
    return true;
  }

  @override
  Future<({bool ok, int forwardedCount, String? error})> forwardMessage(
    String messageId,
    String chatJid,
    List<String> targetJids,
  ) async {
    forwardedCalls.add((messageId, targetJids));
    return (ok: true, forwardedCount: targetJids.length, error: null);
  }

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
    if (excludeFromNara != null) privacyCalls.add((chatJid, excludeFromNara));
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
  Future<bool> markRead(String chatJid) async => true;

  @override
  Future<bool> sendTyping(String chatJid, bool typing) async => true;

  @override
  Future<Uint8List?> downloadMedia(String messageId, {String? chatJid}) async => Uint8List.fromList([1, 2, 3]);

  @override
  Future<WaChatSummary> summarizeChat(String chatJid, {int limit = 40}) async => WaChatSummary(
        ok: true,
        chatJid: chatJid,
        chatName: 'Tim CoreDeck',
        summary: 'Diskusi rilis v0.23.0 malam ini.',
        actionItems: const ['Jalankan semua unit test'],
        links: const ['https://coredeck.local'],
      );

  @override
  Future<WaUnreadDigest> getUnreadDigest() async => const WaUnreadDigest(
        ok: true,
        totalUnreadChats: 2,
        skippedPrivacyCount: 1,
        items: [WaUnreadDigestItem(chatJid: 'g1@g.us', chatName: 'Tim CoreDeck', unreadCount: 3, summary: 'Rilis malam ini')],
        summary: 'Ada 1 grup belum dibaca.',
        spokenText: 'Ada 1 grup belum dibaca.',
      );

  @override
  Future<({bool ok, List<WaSmartReplyDraft> drafts, String? error})> getSmartReplies(String chatJid) async => (
        ok: true,
        drafts: const [
          WaSmartReplyDraft(style: 'jaksel', label: 'Jaksel', text: 'Siap gas banget!'),
          WaSmartReplyDraft(style: 'ringkas', label: 'Ringkas', text: 'Oke, siap.'),
          WaSmartReplyDraft(style: 'formal', label: 'Formal', text: 'Baik, terima kasih atas informasinya.'),
        ],
        error: null,
      );

  @override
  Future<({bool ok, String text, String? error})> transcribeVoiceNote(String messageId, String chatJid) async =>
      (ok: true, text: 'Halo ini transkrip voice note', error: null);

  @override
  WaPinnedMessage? lastPinnedMessage(String chatJid) => null;

  @override
  Future<WaSyncMetadataResult> syncMetadata() async =>
      const WaSyncMetadataResult(ok: true, updatedContacts: 2, updatedGroups: 1, updatedPinned: 1);

  @override
  Future<Uint8List?> getAvatar(String jid) async => null;

  @override
  Future<WaStickersResult> listStickers() async => const WaStickersResult(ok: true);

  @override
  Future<Uint8List?> downloadStickerFile(String stickerId) async => null;

  @override
  Future<bool> setStickerFavorite(String stickerId, bool favorite) async => true;

  @override
  Future<({bool ok, String? messageId, int timestamp, String? error})> sendSticker(
    String chatJid, {
    String? stickerId,
    Uint8List? bytes,
    String mimeType = 'image/webp',
    bool animated = false,
    String? replyToId,
  }) async =>
      (ok: true, messageId: 'stk-1', timestamp: 1700000600, error: null);

  @override
  Future<WaImportExportResult> importChatExport({
    required String fileName,
    required Uint8List bytes,
    String? chatName,
    String? jid,
  }) async =>
      const WaImportExportResult(ok: true, importedCount: 0, skippedDuplicates: 0);
}

void main() {
  testWidgets('Pairing requires anti-ban disclaimer before QR & 8-digit pairing code', (tester) async {
    final api = FakeWhatsAppApi();
    final ctrl = WhatsAppController(api: api);
    await ctrl.refreshStatus();

    await tester.pumpWidget(MaterialApp(home: WhatsAppScreen(controllerOverride: ctrl)));
    await tester.pumpAndSettle();

    // Generate QR button MUST be disabled until disclaimer checkbox is checked
    final qrBtnBefore = tester.widget<FilledButton>(find.byKey(const ValueKey('wa_generate_qr_btn')));
    expect(qrBtnBefore.onPressed, isNull);

    // Check disclaimer checkbox
    await tester.tap(find.byKey(const ValueKey('wa_disclaimer_checkbox')));
    await tester.pumpAndSettle();

    final qrBtnAfter = tester.widget<FilledButton>(find.byKey(const ValueKey('wa_generate_qr_btn')));
    expect(qrBtnAfter.onPressed, isNotNull);

    // Generate QR renders QR box
    await tester.ensureVisible(find.byKey(const ValueKey('wa_generate_qr_btn')));
    await tester.tap(find.byKey(const ValueKey('wa_generate_qr_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('wa_qr_box')), findsOneWidget);

    // Switch to 8-digit Pairing Code mode & request code
    await tester.ensureVisible(find.text('Kode 8 digit'));
    await tester.tap(find.text('Kode 8 digit'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('wa_phone_input')), '6281234567890');
    await tester.ensureVisible(find.byKey(const ValueKey('wa_request_code_btn')));
    await tester.tap(find.byKey(const ValueKey('wa_request_code_btn')));
    await tester.pumpAndSettle();
    expect(find.text('ABCD-1234'), findsOneWidget);
  });

  testWidgets('Chat list filters work & strictly ZERO BackdropFilter inside ListView.builder', (tester) async {
    final api = FakeWhatsAppApi(
      status: const WaStatus(running: true, connected: true, paired: true),
      chats: const [
        WaChat(jid: '1@s.whatsapp.net', displayName: 'Budi', unreadCount: 2, pinned: true, lastMessageTs: 1700000200),
        WaChat(jid: 'g1@g.us', displayName: 'Tim CoreDeck', isGroup: true, unreadCount: 0, lastMessageTs: 1700000100),
        WaChat(jid: 'arch@s.whatsapp.net', displayName: 'Arsip Lama', archived: true, lastMessageTs: 1700000050),
      ],
    );
    final ctrl = WhatsAppController(api: api);
    await ctrl.refreshStatus();

    await tester.pumpWidget(MaterialApp(home: WhatsAppScreen(controllerOverride: ctrl)));
    await tester.pumpAndSettle();

    // 120fps Glass Rule: ZERO BackdropFilter inside scrolling ListView.builder
    expect(
      find.descendant(of: find.byKey(const ValueKey('wa_chat_list_view')), matching: find.byType(BackdropFilter)),
      findsNothing,
    );

    expect(find.text('Budi'), findsOneWidget);
    expect(find.text('Tim CoreDeck'), findsOneWidget);
    expect(find.text('Arsip Lama'), findsNothing);

    // Filter Groups
    await tester.tap(find.byKey(const ValueKey('wa_filter_groups')));
    await tester.pumpAndSettle();
    expect(find.text('Tim CoreDeck'), findsOneWidget);
    expect(find.text('Budi'), findsNothing);

    // Filter Archived
    await tester.tap(find.byKey(const ValueKey('wa_filter_archived')));
    await tester.pumpAndSettle();
    expect(find.text('Arsip Lama'), findsOneWidget);
  });

  testWidgets('Chat room: swipe-to-reply, smart replies fill composer without auto-send, privacy lock, edit 15m window, delete confirm, forward max 5', (tester) async {
    final now = DateTime(2026, 12, 30, 12, 0, 0);
    final freshTs = now.subtract(const Duration(minutes: 3)).millisecondsSinceEpoch ~/ 1000;
    final oldTs = now.subtract(const Duration(minutes: 20)).millisecondsSinceEpoch ~/ 1000;

    final chats = List<WaChat>.generate(
      7,
      (i) => WaChat(jid: '$i@s.whatsapp.net', displayName: 'Kontak $i', lastMessageTs: 1700000000 + i),
    );
    final api = FakeWhatsAppApi(
      status: const WaStatus(running: true, connected: true, paired: true),
      chats: chats,
      messagesByChat: {
        '0@s.whatsapp.net': [
          WaMessage(id: 'm-fresh', chatJid: '0@s.whatsapp.net', fromMe: true, timestamp: freshTs, body: 'Pesan baru banget'),
          WaMessage(id: 'm-old', chatJid: '0@s.whatsapp.net', fromMe: true, timestamp: oldTs, body: 'Pesan lama lewat 15m'),
        ],
      },
    );
    final ctrl = WhatsAppController(api: api);
    await ctrl.refreshStatus();

    await tester.pumpWidget(
      MaterialApp(
        home: WhatsAppChatRoomScreen(
          controller: ctrl,
          chat: chats[0],
          nowOverride: now,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // ZERO BackdropFilter inside message ListView.builder
    expect(
      find.descendant(of: find.byKey(const ValueKey('wa_messages_list_view')), matching: find.byType(BackdropFilter)),
      findsNothing,
    );

    // 1. Swipe-to-reply sets replying banner
    await tester.drag(find.byKey(const ValueKey('wa_msg_swipe_m-fresh')), const Offset(300, 0));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('wa_reply_edit_banner')), findsOneWidget);
    expect(ctrl.replyingTo?.id, 'm-fresh');

    // 2. Smart Reply Draft fills composer ONLY and NEVER auto-sends!
    await tester.tap(find.byKey(const ValueKey('wa_smart_replies_btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('wa_smart_replies_bar')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('wa_smart_reply_jaksel')));
    await tester.pumpAndSettle();
    final composer = tester.widget<TextField>(find.byKey(const ValueKey('wa_composer_field')));
    expect(composer.controller?.text, 'Siap gas banget!');
    expect(api.sentTexts, isEmpty); // CRITICAL: NEVER auto-sent!

    // 3. Per-Chat Privacy Lock toggle ("Exclude from Nara AI")
    await tester.tap(find.byKey(const ValueKey('wa_chat_menu_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('wa_privacy_lock_menu_item')));
    await tester.pumpAndSettle();
    expect(api.privacyCalls, contains(('0@s.whatsapp.net', true)));

    // 4. Long-press OLD message (>15m) -> Edit disabled
    await tester.longPress(find.byKey(const ValueKey('wa_msg_bubble_m-old')));
    await tester.pumpAndSettle();
    final oldEditTile = tester.widget<ListTile>(find.byKey(const ValueKey('wa_action_edit_tile')));
    expect(oldEditTile.enabled, isFalse);

    // Open Delete confirm -> delete for me
    await tester.tap(find.byKey(const ValueKey('wa_action_delete_tile')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('wa_delete_confirm_panel')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('wa_delete_for_me_btn')));
    await tester.pumpAndSettle();
    expect(api.deletedCalls, contains(('m-old', false)));

    // 5. Long-press FRESH message (<15m) -> Edit enabled + Forward capped at max 5 chats
    await tester.longPress(find.byKey(const ValueKey('wa_msg_bubble_m-fresh')));
    await tester.pumpAndSettle();
    final freshEditTile = tester.widget<ListTile>(find.byKey(const ValueKey('wa_action_edit_tile')));
    expect(freshEditTile.enabled, isTrue);

    await tester.tap(find.byKey(const ValueKey('wa_action_forward_tile')));
    await tester.pumpAndSettle();

    // Select 6 chats -> 6th MUST be ignored/disabled (strict max 5!)
    for (int i = 0; i < 6; i++) {
      await tester.tap(find.byKey(ValueKey('wa_fwd_chat_$i@s.whatsapp.net')), warnIfMissed: false);
      await tester.pumpAndSettle();
    }
    expect(find.text('5/5'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('wa_forward_submit_btn')));
    await tester.pumpAndSettle();
    expect(api.forwardedCalls.single.$2.length, 5);
  });

  testWidgets('Nara Confirmation Card requires explicit Confirm Send (Edit/Cancel work, never auto-sends)', (tester) async {
    String? confirmedText;
    bool cancelled = false;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WhatsAppNaraConfirmCard(
            pending: const WaPendingSendAction(
              jid: '628111@s.whatsapp.net',
              contactName: 'Budi',
              text: 'Gue otw 10 menit lagi',
            ),
            onConfirm: (txt) async => confirmedText = txt,
            onCancel: () => cancelled = true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Has not sent automatically
    expect(confirmedText, isNull);

    // Edit text then confirm
    await tester.tap(find.byKey(const ValueKey('wa_confirm_edit_btn')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('wa_confirm_edit_field')), 'Otw 5 menit lagi');
    await tester.tap(find.byKey(const ValueKey('wa_confirm_send_btn')));
    await tester.pumpAndSettle();

    expect(confirmedText, 'Otw 5 menit lagi');
    expect(cancelled, isFalse);
  });

  test('Live WS events update edits, deletes, reactions, and stars in open chat', () async {
    final api = FakeWhatsAppApi(
      status: const WaStatus(running: true, connected: true, paired: true),
      chats: const [
        WaChat(jid: 'c1@s.whatsapp.net', displayName: 'Sinta', lastMessageTs: 1700000100),
      ],
      messagesByChat: {
        'c1@s.whatsapp.net': const [
          WaMessage(id: 'm1', chatJid: 'c1@s.whatsapp.net', fromMe: true, timestamp: 1700000100, body: 'Halo awal'),
          WaMessage(id: 'm2', chatJid: 'c1@s.whatsapp.net', fromMe: false, timestamp: 1700000105, body: 'Pesan kedua'),
        ],
      },
    );
    final ctrl = WhatsAppController(api: api);
    await ctrl.openChat('c1@s.whatsapp.net');
    expect(ctrl.messages.length, 2);

    // 1. message_edited
    ctrl.handleWsEventForTest({
      'type': 'wa_event',
      'eventType': 'message_edited',
      'data': {
        'type': 'message_edited',
        'data': {'id': 'm1', 'chatJid': 'c1@s.whatsapp.net', 'body': 'Halo revisi', 'editedAt': 1700000200},
      },
    });
    expect(ctrl.messages.first.body, 'Halo revisi');
    expect(ctrl.messages.first.edited, isTrue);

    // 2. message_reaction
    ctrl.handleWsEventForTest({
      'type': 'wa_event',
      'eventType': 'message_reaction',
      'data': {
        'type': 'message_reaction',
        'data': {
          'id': 'm1',
          'chatJid': 'c1@s.whatsapp.net',
          'reactions': {'sinta': '👍'},
        },
      },
    });
    expect(ctrl.messages.first.reactions['sinta'], '👍');

    // 3. message_starred
    ctrl.handleWsEventForTest({
      'type': 'wa_event',
      'eventType': 'message_starred',
      'data': {
        'type': 'message_starred',
        'data': {'id': 'm1', 'chatJid': 'c1@s.whatsapp.net', 'starred': true},
      },
    });
    expect(ctrl.messages.first.starred, isTrue);

    // 4. message_deleted (forEveryone)
    ctrl.handleWsEventForTest({
      'type': 'wa_event',
      'eventType': 'message_deleted',
      'data': {
        'type': 'message_deleted',
        'data': {'id': 'm2', 'chatJid': 'c1@s.whatsapp.net', 'forEveryone': true},
      },
    });
    expect(ctrl.messages.last.deletedForEveryone, isTrue);
    expect(ctrl.messages.last.body, isEmpty);

    // 5. message_deleted (forMe removes from list)
    ctrl.handleWsEventForTest({
      'type': 'wa_event',
      'eventType': 'message_deleted',
      'data': {
        'type': 'message_deleted',
        'data': {'id': 'm2', 'chatJid': 'c1@s.whatsapp.net', 'forEveryone': false},
      },
    });
    expect(ctrl.messages.length, 1);
  });
}
