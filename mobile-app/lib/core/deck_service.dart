import 'dart:typed_data';

import '../models/deck_feature_models.dart';
import '../models/deck_models.dart';
import 'api_client.dart';
import 'connection_manager.dart';

class AutomationsConfigModel {
  final bool autoDucking;
  final bool handoffEnabled;
  final bool autoKillHang;
  final bool autoCloseDuplicateTabs;
  final bool autoFocusMonitor2;
  final bool smartReadLater;
  final bool closeAllUndo;
  final bool autoSortFiles;
  final bool autoCleanTemp;
  final bool autoClipScreenshots;
  final bool contextMenuSendTo;

  const AutomationsConfigModel({
    required this.autoDucking,
    required this.handoffEnabled,
    required this.autoKillHang,
    required this.autoCloseDuplicateTabs,
    required this.autoFocusMonitor2,
    required this.smartReadLater,
    required this.closeAllUndo,
    required this.autoSortFiles,
    required this.autoCleanTemp,
    required this.autoClipScreenshots,
    required this.contextMenuSendTo,
  });

  factory AutomationsConfigModel.fromJson(Map<String, dynamic> json) {
    return AutomationsConfigModel(
      autoDucking: json['autoDucking'] == true,
      handoffEnabled: json['handoffEnabled'] != false,
      autoKillHang: json['autoKillHang'] == true,
      autoCloseDuplicateTabs: json['autoCloseDuplicateTabs'] == true,
      autoFocusMonitor2: json['autoFocusMonitor2'] == true,
      smartReadLater: json['smartReadLater'] != false,
      closeAllUndo: json['closeAllUndo'] != false,
      autoSortFiles: json['autoSortFiles'] != false,
      autoCleanTemp: json['autoCleanTemp'] != false,
      autoClipScreenshots: json['autoClipScreenshots'] != false,
      contextMenuSendTo: json['contextMenuSendTo'] == true,
    );
  }
}

class ReadLaterEntry {
  final String id;
  final String url;
  final String title;
  final String savedAtUtc;

  const ReadLaterEntry({
    required this.id,
    required this.url,
    required this.title,
    required this.savedAtUtc,
  });

  factory ReadLaterEntry.fromJson(Map<String, dynamic> json) {
    return ReadLaterEntry(
      id: (json['id'] ?? '').toString(),
      url: (json['url'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      savedAtUtc: (json['savedAtUtc'] ?? '').toString(),
    );
  }
}

class DeckService {
  final ConnectionManager connectionManager;

  DeckService(this.connectionManager);

  (String baseUrl, PairedHostCredentials creds) _requireOnline() {
    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;
    if (baseUrl == null || creds == null || !connectionManager.status.isOnline) {
      throw CoreDeckApiException(0, 'PC sedang offline. Hubungkan via USB atau LAN.');
    }
    return (baseUrl, creds);
  }

  // --- Remote Power ---
  Future<PowerTimerStatus> getPowerStatus() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/power/status',
      creds: creds,
    );
    return PowerTimerStatus.fromJson(json);
  }

  Future<(String message, PowerTimerStatus status)> sendPowerAction(
    String action, {
    int delaySeconds = 0,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/power/action',
      creds: creds,
      payload: {'action': action, 'delaySeconds': delaySeconds},
    );
    final statusJson = json['status'] is Map<String, dynamic>
        ? json['status'] as Map<String, dynamic>
        : <String, dynamic>{};
    return (
      (json['message'] ?? 'Perintah dikirim').toString(),
      PowerTimerStatus.fromJson(statusJson),
    );
  }

