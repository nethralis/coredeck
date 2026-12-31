import 'package:flutter/material.dart';

import '../core/ui_style_prefs.dart';

enum AppThemePreset {
  charcoal,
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

/// Authoritative Muted Warm Editorial semantic palette for Qove & Quark (Zero Neon).
class QoveSemanticColors {
  static const Color good = Color(0xFF52B788); // Crisp Muted Sage-Emerald (matches ref telemetry)
  static const Color goodBg = Color.fromRGBO(82, 183, 136, 0.12);
  static const Color moderate = Color(0xFFD9A773); // Warm Sand Amber
  static const Color moderateBg = Color.fromRGBO(217, 167, 115, 0.12);
  static const Color danger = Color(0xFFD16969); // Muted Terracotta Red
  static const Color dangerBg = Color.fromRGBO(209, 105, 105, 0.12);
  static const Color info = Color(0xFF7FA1C3); // Muted Steel Blue
  static const Color infoBg = Color.fromRGBO(127, 161, 195, 0.12);
  static const Color text = Color(0xFFEDE6DA); // Warm Parchment
  static const Color muted = Color(0xFF8F887E); // Warm Taupe
  static const Color track = Color(0xFF2E2D2B); // Elevated Charcoal Track
}

class CoreDeckTheme {
  // Warm Charcoal Matte (Default — Qove & Quark by Qeifry)
  static const charcoalBg = Color(0xFF1C1B1A);
  static const charcoalBezelWell = Color(0xFF151413);
  static const charcoalSurface = Color(0xFF262523);
  static const charcoalSurfaceElevated = Color(0xFF2E2D2B);
  static const charcoalBorder = Color(0xFF3A3835);
  static const charcoalAccent = Color(0xFFD9A773);
  static const charcoalText = Color(0xFFEDE6DA);
  static const charcoalMuted = Color(0xFF8F887E);

  // Obsidian Dark (Legacy Emerald)
  static const darkBg = Color(0xFF0A0B0E);
  static const darkSurface = Color(0xFF14161B);
  static const darkSurfaceElevated = Color(0xFF1C1F26);
  static const darkBorder = Color(0xFF23262F);
  static const darkAccent = Color(0xFF10B981);
  static const darkMuted = Color(0xFF94A3B8);

  // Clean Light
  static const lightBg = Color(0xFFF5F4F0);
  static const lightSurface = Color(0xFFFFFFFF);
  static const lightSurfaceElevated = Color(0xFFECE9E2);
  static const lightBorder = Color(0xFFDFDCD5);
  static const lightAccent = Color(0xFFB87D44);
  static const lightMuted = Color(0xFF6E685F);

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
      preset: AppThemePreset.charcoal,
      name: 'Warm Charcoal',
      subtitle: 'Matte hangat dengan Champagne Amber',
      brightness: Brightness.dark,
      bg: charcoalBg,
      surface: charcoalSurface,
      surfaceElevated: charcoalSurfaceElevated,
      border: charcoalBorder,
      primary: charcoalAccent,
      onPrimary: Color(0xFF1C1B1A),
      secondary: charcoalMuted,
      tertiary: QoveSemanticColors.good,
      onSurface: charcoalText,
    ),
    AppThemeMeta(
      preset: AppThemePreset.dark,
      name: 'Obsidian Dark',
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
      subtitle: 'Terang bersih dengan aksen amber hangat',
      brightness: Brightness.light,
      bg: lightBg,
      surface: lightSurface,
      surfaceElevated: lightSurfaceElevated,
      border: lightBorder,
      primary: lightAccent,
      onPrimary: Colors.white,
      secondary: lightMuted,
      tertiary: lightAccent,
      onSurface: Color(0xFF1C1B1A),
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
    return AppThemePreset.charcoal;
  }

  static Color glassCanvasColor(AppThemePreset preset) => switch (preset) {
        AppThemePreset.charcoal => const Color(0xFF151413),
        AppThemePreset.dark => const Color(0xFF06080C),
        AppThemePreset.light => const Color(0xFFEEECE6),
        AppThemePreset.monochrome => const Color(0xFF030406),
        AppThemePreset.slate => const Color(0xFF090C11),
        AppThemePreset.galaxy => const Color(0xFF050410),
      };

