import '../models/deck_models.dart';
import 'connection_manager.dart';

class RefrytTrack {
  final String videoId;
  final String title;
  final String artist;
  final String? album;
  final int durationSec;
  final String? thumbnailUrl;
  final int? playedAtUnix;
  final int? listenedSec;

  const RefrytTrack({
    required this.videoId,
    required this.title,
    required this.artist,
    this.album,
    required this.durationSec,
    this.thumbnailUrl,
    this.playedAtUnix,
    this.listenedSec,
  });

  factory RefrytTrack.fromJson(Map<String, dynamic> j) => RefrytTrack(
        videoId: (j['videoId'] ?? '').toString(),
        title: (j['title'] ?? '').toString(),
        artist: (j['artist'] ?? 'Unknown Artist').toString(),
        album: j['album']?.toString(),
        durationSec: (j['durationSec'] is num) ? (j['durationSec'] as num).toInt() : 0,
        thumbnailUrl: j['thumbnailUrl']?.toString(),
        playedAtUnix: (j['playedAtUnix'] is num) ? (j['playedAtUnix'] as num).toInt() : null,
        listenedSec: (j['listenedSec'] is num) ? (j['listenedSec'] as num).toInt() : null,
      );
}

class RefrytSnapshot {
  final bool installed;
  final int currentIndex;
  final double positionSec;
  final int volumePercent;
  final bool muted;
  final bool shuffle;
  final String repeat;
  final RefrytTrack? nowPlaying;
  final List<RefrytTrack> queue;
  final List<RefrytTrack> liked;
  final bool isRunning;
  final bool isPlaying;
  final String playbackStatus;
  final double durationSec;
  final int positionUpdatedAtMs;
  final int receivedAtMs;
  final bool smtcConnected;
  final bool canSeek;
  final bool perAppVolumeAvailable;
  final int? processId;
  final List<RefrytTrack> recent;
  final int totalQueueCount;
  final int totalLikedCount;
  final int totalRecentCount;

  const RefrytSnapshot({
    required this.installed,
    required this.currentIndex,
    required this.positionSec,
    required this.volumePercent,
    required this.muted,
    required this.shuffle,
    required this.repeat,
    this.nowPlaying,
    required this.queue,
    required this.liked,
    this.isRunning = false,
    this.isPlaying = false,
    this.playbackStatus = 'stopped',
    this.durationSec = 0,
    this.positionUpdatedAtMs = 0,
    this.receivedAtMs = 0,
    this.smtcConnected = false,
    this.canSeek = false,
    this.perAppVolumeAvailable = false,
    this.processId,
    this.recent = const [],
    this.totalQueueCount = 0,
    this.totalLikedCount = 0,
    this.totalRecentCount = 0,
  });

  double get resolvedDurationSec {
    if (durationSec > 0) return durationSec;
    final npDur = nowPlaying?.durationSec ?? 0;
    return npDur > 0 ? npDur.toDouble() : 0.0;
  }

  double effectivePositionSec(DateTime now) {
    final base = positionSec < 0 ? 0.0 : positionSec;
    final dur = resolvedDurationSec;
    if (!isRunning || !isPlaying) {
      return dur > 0 ? base.clamp(0.0, dur) : base;
    }
    final anchorMs = receivedAtMs > 0 ? receivedAtMs : positionUpdatedAtMs;
    if (anchorMs <= 0) {
      return dur > 0 ? base.clamp(0.0, dur) : base;
    }
    final elapsedSec = (now.millisecondsSinceEpoch - anchorMs) / 1000.0;
    final pos = (elapsedSec > 0 && elapsedSec < 86400) ? base + elapsedSec : base;
    return dur > 0 ? pos.clamp(0.0, dur) : pos;
  }

