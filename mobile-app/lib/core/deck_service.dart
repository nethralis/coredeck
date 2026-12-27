import '../models/deck_feature_models.dart';
import '../models/deck_models.dart';
import 'api_client.dart';
import 'connection_manager.dart';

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

  // --- Audio Mixer & Output Switcher ---
  Future<AudioMixerSnapshot> getAudioSnapshot() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/deck/audio',
      creds: creds,
    );
    return AudioMixerSnapshot.fromJson(json);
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

  void sendKeyboardText(String text) {
    if (text.isEmpty) return;
    connectionManager.sendWsEvent({'type': 'keyboard_text', 'text': text});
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
}
