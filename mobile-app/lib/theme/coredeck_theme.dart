import 'package:flutter/material.dart';

import '../core/ui_style_prefs.dart';

enum AppThemePreset {
  dark,
  light,
  monochrome,
  slate,
  galaxy,
}

class AppThemeMeta {
  final AppThemePreset preset;
  final String name;
  final String subtitle;
  final Brightness brightness;
  final Color bg;
  final Color surface;
  final Color surfaceElevated;
  final Color border;
  final Color primary;
  final Color onPrimary;
  final Color secondary;
  final Color tertiary;
  final Color onSurface;

  const AppThemeMeta({
    required this.preset,
    required this.name,
    required this.subtitle,
    required this.brightness,
    required this.bg,
    required this.surface,
    required this.surfaceElevated,
    required this.border,
    required this.primary,
    required this.onPrimary,
    required this.secondary,
    required this.tertiary,
    required this.onSurface,
  });

  bool get isDark => brightness == Brightness.dark;
}

class CoreDeckTheme {
  // CoreDeck Dark
  static const darkBg = Color(0xFF0A0B0E);
  static const darkSurface = Color(0xFF14161B);
  static const darkSurfaceElevated = Color(0xFF1C1F26);
  static const darkBorder = Color(0xFF23262F);
  static const darkAccent = Color(0xFF10B981);
  static const darkMuted = Color(0xFF94A3B8);

  // Clean Light
  static const lightBg = Color(0xFFF5F6F8);
  static const lightSurface = Color(0xFFFFFFFF);
  static const lightSurfaceElevated = Color(0xFFECEFF4);
  static const lightBorder = Color(0xFFE5E7EB);
  static const lightAccent = Color(0xFF1D8FE1);
  static const lightMuted = Color(0xFF64748B);

  // Pure Monochrome
  static const monoBg = Color(0xFF000000);
  static const monoSurface = Color(0xFF0F0F10);
  static const monoSurfaceElevated = Color(0xFF1B1B1E);
  static const monoBorder = Color(0xFF262629);
  static const monoAccent = Color(0xFFFFFFFF);
  static const monoOnPrimary = Color(0xFF000000);
  static const monoMuted = Color(0xFFA1A1AA);

  // Refined Slate
  static const slateBg = Color(0xFF111419);
  static const slateSurface = Color(0xFF1B2028);
  static const slateSurfaceElevated = Color(0xFF252C37);
  static const slateBorder = Color(0xFF2C3440);
  static const slateAccent = Color(0xFFE2E8F0);
  static const slateOnPrimary = Color(0xFF0F172A);
  static const slateMuted = Color(0xFF94A3B8);

  // Deep Galaxy
  static const galaxyBg = Color(0xFF070612);
  static const galaxySurface = Color(0xFF121026);
  static const galaxySurfaceElevated = Color(0xFF1C1838);
  static const galaxyBorder = Color(0xFF26214A);
  static const galaxyAccent = Color(0xFFA78BFA);
  static const galaxySecondaryAccent = Color(0xFF38BDF8);
  static const galaxyOnPrimary = Color(0xFF0E0A24);
  static const galaxyMuted = Color(0xFF9E99C7);

  static const List<AppThemeMeta> presets = [
    AppThemeMeta(
      preset: AppThemePreset.dark,
      name: 'CoreDeck Dark',
      subtitle: 'Gelap standar dengan aksen emerald',
      brightness: Brightness.dark,
      bg: darkBg,
      surface: darkSurface,
      surfaceElevated: darkSurfaceElevated,
      border: darkBorder,
      primary: darkAccent,
      onPrimary: Color(0xFF04150E),
      secondary: darkMuted,
      tertiary: darkAccent,
      onSurface: Color(0xFFF1F5F9),
    ),
    AppThemeMeta(
      preset: AppThemePreset.light,
      name: 'Clean Light',
      subtitle: 'Terang bersih dengan aksen biru',
      brightness: Brightness.light,
      bg: lightBg,
      surface: lightSurface,
      surfaceElevated: lightSurfaceElevated,
      border: lightBorder,
      primary: lightAccent,
      onPrimary: Colors.white,
      secondary: lightMuted,
      tertiary: lightAccent,
      onSurface: Color(0xFF111827),
    ),
    AppThemeMeta(
      preset: AppThemePreset.monochrome,
      name: 'Monochrome',
      subtitle: 'Hitam pekat & putih kontras tinggi',
      brightness: Brightness.dark,
      bg: monoBg,
      surface: monoSurface,
      surfaceElevated: monoSurfaceElevated,
      border: monoBorder,
      primary: monoAccent,
      onPrimary: monoOnPrimary,
      secondary: monoMuted,
      tertiary: Color(0xFFD4D4D8),
      onSurface: Color(0xFFFAFAFA),
    ),
    AppThemeMeta(
      preset: AppThemePreset.slate,
      name: 'Slate',
      subtitle: 'Abu-abu modern dengan aksen putih lembut',
      brightness: Brightness.dark,
      bg: slateBg,
      surface: slateSurface,
      surfaceElevated: slateSurfaceElevated,
      border: slateBorder,
      primary: slateAccent,
      onPrimary: slateOnPrimary,
      secondary: slateMuted,
      tertiary: Color(0xFFCBD5E1),
      onSurface: Color(0xFFF1F5F9),
    ),
    AppThemeMeta(
      preset: AppThemePreset.galaxy,
      name: 'Galaxy',
      subtitle: 'Gelap kosmik dengan aksen violet & biru',
      brightness: Brightness.dark,
      bg: galaxyBg,
      surface: galaxySurface,
      surfaceElevated: galaxySurfaceElevated,
      border: galaxyBorder,
      primary: galaxyAccent,
      onPrimary: galaxyOnPrimary,
      secondary: galaxyMuted,
      tertiary: galaxySecondaryAccent,
      onSurface: Color(0xFFF4F3FF),
    ),
  ];