  factory RefrytSnapshot.fromJson(Map<String, dynamic> j, {int? receivedAtMs}) {
    final parsedQueue = (j['queue'] is List ? j['queue'] as List : const [])
        .whereType<Map<String, dynamic>>()
        .map(RefrytTrack.fromJson)
        .toList();
    final parsedLiked = (j['liked'] is List ? j['liked'] as List : const [])
        .whereType<Map<String, dynamic>>()
        .map(RefrytTrack.fromJson)
        .toList();
    final parsedRecent = (j['recent'] is List ? j['recent'] as List : const [])
        .whereType<Map<String, dynamic>>()
        .map(RefrytTrack.fromJson)
        .toList();
    final nowMs = receivedAtMs ?? DateTime.now().millisecondsSinceEpoch;
    return RefrytSnapshot(
      installed: j['installed'] == true,
      currentIndex: (j['currentIndex'] is num) ? (j['currentIndex'] as num).toInt() : -1,
      positionSec: (j['positionSec'] is num) ? (j['positionSec'] as num).toDouble() : 0,
      volumePercent: (j['volumePercent'] is num) ? (j['volumePercent'] as num).toInt() : 50,
      muted: j['muted'] == true,
      shuffle: j['shuffle'] == true,
      repeat: (j['repeat'] ?? 'off').toString(),
      nowPlaying: j['nowPlaying'] is Map<String, dynamic>
          ? RefrytTrack.fromJson(j['nowPlaying'] as Map<String, dynamic>)
          : null,
      queue: parsedQueue,
      liked: parsedLiked,
      isRunning: j['isRunning'] == true,
      isPlaying: j['isPlaying'] == true,
      playbackStatus: (j['playbackStatus'] ?? (j['isPlaying'] == true ? 'playing' : 'stopped')).toString(),
      durationSec: (j['durationSec'] is num) ? (j['durationSec'] as num).toDouble() : 0,
      positionUpdatedAtMs: (j['positionUpdatedAtMs'] is num) ? (j['positionUpdatedAtMs'] as num).toInt() : 0,
      receivedAtMs: nowMs,
      smtcConnected: j['smtcConnected'] == true,
      canSeek: j['canSeek'] == true,
      perAppVolumeAvailable: j['perAppVolumeAvailable'] == true,
      processId: (j['processId'] is num) ? (j['processId'] as num).toInt() : null,
      recent: parsedRecent,
      totalQueueCount: (j['totalQueueCount'] is num) ? (j['totalQueueCount'] as num).toInt() : parsedQueue.length,
      totalLikedCount: (j['totalLikedCount'] is num) ? (j['totalLikedCount'] as num).toInt() : parsedLiked.length,
      totalRecentCount: (j['totalRecentCount'] is num) ? (j['totalRecentCount'] as num).toInt() : parsedRecent.length,
    );
  }
}

class TaskProcessItem {
  final int pid;
  final String name;
  final String windowTitle;
  final double memoryMb;
  final bool notResponding;
  final bool isProtected;

  const TaskProcessItem({
    required this.pid,
    required this.name,
    required this.windowTitle,
    required this.memoryMb,
    required this.notResponding,
    required this.isProtected,
  });

  factory TaskProcessItem.fromJson(Map<String, dynamic> j) => TaskProcessItem(
        pid: (j['pid'] is num) ? (j['pid'] as num).toInt() : 0,
        name: (j['name'] ?? '').toString(),
        windowTitle: (j['windowTitle'] ?? '').toString(),
        memoryMb: (j['memoryMb'] is num) ? (j['memoryMb'] as num).toDouble() : 0,
        notResponding: j['notResponding'] == true,
        isProtected: j['isProtected'] == true,
      );
}

class ObsStatusModel {
  final bool obsInstalled;
  final bool obsRunning;
  final bool webcamStreaming;
  final String? localViewerUrl;
  final String? localMjpegUrl;
  final bool obsWebSocketReachable;
  final bool isStreaming;
  final bool virtualCamActive;

  const ObsStatusModel({
    required this.obsInstalled,
    required this.obsRunning,
    required this.webcamStreaming,
    this.localViewerUrl,
    this.localMjpegUrl,
    required this.obsWebSocketReachable,
    required this.isStreaming,
    required this.virtualCamActive,
  });

