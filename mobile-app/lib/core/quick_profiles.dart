import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/deck_feature_models.dart';

/// Represents a 1-tap automation profile in Tab Deck (e.g. Mode Kerja, Gaming, Nonton).
/// Instantly switches Windows audio output, sets mic mute state, adjusts optional master volume,
/// and optionally fires a linked hotkey shortcut.
class DeckQuickProfile {
  final String id;
  final String name;
  final String subtitle;
  final String iconKey;
  final List<String> audioKeywords;
  final String? audioDeviceId;
  final String? audioDeviceName;
  final bool muteMic;
  final int? masterVolume;
  final String? hotkeyPayload;

  const DeckQuickProfile({
    required this.id,
    required this.name,
    required this.subtitle,
    required this.iconKey,
    required this.audioKeywords,
    this.audioDeviceId,
    this.audioDeviceName,
    required this.muteMic,
    this.masterVolume,
    this.hotkeyPayload,
  });

  DeckQuickProfile copyWith({
    String? name,
    String? subtitle,
    String? iconKey,
    List<String>? audioKeywords,
    String? audioDeviceId,
    bool clearAudioDevice = false,
    String? audioDeviceName,
    bool? muteMic,
    int? masterVolume,
    bool clearMasterVolume = false,
    String? hotkeyPayload,
    bool clearHotkey = false,
  }) {
    return DeckQuickProfile(
      id: id,
      name: name ?? this.name,
      subtitle: subtitle ?? this.subtitle,
      iconKey: iconKey ?? this.iconKey,
      audioKeywords: audioKeywords ?? this.audioKeywords,
      audioDeviceId: clearAudioDevice ? null : (audioDeviceId ?? this.audioDeviceId),
      audioDeviceName: clearAudioDevice ? null : (audioDeviceName ?? this.audioDeviceName),
      muteMic: muteMic ?? this.muteMic,
      masterVolume: clearMasterVolume ? null : (masterVolume ?? this.masterVolume),
      hotkeyPayload: clearHotkey ? null : (hotkeyPayload ?? this.hotkeyPayload),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'subtitle': subtitle,
        'iconKey': iconKey,
        'audioKeywords': audioKeywords,
        'audioDeviceId': audioDeviceId,
        'audioDeviceName': audioDeviceName,
        'muteMic': muteMic,
        'masterVolume': masterVolume,
        'hotkeyPayload': hotkeyPayload,
      };

  factory DeckQuickProfile.fromJson(Map<String, dynamic> json) {
    final rawKeywords = json['audioKeywords'];
    final keywords = rawKeywords is List
        ? rawKeywords
            .map((e) => e.toString().trim())
            .where((s) => s.isNotEmpty)
            .toList()
        : <String>[];
    final rawVol = json['masterVolume'];
    final vol = rawVol is int ? rawVol.clamp(0, 100) : null;
    final rawHotkey = json['hotkeyPayload']?.toString().trim();
    final rawDevId = json['audioDeviceId']?.toString().trim();
    final rawDevName = json['audioDeviceName']?.toString().trim();

    return DeckQuickProfile(
      id: (json['id'] ?? 'custom_${DateTime.now().millisecondsSinceEpoch}').toString(),
      name: (json['name'] ?? 'Profile').toString(),
      subtitle: (json['subtitle'] ?? '').toString(),
      iconKey: (json['iconKey'] ?? 'bolt').toString(),
      audioKeywords: keywords,
      audioDeviceId: (rawDevId != null && rawDevId.isNotEmpty) ? rawDevId : null,
      audioDeviceName: (rawDevName != null && rawDevName.isNotEmpty) ? rawDevName : null,
      muteMic: json['muteMic'] == true,
      masterVolume: vol,
      hotkeyPayload: (rawHotkey != null && rawHotkey.isNotEmpty) ? rawHotkey : null,
    );
  }

  DeckQuickProfile applyOverride(Map<String, dynamic> json) {
    final rawVol = json['masterVolume'];
    final vol = rawVol is int ? rawVol.clamp(0, 100) : null;
    final rawHotkey = json['hotkeyPayload']?.toString().trim();
    final rawDevId = json['audioDeviceId']?.toString().trim();
    final rawDevName = json['audioDeviceName']?.toString().trim();
    final rawName = json['name']?.toString().trim();
    final rawSub = json['subtitle']?.toString().trim();
    final rawIcon = json['iconKey']?.toString().trim();
    final rawKeywords = json['audioKeywords'];
    final keywords = rawKeywords is List
        ? rawKeywords.map((e) => e.toString().trim()).where((s) => s.isNotEmpty).toList()
        : null;

    return copyWith(
      name: (rawName != null && rawName.isNotEmpty) ? rawName : null,
      subtitle: (rawSub != null && rawSub.isNotEmpty) ? rawSub : null,
      iconKey: (rawIcon != null && rawIcon.isNotEmpty) ? rawIcon : null,
      audioKeywords: keywords,
      audioDeviceId: (rawDevId != null && rawDevId.isNotEmpty) ? rawDevId : null,
      audioDeviceName: (rawDevName != null && rawDevName.isNotEmpty) ? rawDevName : null,
      clearAudioDevice: rawDevId == null || rawDevId.isEmpty,
      muteMic: json['muteMic'] is bool ? json['muteMic'] as bool : muteMic,
      masterVolume: vol,
      clearMasterVolume: rawVol == null,
      hotkeyPayload: (rawHotkey != null && rawHotkey.isNotEmpty) ? rawHotkey : null,
      clearHotkey: rawHotkey == null || rawHotkey.isEmpty,
    );
  }

  /// Resolves the best target audio output device from the live Windows device list:
  /// 1) Exact saved [audioDeviceId] if connected,
  /// 2) Keyword match against [audioKeywords] (e.g. headset vs speaker).
  AudioOutputDevice? resolveAudioOutput(List<AudioOutputDevice> outputs) {
    if (outputs.isEmpty) return null;

    if (audioDeviceId != null && audioDeviceId!.isNotEmpty) {
      for (final out in outputs) {
        if (out.id == audioDeviceId) return out;
      }
    }

    for (final keyword in audioKeywords) {
      final kw = keyword.toLowerCase();
      for (final out in outputs) {
        if (out.name.toLowerCase().contains(kw)) {
          return out;
        }
      }
    }
    return null;
  }

  /// Splits a '+'-delimited hotkey string (e.g. "WIN+G", "MEDIA_PLAY_PAUSE") into key tokens.
  List<String> parseHotkeyTokens() {
    final raw = hotkeyPayload?.trim();
    if (raw == null || raw.isEmpty) return const [];
    return raw
        .split('+')
        .map((e) => e.trim().toUpperCase())
        .where((e) => e.isNotEmpty)
        .toList();
  }

  String autoSummarySubtitle() {
    final parts = <String>[];
    if (audioDeviceName != null && audioDeviceName!.isNotEmpty) {
      parts.add(audioDeviceName!.split('(').first.trim());
    } else if (audioKeywords.isNotEmpty) {
      final first = audioKeywords.first;
      parts.add(first.isNotEmpty
          ? '${first[0].toUpperCase()}${first.substring(1)}'
          : 'Auto');
    }
    if (masterVolume != null) {
      parts.add('Vol $masterVolume%');
    } else {
      parts.add(muteMic ? 'Mic Mute' : 'Mic On');
    }
    return parts.join(' · ');
  }
}

class QuickProfilesStore {
  static const _prefKeyV1 = 'coredeck_quick_profiles_v1';
  static const _prefListKeyV2 = 'coredeck_quick_profiles_list_v2';
  static const _prefVisibleKey = 'coredeck_quick_profiles_visible_v1';

