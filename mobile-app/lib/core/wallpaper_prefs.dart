import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class WallpaperConfig {
  final String? imagePath;
  final double scrimOpacity; // 0.0 to 0.75, default 0.25
  final bool enabled;
  final int revision;

  const WallpaperConfig({
    this.imagePath,
    this.scrimOpacity = 0.25,
    this.enabled = false,
    this.revision = 0,
  });

  bool get hasActiveWallpaper =>
      enabled && imagePath != null && imagePath!.isNotEmpty;

  WallpaperConfig copyWith({
    String? imagePath,
    bool clearImagePath = false,
    double? scrimOpacity,
    bool? enabled,
    int? revision,
  }) {
    return WallpaperConfig(
      imagePath: clearImagePath ? null : (imagePath ?? this.imagePath),
      scrimOpacity: scrimOpacity ?? this.scrimOpacity,
      enabled: enabled ?? this.enabled,
      revision: revision ?? this.revision,
    );
  }
}

class WallpaperPrefs {
  static const _prefPathKey = 'coredeck_wallpaper_path_v1';
  static const _prefScrimKey = 'coredeck_wallpaper_scrim_v1';
  static const _prefEnabledKey = 'coredeck_wallpaper_enabled_v1';

  static final ValueNotifier<WallpaperConfig> notifier =
      ValueNotifier(const WallpaperConfig());

  static Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedPath = prefs.getString(_prefPathKey);
      final savedScrim =
          (prefs.getDouble(_prefScrimKey) ?? 0.25).clamp(0.0, 0.75);
      final savedEnabled = prefs.getBool(_prefEnabledKey) ?? false;

      final fileExists = savedPath != null &&
          savedPath.isNotEmpty &&
          await File(savedPath).exists();

      notifier.value = WallpaperConfig(
        imagePath: fileExists ? savedPath : null,
        scrimOpacity: savedScrim,
        enabled: savedEnabled && fileExists,
        revision: notifier.value.revision + 1,
      );
    } catch (_) {
      notifier.value = const WallpaperConfig();
    }
  }

  static Future<void> setWallpaper(
    String filePath, {
    double? scrimOpacity,
  }) async {
    final nextScrim = (scrimOpacity ?? notifier.value.scrimOpacity)
        .clamp(0.0, 0.75);

    // Evict cached image bytes so replacing the same target path refreshes immediately.
    try {
      await FileImage(File(filePath)).evict();
    } catch (_) {}

    final next = WallpaperConfig(
      imagePath: filePath,
      scrimOpacity: nextScrim,
      enabled: true,
      revision: notifier.value.revision + 1,
    );
    notifier.value = next;

    final prefs = await SharedPreferences.getInstance();
    await Future.wait([
      prefs.setString(_prefPathKey, filePath),
      prefs.setDouble(_prefScrimKey, nextScrim),
      prefs.setBool(_prefEnabledKey, true),
    ]);
  }

  static Future<void> setScrimOpacity(double opacity) async {
    final clamped = opacity.clamp(0.0, 0.75);
    notifier.value = notifier.value.copyWith(scrimOpacity: clamped);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefScrimKey, clamped);
  }

  static Future<void> clear() async {
    final oldPath = notifier.value.imagePath;
    if (oldPath != null && oldPath.isNotEmpty) {
      try {
        await FileImage(File(oldPath)).evict();
      } catch (_) {}
      try {
        final file = File(oldPath);
        if (await file.exists()) {
          await file.delete();
        }
      } catch (_) {}
    }

    notifier.value = WallpaperConfig(
      imagePath: null,
      scrimOpacity: notifier.value.scrimOpacity,
      enabled: false,
      revision: notifier.value.revision + 1,
    );

    final prefs = await SharedPreferences.getInstance();
    await Future.wait([
      prefs.remove(_prefPathKey),
      prefs.setBool(_prefEnabledKey, false),
    ]);
  }
}