  factory ObsStatusModel.fromJson(Map<String, dynamic> j) => ObsStatusModel(
        obsInstalled: j['obsInstalled'] == true,
        obsRunning: j['obsRunning'] == true,
        webcamStreaming: j['webcamStreaming'] == true,
        localViewerUrl: j['localViewerUrl']?.toString(),
        localMjpegUrl: j['localMjpegUrl']?.toString(),
        obsWebSocketReachable: j['obsWebSocketReachable'] == true,
        isStreaming: j['isStreaming'] == true,
        virtualCamActive: j['virtualCamActive'] == true,
      );
}

class BrowserTabItem {
  final int id;
  final String title;
  final String url;
  final bool active;
  final bool audible;

  const BrowserTabItem({
    required this.id,
    required this.title,
    required this.url,
    required this.active,
    required this.audible,
  });

  factory BrowserTabItem.fromJson(Map<String, dynamic> j) => BrowserTabItem(
        id: (j['id'] is num) ? (j['id'] as num).toInt() : 0,
        title: (j['title'] ?? '(Tanpa judul)').toString(),
        url: (j['url'] ?? '').toString(),
        active: j['active'] == true,
        audible: j['audible'] == true,
      );
}

class WhatsAppMessageItem {
  final bool outgoing;
  final String sender;
  final String time;
  final String text;

  const WhatsAppMessageItem({
    required this.outgoing,
    required this.sender,
    required this.time,
    required this.text,
  });

  factory WhatsAppMessageItem.fromJson(Map<String, dynamic> j) => WhatsAppMessageItem(
        outgoing: j['outgoing'] == true,
        sender: (j['sender'] ?? '').toString(),
        time: (j['time'] ?? '').toString(),
        text: (j['text'] ?? '').toString(),
      );
}

class PhoneMicDeviceModel {
  final int deviceNumber;
  final String name;
  final bool isVirtualCable;

  const PhoneMicDeviceModel({
    required this.deviceNumber,
    required this.name,
    required this.isVirtualCable,
  });

  factory PhoneMicDeviceModel.fromJson(Map<String, dynamic> j) => PhoneMicDeviceModel(
        deviceNumber: (j['deviceNumber'] is num) ? (j['deviceNumber'] as num).toInt() : -1,
        name: (j['name'] ?? '').toString(),
        isVirtualCable: j['isVirtualCable'] == true,
      );
}

class PhoneMicStatusModel {
  final bool streaming;
  final int selectedDeviceNumber;
  final String selectedDeviceName;
  final bool vbCableDetected;
  final List<PhoneMicDeviceModel> outputDevices;

  const PhoneMicStatusModel({
    required this.streaming,
    required this.selectedDeviceNumber,
    required this.selectedDeviceName,
    required this.vbCableDetected,
    required this.outputDevices,
  });

  factory PhoneMicStatusModel.fromJson(Map<String, dynamic> j) => PhoneMicStatusModel(
        streaming: j['streaming'] == true,
        selectedDeviceNumber:
            (j['selectedDeviceNumber'] is num) ? (j['selectedDeviceNumber'] as num).toInt() : -1,
        selectedDeviceName: (j['selectedDeviceName'] ?? 'Default').toString(),
        vbCableDetected: j['vbCableDetected'] == true,
        outputDevices: (j['outputDevices'] is List ? j['outputDevices'] as List : const [])
            .whereType<Map<String, dynamic>>()
            .map(PhoneMicDeviceModel.fromJson)
            .toList(),
      );
}

class AppsService {
  final ConnectionManager connectionManager;

  AppsService(this.connectionManager);

  (String, PairedHostCredentials) _requireOnline() {
    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;
    if (baseUrl == null || creds == null || !connectionManager.status.isOnline) {
      throw StateError('PC tidak sedang online.');
    }
    return (baseUrl, creds);
  }

