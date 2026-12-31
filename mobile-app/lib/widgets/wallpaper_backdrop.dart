import 'dart:io';

import 'package:flutter/material.dart';

import '../core/ui_style_prefs.dart';
import '../core/wallpaper_prefs.dart';
import '../theme/coredeck_theme.dart';
import 'glass_surface.dart';

/// Full-bleed crisp HD custom wallpaper (NEVER blurred) or ambient Glass/Classic backdrop.
/// Wrapped in [RepaintBoundary] so the static wallpaper texture uploads once and
/// costs 0% during scrolling for locked 120fps performance.
class WallpaperBackdrop extends StatelessWidget {
  final AppThemePreset preset;

  const WallpaperBackdrop({
    super.key,
    required this.preset,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return ValueListenableBuilder<WallpaperConfig>(
      valueListenable: WallpaperPrefs.notifier,
      builder: (context, config, _) {
        if (config.hasActiveWallpaper) {
          final scrimBase = isDark ? Colors.black : const Color(0xFFF4F7FB);
          return RepaintBoundary(
            child: Stack(
              fit: StackFit.expand,
              children: [
                ColoredBox(color: theme.scaffoldBackgroundColor),
                Image.file(
                  File(config.imagePath!),
                  key: ValueKey('${config.imagePath}_${config.revision}'),
                  fit: BoxFit.cover,
                  filterQuality: FilterQuality.high,
                  gaplessPlayback: true,
                  errorBuilder: (_, __, ___) =>
                      CoreDeckAmbientBackdrop(preset: preset),
                ),
                if (config.scrimOpacity > 0.001)
                  ColoredBox(
                    color: scrimBase.withValues(alpha: config.scrimOpacity),
                  ),
              ],
            ),
          );
        }

        if (UiStyleController.instance.isMatte || UiStyleController.instance.isGlass) {
          return CoreDeckAmbientBackdrop(preset: preset);
        }

        return ColoredBox(color: theme.scaffoldBackgroundColor);
      },
    );
  }
}