  static AppThemeMeta metaFor(AppThemePreset preset) {
    return presets.firstWhere((m) => m.preset == preset);
  }

  static AppThemePreset parsePreset(String? raw) {
    final normalized = (raw ?? '').trim().toLowerCase();
    for (final preset in AppThemePreset.values) {
      if (preset.name == normalized) return preset;
    }
    return AppThemePreset.dark;
  }

  static Color glassCanvasColor(AppThemePreset preset) => switch (preset) {
        AppThemePreset.dark => const Color(0xFF06080C),
        AppThemePreset.light => const Color(0xFFEEF2F8),
        AppThemePreset.monochrome => const Color(0xFF030406),
        AppThemePreset.slate => const Color(0xFF090C11),
        AppThemePreset.galaxy => const Color(0xFF050410),
      };

  static ThemeData buildTheme(
    AppThemePreset preset, {
    AppUiStyle uiStyle = AppUiStyle.glass,
  }) {
    final m = metaFor(preset);
    final isDark = m.isDark;
    final isGlass = uiStyle == AppUiStyle.glass;
    final errorColor = isDark ? const Color(0xFFF87171) : const Color(0xFFDC2626);
    final scaffoldBg = isGlass ? glassCanvasColor(preset) : m.bg;
    final cardSurface = isGlass
        ? (isDark
            ? Color.lerp(m.surface, const Color(0xFF162030), 0.32)!.withValues(alpha: 0.66)
            : Colors.white.withValues(alpha: 0.80))
        : m.surface;
    final cardBorder = isGlass
        ? (isDark
            ? Colors.white.withValues(alpha: 0.15)
            : Colors.white.withValues(alpha: 0.88))
        : m.border.withValues(alpha: isDark ? 0.88 : 0.94);
    final cardRadius = isGlass ? 18.0 : 14.0;

    final colorScheme = ColorScheme(
      brightness: m.brightness,
      primary: m.primary,
      onPrimary: m.onPrimary,
      primaryContainer: m.primary.withValues(alpha: isDark ? 0.16 : 0.12),
      onPrimaryContainer: m.primary,
      secondary: m.secondary,
      onSecondary: isDark ? m.bg : Colors.white,
      secondaryContainer: m.surfaceElevated,
      onSecondaryContainer: m.onSurface,
      tertiary: m.tertiary,
      onTertiary: m.onPrimary,
      tertiaryContainer: m.tertiary.withValues(alpha: isDark ? 0.16 : 0.12),
      onTertiaryContainer: m.tertiary,
      error: errorColor,
      onError: Colors.white,
      surface: m.surface,
      onSurface: m.onSurface,
      onSurfaceVariant: m.secondary,
      surfaceContainerLowest: m.bg,
      surfaceContainerLow: m.bg,
      surfaceContainer: m.surface,
      surfaceContainerHigh: m.surfaceElevated,
      surfaceContainerHighest: m.surfaceElevated,
      surfaceTint: Colors.transparent,
      outline: m.border,
      outlineVariant: m.border,
      shadow: Colors.black,
      scrim: Colors.black,
      inverseSurface: m.onSurface,
      onInverseSurface: m.bg,
      inversePrimary: m.primary,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: m.brightness,
      colorScheme: colorScheme,
      scaffoldBackgroundColor: scaffoldBg,
      canvasColor: m.surface,
      cardColor: cardSurface,
      dividerColor: m.border,
      splashColor: m.primary.withValues(alpha: 0.08),
      highlightColor: m.primary.withValues(alpha: 0.05),
      appBarTheme: AppBarTheme(
        backgroundColor: isGlass
            ? (isDark ? scaffoldBg.withValues(alpha: 0.88) : Colors.white.withValues(alpha: 0.86))
            : (isDark ? m.bg : m.surface),
        foregroundColor: m.onSurface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
      ),
      cardTheme: CardThemeData(
        color: cardSurface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(cardRadius),
          side: BorderSide(
            color: cardBorder,
            width: isGlass ? 1.0 : 0.9,
          ),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: isGlass
            ? (isDark
                ? Color.lerp(m.surface, const Color(0xFF151C26), 0.35)!.withValues(alpha: 0.94)
                : Colors.white.withValues(alpha: 0.96))
            : m.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(isGlass ? 22 : 18),
          side: BorderSide(
            color: cardBorder,
            width: isGlass ? 1.0 : 0.95,
          ),
        ),
      ),
      textTheme: TextTheme(
        titleLarge: TextStyle(
          fontSize: 18,
          fontWeight: FontWeight.w600,
          letterSpacing: -0.35,
          height: 1.25,
          color: m.onSurface,
        ),
        titleMedium: TextStyle(
          fontSize: 15,
          fontWeight: FontWeight.w600,
          letterSpacing: -0.2,
          height: 1.3,
          color: m.onSurface,
        ),
        titleSmall: TextStyle(
          fontSize: 13.5,
          fontWeight: FontWeight.w600,
          letterSpacing: -0.1,
          height: 1.3,
          color: m.onSurface,
        ),
        bodyMedium: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w400,
          height: 1.4,
          color: m.onSurface,
        ),
        bodySmall: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w400,
          height: 1.35,
          color: m.secondary,
        ),
        labelMedium: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.0,
          color: m.secondary,
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: isGlass ? scaffoldBg : m.bg,
        modalBackgroundColor: isGlass ? scaffoldBg : m.bg,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(isGlass ? 22 : 18)),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: m.border,
        thickness: 1,
        space: 1,
      ),
      listTileTheme: ListTileThemeData(
        iconColor: m.secondary,
        textColor: m.onSurface,
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return m.secondary.withValues(alpha: 0.45);
          }
          if (states.contains(WidgetState.selected)) {
            return m.primary;
          }
          return m.secondary;
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return m.bg.withValues(alpha: 0.6);
          }
          if (states.contains(WidgetState.selected)) {
            return m.primary.withValues(alpha: isDark ? 0.28 : 0.22);
          }
          return m.bg;
        }),
        trackOutlineColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return m.border.withValues(alpha: 0.55);
          }
          if (states.contains(WidgetState.selected)) {
            return m.primary.withValues(alpha: 0.65);
          }
          return m.border;
        }),
        trackOutlineWidth: const WidgetStatePropertyAll(1.2),
      ),
      checkboxTheme: CheckboxThemeData(
        fillColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return m.primary;
          return Colors.transparent;
        }),
        checkColor: WidgetStatePropertyAll(m.onPrimary),
        side: BorderSide(color: m.secondary, width: 1.5),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
      ),
      sliderTheme: SliderThemeData(
        activeTrackColor: m.primary,
        inactiveTrackColor: m.border,
        thumbColor: m.primary,
        overlayColor: m.primary.withValues(alpha: 0.14),
        valueIndicatorColor: m.primary,
        valueIndicatorTextStyle: TextStyle(
          color: m.onPrimary,
          fontSize: 12,
          fontWeight: FontWeight.w600,
        ),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return m.primary.withValues(alpha: isGlass ? (isDark ? 0.22 : 0.16) : (isDark ? 0.18 : 0.14));
            }
            return isGlass
                ? (isDark ? Colors.white.withValues(alpha: 0.04) : Colors.white.withValues(alpha: 0.55))
                : m.bg;
          }),
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) return m.primary;
            return m.secondary;
          }),
          side: WidgetStatePropertyAll(
            BorderSide(
              color: isGlass
                  ? (isDark ? Colors.white.withValues(alpha: 0.12) : Colors.white.withValues(alpha: 0.85))
                  : m.border,
              width: 1,
            ),
          ),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(isGlass ? 12 : 10)),
          ),
        ),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: m.bg,
        selectedColor: m.primary.withValues(alpha: isDark ? 0.18 : 0.14),
        disabledColor: m.bg,
        checkmarkColor: m.primary,
        side: BorderSide(color: m.border, width: 1),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        labelStyle: TextStyle(color: m.onSurface, fontSize: 12),
        secondaryLabelStyle: TextStyle(color: m.primary, fontSize: 12),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: m.primary,
          foregroundColor: m.onPrimary,
          disabledBackgroundColor: m.surfaceElevated,
          disabledForegroundColor: m.secondary.withValues(alpha: 0.6),
          minimumSize: const Size(0, 42),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11)),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: m.onSurface,
          side: BorderSide(color: m.border.withValues(alpha: 0.85), width: 0.9),
          minimumSize: const Size(0, 42),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11)),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: m.primary,
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: m.surfaceElevated,
        contentTextStyle: TextStyle(color: m.onSurface, fontSize: 13),
        actionTextColor: m.primary,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: m.border, width: 1),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: m.bg,
        hintStyle: TextStyle(color: m.secondary, fontSize: 13),
        labelStyle: TextStyle(color: m.secondary, fontSize: 13),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: m.border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: m.border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: m.primary, width: 1.4),
        ),
        disabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: m.border.withValues(alpha: 0.55)),
        ),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: m.primary,
        linearTrackColor: m.border,
      ),
    );
  }

  static ThemeData buildLightTheme() => buildTheme(AppThemePreset.light);

  static ThemeData buildDarkTheme() => buildTheme(AppThemePreset.dark);
}