  // --- Refryt ---
  Future<RefrytSnapshot> getRefrytSnapshot() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/refryt',
      creds: creds,
    );
    return RefrytSnapshot.fromJson(json);
  }

  Future<String> refrytJumpQueue(int index) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/refryt/jump',
      creds: creds,
      payload: {'index': index},
    );
    return (json['message'] ?? 'Berpindah lagu...').toString();
  }

  Future<({bool ok, String message})> refrytControl(
    String action, {
    bool? shuffle,
    String? repeat,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/refryt/control',
      creds: creds,
      payload: {
        'action': action,
        if (shuffle != null) 'shuffle': shuffle,
        if (repeat != null) 'repeat': repeat,
      },
    );
    return (
      ok: json['ok'] == true,
      message: (json['message'] ?? '').toString(),
    );
  }

  Future<({bool ok, String message, double? positionSec, bool fallbackUsed})> refrytSeek({
    double? positionSec,
    double? deltaSec,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/refryt/seek',
      creds: creds,
      payload: {
        if (positionSec != null) 'positionSec': positionSec,
        if (deltaSec != null) 'deltaSec': deltaSec,
      },
    );
    return (
      ok: json['ok'] == true,
      message: (json['message'] ?? '').toString(),
      positionSec: (json['positionSec'] is num) ? (json['positionSec'] as num).toDouble() : null,
      fallbackUsed: json['fallbackUsed'] == true,
    );
  }

  Future<({bool ok, String message, int? volumePercent, bool? muted})> refrytSetVolume({
    int? volumePercent,
    bool? mute,
    bool toggleMute = false,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/refryt/volume',
      creds: creds,
      payload: {
        if (volumePercent != null) 'volumePercent': volumePercent,
        if (mute != null) 'mute': mute,
        if (toggleMute) 'toggleMute': true,
      },
    );
    return (
      ok: json['ok'] == true,
      message: (json['message'] ?? '').toString(),
      volumePercent: (json['volumePercent'] is num) ? (json['volumePercent'] as num).toInt() : null,
      muted: json['muted'] is bool ? json['muted'] as bool : null,
    );
  }

  Future<({bool ok, String message})> refrytPlayTrack({
    String? videoId,
    String? title,
    String? artist,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/refryt/play-track',
      creds: creds,
      payload: {
        if (videoId != null && videoId.isNotEmpty) 'videoId': videoId,
        if (title != null && title.isNotEmpty) 'title': title,
        if (artist != null && artist.isNotEmpty) 'artist': artist,
      },
      timeout: const Duration(seconds: 15),
    );
    return (
      ok: json['ok'] == true,
      message: (json['message'] ?? 'Memutar lagu...').toString(),
    );
  }

  Future<({bool ok, String message, bool isRunning})> refrytLaunch() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/refryt/launch',
      creds: creds,
      payload: const {},
      timeout: const Duration(seconds: 12),
    );
    return (
      ok: json['ok'] == true,
      message: (json['message'] ?? 'Refryt dibuka.').toString(),
      isRunning: json['isRunning'] == true,
    );
  }

  Future<({bool ok, String message, bool isRunning})> refrytClose() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/refryt/close',
      creds: creds,
      payload: const {},
      timeout: const Duration(seconds: 12),
    );
    return (
      ok: json['ok'] == true,
      message: (json['message'] ?? 'Refryt ditutup.').toString(),
      isRunning: json['isRunning'] == true,
    );
  }

  // --- Task Manager ---
  Future<List<TaskProcessItem>> listTasks({String? query}) async {
    final (baseUrl, creds) = _requireOnline();
    final q = (query != null && query.trim().isNotEmpty)
        ? '?q=${Uri.encodeQueryComponent(query.trim())}'
        : '';
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/tasks$q',
      creds: creds,
    );
    final raw = json['processes'] is List ? json['processes'] as List : const [];
    return raw.whereType<Map<String, dynamic>>().map(TaskProcessItem.fromJson).toList();
  }

  Future<({bool ok, String message})> forceCloseTask(int pid) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/tasks/kill',
      creds: creds,
      payload: {'pid': pid},
    );
    return (
      ok: json['ok'] == true,
      message: (json['message'] ?? 'Perintah dikirim.').toString(),
    );
  }

  // --- OBS ---
  Future<ObsStatusModel> getObsStatus() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/obs/status',
      creds: creds,
    );
    return ObsStatusModel.fromJson(json);
  }

  Future<({bool ok, String message})> sendObsAction(String action) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/obs/action',
      creds: creds,
      payload: {'action': action},
    );
    return (
      ok: json['ok'] == true,
      message: (json['message'] ?? 'Perintah OBS dikirim.').toString(),
    );
  }

  // --- Browser Extension & WhatsApp Web ---
  Future<({bool connected, String browserName, String tokenHint})> getBrowserStatus() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/browser/status',
      creds: creds,
    );
    return (
      connected: json['connected'] == true,
      browserName: (json['browserName'] ?? 'Helium / Browser').toString(),
      tokenHint: (json['tokenHint'] ?? '').toString(),
    );
  }

  Future<String> getBrowserExtensionToken() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/browser/token',
      creds: creds,
    );
    return (json['token'] ?? '').toString();
  }

  Future<({bool ok, bool connected, List<BrowserTabItem> tabs, String? error})> listBrowserTabs() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/browser/tabs',
      creds: creds,
    );
    final raw = json['tabs'] is List ? json['tabs'] as List : const [];
    return (
      ok: json['ok'] == true,
      connected: json['connected'] == true,
      tabs: raw.whereType<Map<String, dynamic>>().map(BrowserTabItem.fromJson).toList(),
      error: json['error']?.toString(),
    );
  }

  Future<({bool ok, String message})> sendBrowserCommand(
    String command, {
    Map<String, dynamic>? payload,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/browser/command',
      creds: creds,
      payload: {
        'command': command,
        if (payload != null) 'payload': payload,
      },
    );
    final data = json['data'] is Map<String, dynamic> ? json['data'] as Map<String, dynamic> : null;
    return (
      ok: json['ok'] == true,
      message: (data?['message'] ?? json['error'] ?? 'Selesai').toString(),
    );
  }

  Future<({bool ok, String title, String summary, String? error})> summarizeActivePage({int? tabId}) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/browser/summarize',
      creds: creds,
      payload: {if (tabId != null) 'tabId': tabId},
      timeout: const Duration(seconds: 30),
    );
    return (
      ok: json['ok'] == true,
      title: (json['title'] ?? '').toString(),
      summary: (json['summary'] ?? '').toString(),
      error: json['error']?.toString(),
    );
  }

  Future<({bool ok, String? chatName, List<WhatsAppMessageItem> messages, String? error})>
      readWhatsAppMessages() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/browser/whatsapp/messages',
      creds: creds,
    );
    final raw = json['messages'] is List ? json['messages'] as List : const [];
    return (
      ok: json['ok'] == true,
      chatName: json['chatName']?.toString(),
      messages: raw.whereType<Map<String, dynamic>>().map(WhatsAppMessageItem.fromJson).toList(),
      error: json['error']?.toString(),
    );
  }

  Future<({bool ok, String? error})> sendWhatsAppReplyConfirmed(String text) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/apps/browser/whatsapp/send',
      creds: creds,
      payload: {'text': text, 'confirmed': true},
    );
    return (ok: json['ok'] == true, error: json['error']?.toString());
  }

  // --- Phone-as-Mic ---
  Future<PhoneMicStatusModel> getPhoneMicStatus() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/media/mic/status',
      creds: creds,
    );
    return PhoneMicStatusModel.fromJson(json);
  }

  Future<PhoneMicStatusModel> selectPhoneMicDevice(int deviceNumber) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/media/mic/device',
      creds: creds,
      payload: {'deviceNumber': deviceNumber},
    );
    return PhoneMicStatusModel.fromJson(json);
  }
}