  static const List<DeckQuickProfile> defaults = [
    DeckQuickProfile(
      id: 'work',
      name: 'Mode Kerja',
      subtitle: 'Headset · Mic On',
      iconKey: 'work',
      audioKeywords: ['headset', 'headphone', 'earphone', 'buds', 'hands-free', 'usb audio'],
      muteMic: false,
      masterVolume: 65,
      hotkeyPayload: null,
    ),
    DeckQuickProfile(
      id: 'gaming',
      name: 'Gaming',
      subtitle: 'Headset · Vol 85%',
      iconKey: 'gaming',
      audioKeywords: ['headset', 'headphone', 'gaming', 'usb', 'earphone'],
      muteMic: false,
      masterVolume: 85,
      hotkeyPayload: 'WIN+G',
    ),
    DeckQuickProfile(
      id: 'watch',
      name: 'Nonton',
      subtitle: 'Speaker · Mic Mute',
      iconKey: 'watch',
      audioKeywords: ['speaker', 'realtek', 'hdmi', 'display', 'monitor'],
      muteMic: true,
      masterVolume: 75,
      hotkeyPayload: null,
    ),
  ];

  static Future<bool> isQuickProfilesVisible() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_prefVisibleKey) ?? true;
  }

  static Future<void> setQuickProfilesVisible(bool visible) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefVisibleKey, visible);
  }

  static Future<List<DeckQuickProfile>> loadProfiles() async {
    final prefs = await SharedPreferences.getInstance();

    final rawList = prefs.getString(_prefListKeyV2);
    if (rawList != null && rawList.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawList);
        if (decoded is List && decoded.isNotEmpty) {
          return decoded
              .whereType<Map<String, dynamic>>()
              .map(DeckQuickProfile.fromJson)
              .toList();
        }
      } catch (_) {}
    }

    final rawLegacy = prefs.getString(_prefKeyV1);
    if (rawLegacy == null || rawLegacy.isEmpty) {
      return List<DeckQuickProfile>.from(defaults);
    }

    try {
      final decoded = jsonDecode(rawLegacy);
      if (decoded is! Map<String, dynamic>) {
        return List<DeckQuickProfile>.from(defaults);
      }
      return defaults.map((def) {
        final ov = decoded[def.id];
        if (ov is Map<String, dynamic>) {
          return def.applyOverride(ov);
        }
        return def;
      }).toList();
    } catch (_) {
      return List<DeckQuickProfile>.from(defaults);
    }
  }

  static Future<void> saveProfiles(List<DeckQuickProfile> profiles) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefListKeyV2,
      jsonEncode(profiles.map((p) => p.toJson()).toList()),
    );
  }

  static Future<List<DeckQuickProfile>> resetToDefaults() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_prefListKeyV2);
    await prefs.remove(_prefKeyV1);
    return List<DeckQuickProfile>.from(defaults);
  }
}