  // --- Sleep Timer ---
  Future<SleepTimerStatus> getSleepTimerStatus() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/sleep-timer',
      creds: creds,
    );
    return SleepTimerStatus.fromJson(json);
  }

  Future<SleepTimerStatus> cancelSleepTimer() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/sleep-timer',
      creds: creds,
      payload: const {'action': 'cancel'},
    );
    return SleepTimerStatus.fromJson(json);
  }

  // --- Audio Mixer & Output Switcher (Shared Host-Keyed SWR Cache for 0ms Instant Open) ---
  static final Map<String, ({AudioMixerSnapshot snapshot, DateTime fetchedAt})> _audioSnapshotCache = {};

  String? _audioCacheKey() {
    final creds = connectionManager.credentials;
    final hostId = creds?.clientId.trim();
    if (hostId != null && hostId.isNotEmpty) return hostId;
    final base = connectionManager.status.activeBaseUrl?.trim();
    return (base != null && base.isNotEmpty) ? base : null;
  }

  /// Returns the last known [AudioMixerSnapshot] for the active paired PC (0ms instant UI open).
  AudioMixerSnapshot? getCachedAudioSnapshot() {
    final key = _audioCacheKey();
    if (key == null) return null;
    return _audioSnapshotCache[key]?.snapshot;
  }

  void updateCachedAudioSnapshot(AudioMixerSnapshot snapshot) {
    final key = _audioCacheKey();
    if (key == null) return;
    _audioSnapshotCache[key] = (snapshot: snapshot, fetchedAt: DateTime.now());
  }

  static void clearAudioSnapshotCache() {
    _audioSnapshotCache.clear();
  }

  /// Silent fire-and-forget cache pre-warm called when the phone connects to the PC.
  Future<void> prewarmAudioSnapshot() async {
    if (!connectionManager.status.isOnline) return;
    try {
      await getAudioSnapshot();
    } catch (_) {}
  }

  Future<AudioMixerSnapshot> getAudioSnapshot() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/audio',
      creds: creds,
    );
    final snap = AudioMixerSnapshot.fromJson(json);
    updateCachedAudioSnapshot(snap);
    return snap;
  }

  Future<void> setMasterAudio({int? volumePercent, bool? mute}) async {
    final (baseUrl, creds) = _requireOnline();
    await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/audio/master',
      creds: creds,
      payload: {
        if (volumePercent != null) 'volumePercent': volumePercent,
        if (mute != null) 'mute': mute,
      },
    );
  }

  /// Smart Auto-Ducking: lowers PC speaker to ~18% while Nara listens and restores after reply.
  Future<void> setPcSpeakerDuck(bool active, {int targetPercent = 18}) async {
    if (!connectionManager.status.isOnline) return;
    final (baseUrl, creds) = _requireOnline();
    await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/audio/duck',
      creds: creds,
      payload: {
        'active': active,
        'targetPercent': targetPercent.clamp(10, 35),
      },
    );
  }

  Future<bool> toggleMicMute({bool? mute, bool toggle = true}) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/audio/mic',
      creds: creds,
      payload: {
        if (mute != null) 'mute': mute,
        'toggle': toggle,
      },
    );
    return json['micMuted'] == true;
  }

  Future<void> setAppAudio({required int pid, int? volumePercent, bool? mute}) async {
    final (baseUrl, creds) = _requireOnline();
    await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/audio/app',
      creds: creds,
      payload: {
        'pid': pid,
        if (volumePercent != null) 'volumePercent': volumePercent,
        if (mute != null) 'mute': mute,
      },
    );
  }

  Future<String> switchAudioOutput(String deviceId) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/audio/output',
      creds: creds,
      payload: {'deviceId': deviceId},
    );
    return (json['message'] ?? 'Output diganti').toString();
  }

  Future<bool> setNaraPersonaTone(String personaTone) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/nara/config',
      creds: creds,
      payload: {'personaTone': personaTone},
    );
    return json['ok'] == true;
  }

  Future<({String appName, String processName, String title})?> getActiveWindowContext() async {
    if (!connectionManager.status.isOnline) return null;
    try {
      final (baseUrl, creds) = _requireOnline();
      final json = await connectionManager.apiClient.signedGet(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/nara/active-context',
        creds: creds,
      );
      if (json['ok'] != true) return null;
      return (
        appName: (json['appName'] ?? '').toString(),
        processName: (json['processName'] ?? '').toString(),
        title: (json['title'] ?? '').toString(),
      );
    } catch (_) {
      return null;
    }
  }

  Future<({bool ok, String message})> showScreenNumbers() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/nara/som/show',
      creds: creds,
      payload: const {},
    );
    return (
      ok: json['ok'] == true,
      message: (json['message'] ?? 'Nomor tampil di layar.').toString(),
    );
  }

  Future<({bool ok, String message})> sendBrowserPlayerControl(String action) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/browser/command',
      creds: creds,
      payload: {'command': 'player_control', 'payload': {'action': action}},
    );
    return (
      ok: json['ok'] == true,
      message: (json['message'] ?? '').toString(),
    );
  }

  // --- Shortcut Pad ---
  Future<List<DeckShortcut>> listShortcuts() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/shortcuts',
      creds: creds,
    );
    final raw = json['shortcuts'] is List ? json['shortcuts'] as List : const [];
    return raw.whereType<Map<String, dynamic>>().map(DeckShortcut.fromJson).toList();
  }

  Future<DeckShortcut> createShortcut({
    required String label,
    required String icon,
    required String actionType,
    required String payload,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/shortcuts',
      creds: creds,
      payload: {
        'label': label,
        'icon': icon,
        'actionType': actionType,
        'payload': payload,
      },
    );
    return DeckShortcut.fromJson(json);
  }

  Future<void> deleteShortcut(String id) async {
    final (baseUrl, creds) = _requireOnline();
    await connectionManager.apiClient.signedDelete(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/shortcuts/$id',
      creds: creds,
    );
  }

  Future<void> runShortcut(String id) async {
    final (baseUrl, creds) = _requireOnline();
    await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/shortcuts/$id/run',
      creds: creds,
      payload: const {},
    );
  }

  // --- Touchpad & Keyboard (WebSocket low-latency) ---
  void sendTouchpadMove(int dx, int dy) {
    connectionManager.sendWsEvent({'type': 'touchpad_move', 'dx': dx, 'dy': dy});
  }

  void sendTouchpadClick({String button = 'left', bool doubleClick = false}) {
    connectionManager.sendWsEvent({
      'type': 'touchpad_click',
      'button': button,
      'double': doubleClick,
    });
  }

  void sendTouchpadScroll(int dy, {int dx = 0}) {
    connectionManager.sendWsEvent({'type': 'touchpad_scroll', 'dy': dy, 'dx': dx});
  }

  static List<String> _splitTextSafely(String text, {int maxChunkLength = 200}) {
    if (text.length <= maxChunkLength) return [text];
    final chunks = <String>[];
    int start = 0;
    while (start < text.length) {
      int end = start + maxChunkLength;
      if (end >= text.length) {
        chunks.add(text.substring(start));
        break;
      }
      // Avoid splitting in the middle of a UTF-16 surrogate pair
      final lastUnit = text.codeUnitAt(end - 1);
      if (lastUnit >= 0xD800 && lastUnit <= 0xDBFF && end > start + 1) {
        end -= 1;
      }
      chunks.add(text.substring(start, end));
      start = end;
    }
    return chunks;
  }

  Future<void> sendKeyboardText(String text) async {
    if (text.isEmpty) return;

    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;
    final isWsOnline = connectionManager.status.isOnline;
    final canHttp = baseUrl != null && creds != null;

    // Long text (> 400 chars) or when WebSocket is disconnected:
    // send over signed HTTP POST /api/v1/deck/input/text so paragraphs are never cut off by WS frame limits.
    if ((text.length > 400 || !isWsOnline) && canHttp) {
      try {
        await connectionManager.apiClient.signedPost(
          baseUrl: baseUrl,
          pathAndQuery: '/api/v1/deck/input/text',
          creds: creds,
          payload: {'text': text},
          timeout: const Duration(seconds: 15),
        );
        return;
      } catch (_) {
        if (!isWsOnline) return;
      }
    }

    // Short text with active WS: ultra-low-latency direct event
    if (text.length <= 400) {
      try {
        connectionManager.sendWsEvent({'type': 'keyboard_text', 'text': text});
        return;
      } catch (_) {
        if (canHttp) {
          try {
            await connectionManager.apiClient.signedPost(
              baseUrl: baseUrl,
              pathAndQuery: '/api/v1/deck/input/text',
              creds: creds,
              payload: {'text': text},
              timeout: const Duration(seconds: 10),
            );
          } catch (_) {}
        }
        return;
      }
    }

    // Safety fallback if HTTP failed for long text: ordered surrogate-safe chunks over WS
    final chunks = _splitTextSafely(text, maxChunkLength: 200);
    for (int i = 0; i < chunks.length; i++) {
      try {
        connectionManager.sendWsEvent({'type': 'keyboard_text', 'text': chunks[i]});
      } catch (_) {
        break;
      }
      if (i + 1 < chunks.length) {
        await Future<void>.delayed(const Duration(milliseconds: 14));
      }
    }
  }

  void sendKeyboardCombo(List<String> keys) {
    if (keys.isEmpty) return;
    connectionManager.sendWsEvent({'type': 'keyboard_key', 'keys': keys});
  }

  void sendKeyboardKeyState(String key, {required bool down}) {
    if (key.isEmpty) return;
    connectionManager.sendWsEvent({
      'type': 'keyboard_state',
      'key': key,
      'down': down,
    });
  }

  // --- Window Manager (Alt+Tab) ---
  Future<List<WindowItem>> listWindows() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/windows',
      creds: creds,
    );
    final raw = json['windows'] is List ? json['windows'] as List : const [];
    return raw.whereType<Map<String, dynamic>>().map(WindowItem.fromJson).toList();
  }

  Future<void> windowAction(int hwnd, String action) async {
    final (baseUrl, creds) = _requireOnline();
    await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/windows/action',
      creds: creds,
      payload: {'hwnd': hwnd, 'action': action},
    );
  }

  Future<({bool ok, String message})> quickWindowAction(String action, {String? app}) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/window-action',
      creds: creds,
      payload: {
        'action': action,
        if (app != null && app.isNotEmpty) 'app': app,
      },
    );
    return (
      ok: json['ok'] == true,
      message: (json['message'] ?? 'Aksi window selesai.').toString(),
    );
  }

  // --- Nara Permanent Memory (SQLite Skills / Triggers) ---
  Future<({List<NaraMemoryItem> items, List<NaraMemorySuggestion> suggestions})> listNaraMemories() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/nara/memories',
      creds: creds,
    );
    final rawItems = json['items'] is List ? json['items'] as List : const [];
    final rawSug = json['suggestions'] is List ? json['suggestions'] as List : const [];
    return (
      items: rawItems.whereType<Map<String, dynamic>>().map(NaraMemoryItem.fromJson).toList(),
      suggestions: rawSug.whereType<Map<String, dynamic>>().map(NaraMemorySuggestion.fromJson).toList(),
    );
  }

  Future<NaraMemoryItem> saveNaraMemory({
    String? id,
    required String triggerPhrase,
    required String actionType,
    required String actionPayload,
    String description = '',
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/nara/memories',
      creds: creds,
      payload: {
        if (id != null && id.isNotEmpty) 'id': id,
        'triggerPhrase': triggerPhrase,
        'actionType': actionType,
        'actionPayload': actionPayload,
        'description': description,
      },
    );
    final item = json['item'];
    if (item is Map<String, dynamic>) {
      return NaraMemoryItem.fromJson(item);
    }
    return NaraMemoryItem(
      id: id ?? '',
      triggerPhrase: triggerPhrase,
      actionType: actionType,
      actionPayload: actionPayload,
      description: description,
      useCount: 0,
    );
  }

  Future<bool> deleteNaraMemory(String id) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedDelete(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/nara/memories/${Uri.encodeComponent(id)}',
      creds: creds,
    );
    return json['ok'] == true;
  }

  Future<({bool ok, String message})> runNaraMemory(String id) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/nara/memories/${Uri.encodeComponent(id)}/run',
      creds: creds,
      payload: const {},
    );
    return (
      ok: json['ok'] == true,
      message: (json['message'] ?? 'Memory dijalankan.').toString(),
    );
  }

  Future<({int imported, List<NaraMemoryItem> items})> importNaraMemories(
    List<Map<String, dynamic>> items,
  ) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/nara/memories/import',
      creds: creds,
      payload: {'items': items},
    );
    final rawItems = json['items'] is List ? json['items'] as List : const [];
    return (
      imported: json['imported'] is int ? json['imported'] as int : 0,
      items: rawItems.whereType<Map<String, dynamic>>().map(NaraMemoryItem.fromJson).toList(),
    );
  }

  Future<(int closedCount, int skippedProtectedCount)> closeWindowsBatch(List<int> hwnds) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/windows/close-batch',
      creds: creds,
      payload: {'hwnds': hwnds},
    );
    return (
      (json['closedCount'] is int) ? json['closedCount'] as int : 0,
      (json['skippedProtectedCount'] is int) ? json['skippedProtectedCount'] as int : 0,
    );
  }

  // --- Gaming Mode: Sunshine Game Stream ---
  Future<({bool installed, bool running, String message})> ensureSunshineRunning() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/gaming/sunshine',
      creds: creds,
      payload: const {},
    );
    return (
      installed: json['installed'] == true,
      running: json['running'] == true,
      message: (json['message'] ?? 'Memeriksa Sunshine...').toString(),
    );
  }

  Future<({bool ok, bool installed, bool running, String message})> stopSunshine() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/gaming/sunshine/stop',
      creds: creds,
      payload: const {},
    );
    return (
      ok: json['ok'] == true,
      installed: json['installed'] == true,
      running: json['running'] == true,
      message: (json['message'] ?? 'Mematikan Sunshine...').toString(),
    );
  }

  // --- Safe App Launcher & Web Search (Jarvis + Deck) ---
  Future<({bool ok, String action, String displayName, String message})> executeAppAction(
    String app, {
    String action = 'open',
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/apps/action',
      creds: creds,
      payload: {'app': app, 'action': action},
    );
    return (
      ok: json['ok'] == true,
      action: (json['action'] ?? action).toString(),
      displayName: (json['displayName'] ?? app).toString(),
      message: (json['message'] ?? 'Perintah aplikasi dikirim.').toString(),
    );
  }

  Future<({bool ok, String message})> openUrlOnPc(
    String url, {
    String? browser,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/open-url',
      creds: creds,
      payload: {
        'url': url,
        if (browser != null && browser.isNotEmpty) 'browser': browser,
      },
    );
    return (
      ok: json['ok'] == true,
      message: (json['message'] ?? 'Link dibuka di PC.').toString(),
    );
  }

  Future<({bool ok, int restoredCount, String message})> restoreLastClosedWindows() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/windows/restore-last',
      creds: creds,
      payload: const {},
    );
    return (
      ok: json['ok'] == true,
      restoredCount: (json['restoredCount'] is int) ? json['restoredCount'] as int : 0,
      message: (json['message'] ?? 'Mengembalikan aplikasi...').toString(),
    );
  }

  Future<int> getLastClosedWindowsCount() async {
    try {
      final (baseUrl, creds) = _requireOnline();
      final json = await connectionManager.apiClient.signedGet(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/deck/windows/last-closed',
        creds: creds,
      );
      return (json['count'] is int) ? json['count'] as int : 0;
    } catch (_) {
      return 0;
    }
  }

  // --- Automations Settings & Actions ---
  Future<AutomationsConfigModel> getAutomationsConfig() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/automations/config',
      creds: creds,
    );
    return AutomationsConfigModel.fromJson(json);
  }

  Future<AutomationsConfigModel> updateAutomationsConfig(Map<String, dynamic> patch) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/automations/config',
      creds: creds,
      payload: patch,
    );
    return AutomationsConfigModel.fromJson(json);
  }

  Future<({bool ok, String message})> killHungAppConfirmed(int pid) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/automations/kill-hung',
      creds: creds,
      payload: {'pid': pid},
    );
    return (
      ok: json['ok'] == true,
      message: (json['message'] ?? 'Memproses...').toString(),
    );
  }

  Future<({bool ok, int closedCount, String message})> closeDuplicateTabs() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/automations/close-duplicate-tabs',
      creds: creds,
      payload: const {},
    );
    return (
      ok: json['ok'] == true,
      closedCount: (json['closedCount'] is int) ? json['closedCount'] as int : 0,
      message: (json['message'] ?? 'Selesai memeriksa tab duplikat.').toString(),
    );
  }

  Future<List<ReadLaterEntry>> listReadLater() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/automations/read-later',
      creds: creds,
    );
    final raw = json['items'] is List ? json['items'] as List : const [];
    return raw.whereType<Map<String, dynamic>>().map(ReadLaterEntry.fromJson).toList();
  }

  Future<({bool ok, String message})> addReadLater(String url, {String? title}) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/automations/read-later',
      creds: creds,
      payload: {'url': url, if (title != null && title.isNotEmpty) 'title': title},
    );
    return (
      ok: json['ok'] == true,
      message: (json['message'] ?? 'Tersimpan ke Read Later.').toString(),
    );
  }

  Future<void> removeReadLater(String id) async {
    final (baseUrl, creds) = _requireOnline();
    await connectionManager.apiClient.signedDelete(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/automations/read-later?id=${Uri.encodeQueryComponent(id)}',
      creds: creds,
    );
  }

  Future<({bool ok, String engine, String message})> openWebSearch(
    String query, {
    String engine = 'google',
    String? browser,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/search',
      creds: creds,
      payload: {
        'engine': engine,
        'query': query,
        if (browser != null && browser.isNotEmpty) 'browser': browser,
      },
    );
    return (
      ok: json['ok'] == true,
      engine: (json['engine'] ?? engine).toString(),
      message: (json['message'] ?? 'Pencarian dibuka di PC.').toString(),
    );
  }

  /// Captures active monitor in RAM on PC, checks universal scan cache first, then falls back
  /// to Gemini Vision for normalized (x, y), and clicks the target UI element via Win32 SendInput.
  Future<({bool ok, bool found, bool fromCache, String message, String? label})> clickOnScreen(
    String target, {
    int displayIndex = 0,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/nara/click-on-screen',
      creds: creds,
      payload: {
        'target': target,
        'displayIndex': displayIndex,
      },
      timeout: const Duration(seconds: 32),
    );
    return (
      ok: json['ok'] == true,
      found: json['found'] == true,
      fromCache: json['fromCache'] == true,
      label: json['label']?.toString(),
      message: (json['message'] ?? 'Mencari elemen di layar...').toString(),
    );
  }

  /// Universal screen scan in RAM: maps clickable UI elements on the active window and caches them on PC.
  Future<({bool ok, String appName, String windowTitle, int elementCount, String message})> scanScreen({
    int displayIndex = 0,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/nara/scan-screen',
      creds: creds,
      payload: {'displayIndex': displayIndex},
      timeout: const Duration(seconds: 34),
    );
    return (
      ok: json['ok'] == true,
      appName: (json['appName'] ?? 'PC').toString(),
      windowTitle: (json['windowTitle'] ?? '').toString(),
      elementCount: (json['elementCount'] is int) ? json['elementCount'] as int : 0,
      message: (json['message'] ?? 'Scan selesai.').toString(),
    );
  }

  /// Returns the current foreground app name on PC (used for subtle scanning indicator).
  Future<String> getActiveAppName() async {
    try {
      final (baseUrl, creds) = _requireOnline();
      final json = await connectionManager.apiClient.signedGet(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/nara/active-app',
        creds: creds,
      );
      final name = (json['appName'] ?? '').toString().trim();
      return name.isNotEmpty ? name : 'layar';
    } catch (_) {
      return 'layar';
    }
  }

  /// Instant 0ms SendInput scroll using the PC's persisted scroll sensitivity (`app_prefs`).
  Future<({bool ok, int scrollStep})> sendScroll(
    String direction, {
    int multiplier = 1,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/input/scroll',
      creds: creds,
      payload: {
        'direction': direction,
        'multiplier': multiplier.clamp(1, 5),
      },
    );
    return (
      ok: json['ok'] == true,
      scrollStep: (json['scrollStep'] is int) ? json['scrollStep'] as int : 360,
    );
  }

  /// Adjusts & persists scroll sensitivity permanently in PC SQLite `app_prefs`.
  Future<({bool ok, int scrollStep, String message})> adjustScrollSensitivity(
    String action, {
    int? value,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/input/scroll-sensitivity',
      creds: creds,
      payload: {
        'action': action,
        if (value != null) 'value': value,
      },
    );
    final step = (json['scrollStep'] is int) ? json['scrollStep'] as int : 360;
    return (
      ok: json['ok'] == true,
      scrollStep: step,
      message: (json['message'] ?? 'Tersimpan: scroll $step').toString(),
    );
  }

  // --- Discord Local IPC / RPC Integration ---
  Future<DiscordStatusModel> getDiscordStatus() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/discord/status',
      creds: creds,
    );
    return DiscordStatusModel.fromJson(json);
  }

  Future<DiscordStatusModel> saveDiscordConfig({
    required String clientId,
    String? clientSecret,
    String? accessToken,
    String? redirectUri,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/discord/config',
      creds: creds,
      payload: {
        'clientId': clientId,
        if (clientSecret != null && clientSecret.isNotEmpty) 'clientSecret': clientSecret,
        if (accessToken != null && accessToken.isNotEmpty) 'accessToken': accessToken,
        if (redirectUri != null && redirectUri.isNotEmpty) 'redirectUri': redirectUri,
      },
    );
    return DiscordStatusModel.fromJson(json);
  }

  Future<DiscordStatusModel> authorizeDiscord() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/discord/authorize',
      creds: creds,
      payload: const {},
    );
    return DiscordStatusModel.fromJson(json);
  }

  Future<DiscordStatusModel> clearDiscordConfig() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedDelete(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/discord/config',
      creds: creds,
    );
    return DiscordStatusModel.fromJson(json);
  }

  Future<List<DiscordGuildModel>> listDiscordGuilds({String? query}) async {
    final (baseUrl, creds) = _requireOnline();
    final qParam = (query != null && query.trim().isNotEmpty)
        ? '?q=${Uri.encodeQueryComponent(query.trim())}'
        : '';
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/discord/guilds$qParam',
      creds: creds,
    );
    final raw = json['guilds'] is List ? json['guilds'] as List : const [];
    return raw.whereType<Map<String, dynamic>>().map(DiscordGuildModel.fromJson).toList();
  }

  Future<List<DiscordChannelModel>> listDiscordChannels(String guildId) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/discord/guilds/${Uri.encodeComponent(guildId)}/channels',
      creds: creds,
    );
    final raw = json['channels'] is List ? json['channels'] as List : const [];
    return raw.whereType<Map<String, dynamic>>().map(DiscordChannelModel.fromJson).toList();
  }

  Future<({bool ok, String message, String? channelName, String? guildName})> selectDiscordVoice({
    String? channelId,
    String? guildQuery,
    String? channelQuery,
    bool disconnect = false,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/discord/voice',
      creds: creds,
      payload: {
        if (channelId != null) 'channelId': channelId,
        if (guildQuery != null) 'guildQuery': guildQuery,
        if (channelQuery != null) 'channelQuery': channelQuery,
        'disconnect': disconnect,
      },
    );
    return (
      ok: json['ok'] == true,
      message: (json['message'] ?? 'Perintah Discord selesai.').toString(),
      channelName: json['channelName']?.toString(),
      guildName: json['guildName']?.toString(),
    );
  }

  Future<({bool ok, bool mute, bool deaf, String message})> getDiscordVoiceSettings() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/discord/voice-settings',
      creds: creds,
    );
    return (
      ok: json['ok'] == true,
      mute: json['mute'] == true,
      deaf: json['deaf'] == true,
      message: (json['message'] ?? '').toString(),
    );
  }

  Future<({bool ok, bool mute, bool deaf, String message})> setDiscordVoiceSettings({
    bool? mute,
    bool? deaf,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/discord/voice-settings',
      creds: creds,
      payload: {
        if (mute != null) 'mute': mute,
        if (deaf != null) 'deaf': deaf,
      },
    );
    return (
      ok: json['ok'] == true,
      mute: json['mute'] == true,
      deaf: json['deaf'] == true,
      message: (json['message'] ?? 'Voice settings diperbarui.').toString(),
    );
  }

  // --- Nara Voice & AI Assistant: Edge Neural TTS, Config, Usage & Multi-Step Intent Resolve ---
  Future<NaraConfigModel> getNaraConfig() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/nara/config',
      creds: creds,
    );
    return NaraConfigModel.fromJson(json);
  }

  Future<NaraConfigModel> updateNaraConfig({
    String? provider,
    String? geminiApiKey,
    String? groqApiKey,
    String? openRouterApiKey,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final payload = <String, dynamic>{};
    if (provider != null) payload['provider'] = provider;
    if (geminiApiKey != null) payload['geminiApiKey'] = geminiApiKey;
    if (groqApiKey != null) payload['groqApiKey'] = groqApiKey;
    if (openRouterApiKey != null) payload['openRouterApiKey'] = openRouterApiKey;
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/nara/config',
      creds: creds,
      payload: payload,
    );
    return NaraConfigModel.fromJson(json);
  }

  Future<List<NaraProviderUsageModel>> getNaraUsage() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/nara/usage',
      creds: creds,
    );
    final raw = json['providers'] is List ? json['providers'] as List : const [];
    return raw
        .whereType<Map<String, dynamic>>()
        .map(NaraProviderUsageModel.fromJson)
        .toList();
  }

  Future<void> stopAutoScroll() async {
    final (baseUrl, creds) = _requireOnline();
    await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/auto-scroll',
      creds: creds,
      payload: const {'direction': 'stop'},
    );
  }

  Future<({bool ok, String message})> reloadBrowserExtension() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/browser/reload-extension',
      creds: creds,
      payload: const {},
    );
    return (
      ok: json['ok'] == true,
      message: (json['message'] ?? json['error'] ?? 'Extension reloading...').toString(),
    );
  }

  Future<({bool ok, String provider, String model, String routingMode})> setNaraProvider(
    String provider,
  ) async {
    final norm = provider.trim().toLowerCase();
    final routingMode = norm == 'auto' ? 'smart_hybrid' : norm;
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/nara/config',
      creds: creds,
      payload: {
        'provider': norm,
        'preferredProvider': norm,
        'routingMode': routingMode,
      },
    );
    final activeModel = switch (norm) {
      'groq' => (json['groqModel'] ?? 'openai/gpt-oss-120b').toString(),
      'gemini' => (json['geminiModel'] ?? 'gemini-3.8-flash').toString(),
      'openrouter' => (json['openRouterModel'] ?? 'openrouter/free').toString(),
      _ => 'smart_hybrid',
    };
    return (
      ok: json['ok'] != false,
      provider: norm,
      model: activeModel,
      routingMode: (json['routingMode'] ?? routingMode).toString(),
    );
  }

  Future<({bool ok, String message})> undoLastAction({String locale = 'id_ID'}) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/nara/undo?locale=${Uri.encodeQueryComponent(locale)}',
      creds: creds,
      payload: const {},
    );
    return (
      ok: json['ok'] == true,
      message: (json['message'] ?? 'Aksi terakhir dibatalkan.').toString(),
    );
  }

  Future<({bool ok, String message})> getSystemStatus({String locale = 'id_ID'}) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/nara/system-status?locale=${Uri.encodeQueryComponent(locale)}',
      creds: creds,
    );
    return (
      ok: json['ok'] == true,
      message: (json['message'] ?? 'Status sistem PC tidak tersedia.').toString(),
    );
  }

  Future<Uint8List?> synthesizeNaraTts(String text, {String locale = 'id_ID'}) async {
    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;
    if (baseUrl == null || creds == null || !connectionManager.status.isOnline) return null;
    try {
      final bytes = await connectionManager.apiClient.signedPostForBytes(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/nara/tts',
        creds: creds,
        payload: {'text': text, 'locale': locale},
        timeout: const Duration(seconds: 9),
      );
      return bytes.isEmpty ? null : bytes;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>?> resolveNaraIntent(
    String transcript, {
    String locale = 'id_ID',
    List<Map<String, String>>? history,
  }) async {
    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;
    if (baseUrl == null || creds == null || !connectionManager.status.isOnline) return null;
    try {
      return await connectionManager.apiClient.signedPost(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/nara/resolve',
        creds: creds,
        payload: {
          'transcript': transcript,
          'locale': locale,
          if (history != null && history.isNotEmpty) 'history': history,
        },
        timeout: const Duration(seconds: 25),
      );
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>?> resolveNaraIntentViaOllama(
    String transcript, {
    String locale = 'id_ID',
    List<Map<String, String>>? history,
  }) {
    return resolveNaraIntent(transcript, locale: locale, history: history);
  }
}

class NaraConfigModel {
  final String provider;
  final bool geminiConfigured;
  final String? geminiKeyHint;
  final bool groqConfigured;
  final String? groqKeyHint;
  final bool openRouterConfigured;
  final String? openRouterKeyHint;
  final String ttsVoice;

  const NaraConfigModel({
    required this.provider,
    required this.geminiConfigured,
    this.geminiKeyHint,
    required this.groqConfigured,
    this.groqKeyHint,
    this.openRouterConfigured = false,
    this.openRouterKeyHint,
    required this.ttsVoice,
  });

  factory NaraConfigModel.fromJson(Map<String, dynamic> json) {
    return NaraConfigModel(
      provider: (json['provider'] ?? 'auto').toString(),
      geminiConfigured: json['geminiConfigured'] == true,
      geminiKeyHint: json['geminiKeyHint']?.toString(),
      groqConfigured: json['groqConfigured'] == true,
      groqKeyHint: json['groqKeyHint']?.toString(),
      openRouterConfigured: json['openRouterConfigured'] == true,
      openRouterKeyHint: json['openRouterKeyHint']?.toString(),
      ttsVoice: (json['ttsVoice'] ?? 'en-US-AvaMultilingualNeural').toString(),
    );
  }
}

class NaraProviderUsageModel {
  final String provider;
  final bool configured;
  final double usedPercent;
  final int tokensUsed;
  final int requestsUsed;
  final String limitLabel;
  final String remainingLabel;
  final String? resetAtUtc;
  final int? resetInSeconds;
  final String? detail;

  const NaraProviderUsageModel({
    required this.provider,
    required this.configured,
    required this.usedPercent,
    required this.tokensUsed,
    required this.requestsUsed,
    required this.limitLabel,
    required this.remainingLabel,
    this.resetAtUtc,
    this.resetInSeconds,
    this.detail,
  });

  factory NaraProviderUsageModel.fromJson(Map<String, dynamic> json) {
    final rawPct = json['usedPercent'];
    final pct = rawPct is num ? rawPct.toDouble().clamp(0.0, 100.0) : 0.0;
    final rawTokens = json['tokensUsed'];
    final rawReqs = json['requestsUsed'];
    final rawResetSec = json['resetInSeconds'];
    return NaraProviderUsageModel(
      provider: (json['provider'] ?? '').toString(),
      configured: json['configured'] == true,
      usedPercent: pct,
      tokensUsed: rawTokens is num ? rawTokens.toInt() : 0,
      requestsUsed: rawReqs is num ? rawReqs.toInt() : 0,
      limitLabel: (json['limitLabel'] ?? '').toString(),
      remainingLabel: (json['remainingLabel'] ?? '').toString(),
      resetAtUtc: json['resetAtUtc']?.toString(),
      resetInSeconds: rawResetSec is num ? rawResetSec.toInt() : null,
      detail: json['detail']?.toString(),
    );
  }
}

class DiscordStatusModel {
  final bool configured;
  final bool pipeAvailable;
  final bool connected;
  final bool authenticated;
  final bool hasAccessToken;
  final String? clientIdMasked;
  final String? currentVoiceChannelId;
  final String? currentVoiceChannelName;
  final String? lastError;

  const DiscordStatusModel({
    required this.configured,
    required this.pipeAvailable,
    required this.connected,
    required this.authenticated,
    required this.hasAccessToken,
    this.clientIdMasked,
    this.currentVoiceChannelId,
    this.currentVoiceChannelName,
    this.lastError,
  });

  factory DiscordStatusModel.fromJson(Map<String, dynamic> json) {
    return DiscordStatusModel(
      configured: json['configured'] == true,
      pipeAvailable: json['pipeAvailable'] == true,
      connected: json['connected'] == true,
      authenticated: json['authenticated'] == true,
      hasAccessToken: json['hasAccessToken'] == true,
      clientIdMasked: json['clientIdMasked']?.toString(),
      currentVoiceChannelId: json['currentVoiceChannelId']?.toString(),
      currentVoiceChannelName: json['currentVoiceChannelName']?.toString(),
      lastError: json['lastError']?.toString(),
    );
  }
}

class DiscordGuildModel {
  final String id;
  final String name;
  final String? iconUrl;

  const DiscordGuildModel({
    required this.id,
    required this.name,
    this.iconUrl,
  });

  factory DiscordGuildModel.fromJson(Map<String, dynamic> json) {
    return DiscordGuildModel(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      iconUrl: json['iconUrl']?.toString(),
    );
  }
}

class DiscordChannelModel {
  final String id;
  final String name;
  final int type;
  final bool isVoice;

  const DiscordChannelModel({
    required this.id,
    required this.name,
    required this.type,
    required this.isVoice,
  });

  factory DiscordChannelModel.fromJson(Map<String, dynamic> json) {
    return DiscordChannelModel(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      type: (json['type'] is int) ? json['type'] as int : 0,
      isVoice: json['isVoice'] == true,
    );
  }
}

class NaraMemoryItem {
  final String id;
  final String triggerPhrase;
  final String actionType;
  final String actionPayload;
  final String description;
  final int useCount;

  const NaraMemoryItem({
    required this.id,
    required this.triggerPhrase,
    required this.actionType,
    required this.actionPayload,
    this.description = '',
    this.useCount = 0,
  });

  factory NaraMemoryItem.fromJson(Map<String, dynamic> json) {
    return NaraMemoryItem(
      id: (json['id'] ?? '').toString(),
      triggerPhrase: (json['triggerPhrase'] ?? '').toString(),
      actionType: (json['actionType'] ?? 'instruction').toString(),
      actionPayload: (json['actionPayload'] ?? '').toString(),
      description: (json['description'] ?? '').toString(),
      useCount: json['useCount'] is int ? json['useCount'] as int : 0,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'triggerPhrase': triggerPhrase,
        'actionType': actionType,
        'actionPayload': actionPayload,
        'description': description,
      };
}

class NaraMemorySuggestion {
  final String signature;
  final String sampleText;
  final String actionType;
  final String actionPayload;
  final int count;

  const NaraMemorySuggestion({
    required this.signature,
    required this.sampleText,
    required this.actionType,
    required this.actionPayload,
    required this.count,
  });

  factory NaraMemorySuggestion.fromJson(Map<String, dynamic> json) {
    return NaraMemorySuggestion(
      signature: (json['signature'] ?? '').toString(),
      sampleText: (json['sampleText'] ?? '').toString(),
      actionType: (json['actionType'] ?? 'hotkey').toString(),
      actionPayload: (json['actionPayload'] ?? '').toString(),
      count: json['count'] is int ? json['count'] as int : 0,
    );
  }
}