  static Color bezelWellFor(Color bg, bool isDark) {
    return isDark
        ? Color.lerp(bg, Colors.black, 0.14)!
        : Color.lerp(bg, const Color(0xFFD5D1C8), 0.32)!;
  }

  static ThemeData buildTheme(
    AppThemePreset preset, {
    AppUiStyle uiStyle = AppUiStyle.matte,
  }) {
    final m = metaFor(preset);
    final isDark = m.isDark;
    final isGlass = uiStyle == AppUiStyle.glass;
    final isMatte = uiStyle == AppUiStyle.matte;
    final errorColor = isDark ? QoveSemanticColors.danger : const Color(0xFFB54B4B);
    final scaffoldBg = isGlass ? glassCanvasColor(preset) : m.bg;
    final cardSurface = isGlass
        ? (isDark
            ? Color.lerp(m.surface, const Color(0xFF1A1816), 0.28)!.withValues(alpha: 0.62)
            : Colors.white.withValues(alpha: 0.78))
        : m.surface;
    final cardBorder = isGlass
        ? (isDark
            ? const Color(0xFFEDE6DA).withValues(alpha: 0.14)
            : Colors.white.withValues(alpha: 0.88))
        : m.border.withValues(alpha: isDark ? 0.90 : 0.94);
    final cardRadius = isMatte ? 18.0 : (isGlass ? 18.0 : 14.0);
    final inputWell = isDark ? Color.lerp(m.bg, m.surface, 0.30)! : m.bg;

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
        backgroundColor: m.surfaceElevated,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(22),
          side: BorderSide(
            color: cardBorder,
            width: 1.0,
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
        backgroundColor: Colors.transparent,
        modalBackgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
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
            if (preset == AppThemePreset.charcoal) {
              return const Color(0xFFEDE6DA);
            }
            return m.primary.computeLuminance() > 0.65
                ? m.onPrimary
                : const Color(0xFFEDE6DA);
          }
          return preset == AppThemePreset.charcoal
              ? const Color(0xFF8F887E)
              : m.secondary;
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return (isDark ? const Color(0xFF1E1D1C) : m.surfaceElevated)
                .withValues(alpha: 0.55);
          }
          if (states.contains(WidgetState.selected)) {
            return m.primary;
          }
          return isDark ? const Color(0xFF1E1D1C) : m.surfaceElevated;
        }),
        trackOutlineColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return Colors.transparent;
          }
          if (states.contains(WidgetState.disabled)) {
            return (isDark
                    ? const Color.fromRGBO(237, 230, 218, 0.08)
                    : m.border.withValues(alpha: 0.55));
          }
          return isDark
              ? const Color.fromRGBO(237, 230, 218, 0.12)
              : m.border;
        }),
        trackOutlineWidth: const WidgetStatePropertyAll(1.0),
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
              return m.primary.withValues(alpha: isDark ? 0.18 : 0.14);
            }
            return inputWell;
          }),
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) return m.primary;
            return m.secondary;
          }),
          side: WidgetStatePropertyAll(
            BorderSide(
              color: m.border,
              width: 1,
            ),
          ),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          ),
        ),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: inputWell,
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
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: m.onSurface,
          side: BorderSide(color: m.border.withValues(alpha: 0.90), width: 0.95),
          minimumSize: const Size(0, 42),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: m.primary,
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: const Color(0xFF2B2A28),
        elevation: 10,
        insetPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
        contentTextStyle: const TextStyle(
          color: Color(0xFFEDE6DA),
          fontSize: 12.5,
          fontWeight: FontWeight.w500,
        ),
        actionTextColor: m.primary,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: const BorderSide(color: Color(0xFF47433E), width: 1.0),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: inputWell,
        hintStyle: TextStyle(color: m.secondary, fontSize: 13),
        labelStyle: TextStyle(color: m.secondary, fontSize: 13),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: m.border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: m.border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: m.primary, width: 1.4),
        ),
        disabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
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

  static ThemeData buildDarkTheme() => buildTheme(AppThemePreset.charcoal);
}
