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
      iconKey: iconKey,
      audioKeywords: audioKeywords,
      audioDeviceId: clearAudioDevice ? null : (audioDeviceId ?? this.audioDeviceId),
      audioDeviceName: clearAudioDevice ? null : (audioDeviceName ?? this.audioDeviceName),
      muteMic: muteMic ?? this.muteMic,
      masterVolume: clearMasterVolume ? null : (masterVolume ?? this.masterVolume),
      hotkeyPayload: clearHotkey ? null : (hotkeyPayload ?? this.hotkeyPayload),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'audioDeviceId': audioDeviceId,
        'audioDeviceName': audioDeviceName,
        'muteMic': muteMic,
        'masterVolume': masterVolume,
        'hotkeyPayload': hotkeyPayload,
      };

  DeckQuickProfile applyOverride(Map<String, dynamic> json) {
    final rawVol = json['masterVolume'];
    final vol = rawVol is int ? rawVol.clamp(0, 100) : null;
    final rawHotkey = json['hotkeyPayload']?.toString().trim();
    final rawDevId = json['audioDeviceId']?.toString().trim();
    final rawDevName = json['audioDeviceName']?.toString().trim();

    return copyWith(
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
}

class QuickProfilesStore {
  static const _prefKey = 'coredeck_quick_profiles_v1';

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

  static Future<List<DeckQuickProfile>> loadProfiles() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefKey);
    if (raw == null || raw.isEmpty) return List<DeckQuickProfile>.from(defaults);

    try {
      final decoded = jsonDecode(raw);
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
    final map = <String, dynamic>{
      for (final p in profiles) p.id: p.toJson(),
    };
    await prefs.setString(_prefKey, jsonEncode(map));
  }
}
