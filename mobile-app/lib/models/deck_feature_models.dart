class PowerTimerStatus {
  final bool hasActiveTimer;
  final String? action;
  final int remainingSeconds;

  const PowerTimerStatus({
    required this.hasActiveTimer,
    this.action,
    required this.remainingSeconds,
  });

  factory PowerTimerStatus.fromJson(Map<String, dynamic> json) {
    return PowerTimerStatus(
      hasActiveTimer: json['hasActiveTimer'] == true,
      action: json['action']?.toString(),
      remainingSeconds: (json['remainingSeconds'] is int)
          ? json['remainingSeconds'] as int
          : int.tryParse('${json['remainingSeconds']}') ?? 0,
    );
  }
}

class SleepTimerStatus {
  final bool active;
  final int remainingSeconds;
  final int totalSeconds;
  final int? targetUtcMs;

  const SleepTimerStatus({
    required this.active,
    required this.remainingSeconds,
    this.totalSeconds = 0,
    this.targetUtcMs,
  });

  static const SleepTimerStatus inactive = SleepTimerStatus(
    active: false,
    remainingSeconds: 0,
  );

  factory SleepTimerStatus.fromJson(Map<String, dynamic> json) {
    final rawTarget = json['targetUtcMs'];
    return SleepTimerStatus(
      active: json['active'] == true,
      remainingSeconds: (json['remainingSeconds'] is int)
          ? json['remainingSeconds'] as int
          : int.tryParse('${json['remainingSeconds']}') ?? 0,
      totalSeconds: (json['totalSeconds'] is int)
          ? json['totalSeconds'] as int
          : int.tryParse('${json['totalSeconds']}') ?? 0,
      targetUtcMs: rawTarget is int
          ? rawTarget
          : (rawTarget != null ? int.tryParse('$rawTarget') : null),
    );
  }

  SleepTimerStatus copyWith({
    bool? active,
    int? remainingSeconds,
    int? totalSeconds,
    int? targetUtcMs,
  }) {
    return SleepTimerStatus(
      active: active ?? this.active,
      remainingSeconds: remainingSeconds ?? this.remainingSeconds,
      totalSeconds: totalSeconds ?? this.totalSeconds,
      targetUtcMs: targetUtcMs ?? this.targetUtcMs,
    );
  }

  String get formattedRemaining {
    final secs = remainingSeconds < 0 ? 0 : remainingSeconds;
    final h = secs ~/ 3600;
    final m = (secs % 3600) ~/ 60;
    final s = secs % 60;
    if (h > 0) {
      return '${h}j ${m.toString().padLeft(2, '0')}m';
    }
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }
}

class AudioOutputDevice {
  final String id;
  final String name;
  final bool isDefault;

  const AudioOutputDevice({
    required this.id,
    required this.name,
    required this.isDefault,
  });

  factory AudioOutputDevice.fromJson(Map<String, dynamic> json) {
    return AudioOutputDevice(
      id: (json['id'] ?? '').toString(),
      name: (json['name'] ?? 'Output').toString(),
      isDefault: json['isDefault'] == true,
    );
  }
}

class AudioAppSession {
  final int pid;
  final String name;
  final int volumePercent;
  final bool muted;
  final bool isActive;

  const AudioAppSession({
    required this.pid,
    required this.name,
    required this.volumePercent,
    required this.muted,
    required this.isActive,
  });

  factory AudioAppSession.fromJson(Map<String, dynamic> json) {
    return AudioAppSession(
      pid: (json['pid'] is int) ? json['pid'] as int : int.tryParse('${json['pid']}') ?? 0,
      name: (json['name'] ?? 'App').toString(),
      volumePercent: (json['volumePercent'] is int)
          ? json['volumePercent'] as int
          : int.tryParse('${json['volumePercent']}') ?? 100,
      muted: json['muted'] == true,
      isActive: json['isActive'] == true,
    );
  }

  AudioAppSession copyWith({int? volumePercent, bool? muted}) {
    return AudioAppSession(
      pid: pid,
      name: name,
      volumePercent: volumePercent ?? this.volumePercent,
      muted: muted ?? this.muted,
      isActive: isActive,
    );
  }
}

class AudioMixerSnapshot {
  final int masterVolumePercent;
  final bool masterMuted;
  final bool hasMicrophone;
  final bool micMuted;
  final String? defaultOutputId;
  final List<AudioOutputDevice> outputDevices;
  final List<AudioAppSession> sessions;

  const AudioMixerSnapshot({
    required this.masterVolumePercent,
    required this.masterMuted,
    required this.hasMicrophone,
    required this.micMuted,
    this.defaultOutputId,
    required this.outputDevices,
    required this.sessions,
  });

  factory AudioMixerSnapshot.fromJson(Map<String, dynamic> json) {
    final outputsRaw = json['outputDevices'] is List ? json['outputDevices'] as List : const [];
    final sessionsRaw = json['sessions'] is List ? json['sessions'] as List : const [];

    return AudioMixerSnapshot(
      masterVolumePercent: (json['masterVolumePercent'] is int)
          ? json['masterVolumePercent'] as int
          : int.tryParse('${json['masterVolumePercent']}') ?? 50,
      masterMuted: json['masterMuted'] == true,
      hasMicrophone: json['hasMicrophone'] == true,
      micMuted: json['micMuted'] == true,
      defaultOutputId: json['defaultOutputId']?.toString(),
      outputDevices: outputsRaw
          .whereType<Map<String, dynamic>>()
          .map(AudioOutputDevice.fromJson)
          .toList(),
      sessions: sessionsRaw
          .whereType<Map<String, dynamic>>()
          .map(AudioAppSession.fromJson)
          .toList(),
    );
  }
}

class DeckShortcut {
  final String id;
  final String label;
  final String icon;
  final String actionType;
  final String payload;
  final int sortOrder;

  const DeckShortcut({
    required this.id,
    required this.label,
    required this.icon,
    required this.actionType,
    required this.payload,
    required this.sortOrder,
  });

  factory DeckShortcut.fromJson(Map<String, dynamic> json) {
    return DeckShortcut(
      id: (json['id'] ?? '').toString(),
      label: (json['label'] ?? '').toString(),
      icon: (json['icon'] ?? 'bolt').toString(),
      actionType: (json['actionType'] ?? 'hotkey').toString(),
      payload: (json['payload'] ?? '').toString(),
      sortOrder: (json['sortOrder'] is int)
          ? json['sortOrder'] as int
          : int.tryParse('${json['sortOrder']}') ?? 0,
    );
  }
}

class WindowItem {
  final int hwnd;
  final int pid;
  final String title;
  final String processName;
  final bool isMinimized;
  final bool isMaximized;
  final bool isProtected;
  final String? iconBase64;

  const WindowItem({
    required this.hwnd,
    required this.pid,
    required this.title,
    required this.processName,
    required this.isMinimized,
    required this.isMaximized,
    required this.isProtected,
    this.iconBase64,
  });

  factory WindowItem.fromJson(Map<String, dynamic> json) {
    return WindowItem(
      hwnd: (json['hwnd'] is int) ? json['hwnd'] as int : int.tryParse('${json['hwnd']}') ?? 0,
      pid: (json['pid'] is int) ? json['pid'] as int : int.tryParse('${json['pid']}') ?? 0,
      title: (json['title'] ?? '').toString(),
      processName: (json['processName'] ?? '').toString(),
      isMinimized: json['isMinimized'] == true,
      isMaximized: json['isMaximized'] == true,
      isProtected: json['isProtected'] == true,
      iconBase64: json['iconBase64']?.toString(),
    );
  }
}
