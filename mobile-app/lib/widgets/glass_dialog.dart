import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/ui_style_prefs.dart';
import 'tactile_press.dart';

/// Unified Warm Charcoal Matte Double-Bezel popup tokens for Qove dialogs,
/// bottom sheets, options pickers, and floating toast bars.
class GlassDialogTokens {
  static const Color bezelWell = Color(0xFF181716);
  static const Color surfaceTop = Color(0xFF2D2C29);
  static const Color surfaceBase = Color(0xFF272624);
  static const Color surfaceBottom = Color(0xFF232220);
  static const Color sheetBase = Color(0xFF262523);
  static const Color fieldFill = Color(0xFF1E1D1B);
  static const Color cardFill = Color(0xFF2E2D2B);
  static const Color textPrimary = Color(0xFFEDE6DA);
  static const Color textMuted = Color(0xFF8F887E);
  static const Color hairline = Color(0xFF3A3835);
  static const Color outerRim = Color.fromRGBO(237, 230, 218, 0.07);
  static const Color catchLight = Color.fromRGBO(255, 247, 235, 0.14);
  static const double radius = 22.0;
  static const double innerRadius = 19.0;
  static const double bezelInset = 3.0;
  static const double blurSigma = 18.0;
  static const Cubic enterCurve = Cubic(0.23, 1.0, 0.32, 1.0);

  /// Wraps dialog/sheet children in a consistent Warm Charcoal Matte theme
  /// preserving the active accent so every popup across Qove looks 100% uniform.
  static ThemeData darkOverlayTheme(BuildContext context) {
    final base = Theme.of(context);
    final accent = base.colorScheme.primary;
    final onPrimary = accent.computeLuminance() > 0.45
        ? const Color(0xFF1C1B1A)
        : Colors.white;
    const error = Color(0xFFD16969);

    final cs = ColorScheme(
      brightness: Brightness.dark,
      primary: accent,
      onPrimary: onPrimary,
      primaryContainer: accent.withValues(alpha: 0.16),
      onPrimaryContainer: accent,
      secondary: textMuted,
      onSecondary: const Color(0xFF1C1B1A),
      secondaryContainer: const Color(0xFF2E2D2B),
      onSecondaryContainer: textPrimary,
      tertiary: base.colorScheme.tertiary,
      onTertiary: onPrimary,
      tertiaryContainer: base.colorScheme.tertiary.withValues(alpha: 0.16),
      onTertiaryContainer: base.colorScheme.tertiary,
      error: error,
      onError: Colors.white,
      surface: sheetBase,
      onSurface: textPrimary,
      onSurfaceVariant: textMuted,
      surfaceContainerLowest: bezelWell,
      surfaceContainerLow: const Color(0xFF1C1B1A),
      surfaceContainer: sheetBase,
      surfaceContainerHigh: cardFill,
      surfaceContainerHighest: const Color(0xFF353330),
      surfaceTint: Colors.transparent,
      outline: hairline,
      outlineVariant: hairline,
      shadow: Colors.black,
      scrim: Colors.black,
      inverseSurface: textPrimary,
      onInverseSurface: const Color(0xFF1C1B1A),
      inversePrimary: accent,
    );

    return base.copyWith(
      brightness: Brightness.dark,
      colorScheme: cs,
      scaffoldBackgroundColor: Colors.transparent,
      canvasColor: sheetBase,
      cardColor: cardFill,
      dividerColor: hairline,
      textTheme: base.textTheme.apply(
        bodyColor: textPrimary,
        displayColor: textPrimary,
      ),
      iconTheme: const IconThemeData(color: textPrimary),
      cardTheme: CardThemeData(
        color: cardFill,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: const BorderSide(color: hairline, width: 0.9),
        ),
      ),
      dividerTheme: const DividerThemeData(
        color: hairline,
        thickness: 1,
        space: 1,
      ),
      listTileTheme: const ListTileThemeData(
        iconColor: textMuted,
        textColor: textPrimary,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: fieldFill,
        hintStyle: const TextStyle(color: textMuted, fontSize: 13),
        labelStyle: const TextStyle(color: textMuted, fontSize: 13),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: hairline),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: hairline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: accent, width: 1.4),
        ),
        disabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: hairline.withValues(alpha: 0.5)),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: accent,
          foregroundColor: onPrimary,
          disabledBackgroundColor: const Color(0xFF33312E),
          disabledForegroundColor: textMuted.withValues(alpha: 0.55),
          minimumSize: const Size(0, 42),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: textPrimary,
          side: const BorderSide(color: hairline, width: 1),
          minimumSize: const Size(0, 42),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: accent,
          textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
      ),
      checkboxTheme: CheckboxThemeData(
        fillColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return accent;
          return Colors.transparent;
        }),
        checkColor: WidgetStatePropertyAll(onPrimary),
        side: const BorderSide(color: textMuted, width: 1.4),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return textMuted.withValues(alpha: 0.45);
          }
          if (states.contains(WidgetState.selected)) {
            return accent.computeLuminance() > 0.65
                ? const Color(0xFF1C1B1A)
                : textPrimary;
          }
          return textMuted;
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return const Color(0xFF1E1D1C).withValues(alpha: 0.55);
          }
          if (states.contains(WidgetState.selected)) {
            return accent;
          }
          return const Color(0xFF1E1D1C);
        }),
        trackOutlineColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return Colors.transparent;
          }
          if (states.contains(WidgetState.disabled)) {
            return const Color.fromRGBO(237, 230, 218, 0.08);
          }
          return const Color.fromRGBO(237, 230, 218, 0.12);
        }),
        trackOutlineWidth: const WidgetStatePropertyAll(1.0),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return accent.withValues(alpha: 0.20);
            }
            return fieldFill;
          }),
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) return accent;
            return textMuted;
          }),
          side: const WidgetStatePropertyAll(
            BorderSide(color: hairline, width: 0.95),
          ),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          ),
        ),
      ),
    );
  }
}

/// 120fps Machined Double-Bezel Warm Charcoal Matte dialog shell:
/// Outer recessed bezel cradle (`#151413`, 24px) + raised lit inner plate
/// (`#33312E -> #2A2927 -> #22211F`, 19.5px) with physical top catch-light
/// and soft ambient drop shadow.
class GlassDialogShell extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final double maxWidth;
  final BorderRadius borderRadius;
  final double blurSigma;
  final Color? highlightColor;

  const GlassDialogShell({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.fromLTRB(20, 18, 20, 16),
    this.maxWidth = 420,
    this.borderRadius = const BorderRadius.all(Radius.circular(GlassDialogTokens.radius)),
    this.blurSigma = GlassDialogTokens.blurSigma,
    this.highlightColor,
  });

  @override
  Widget build(BuildContext context) {
    final overlayTheme = GlassDialogTokens.darkOverlayTheme(context);
    final useBlur = UiStyleController.instance.isGlass;
    const innerRadius = BorderRadius.all(Radius.circular(GlassDialogTokens.innerRadius));

    Widget innerPlate = CustomPaint(
      foregroundPainter: _GlassDialogSpecularPainter(
        borderRadius: innerRadius,
        highlightColor: highlightColor,
      ),
      child: Container(
        padding: padding,
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: useBlur
                ? [
                    GlassDialogTokens.surfaceTop.withValues(alpha: 0.88),
                    GlassDialogTokens.surfaceBase.withValues(alpha: 0.86),
                    GlassDialogTokens.surfaceBottom.withValues(alpha: 0.90),
                  ]
                : const [
                    GlassDialogTokens.surfaceTop,
                    GlassDialogTokens.surfaceBase,
                    GlassDialogTokens.surfaceBottom,
                  ],
            stops: const [0.0, 0.45, 1.0],
          ),
          borderRadius: innerRadius,
        ),
        child: child,
      ),
    );

    if (useBlur) {
      innerPlate = ClipRRect(
        borderRadius: innerRadius,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
          child: innerPlate,
        ),
      );
    }

    return Theme(
      data: overlayTheme,
      child: Center(
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            20,
            20,
            20,
            MediaQuery.viewInsetsOf(context).bottom + 20,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: maxWidth),
            child: Material(
              type: MaterialType.transparency,
              child: RepaintBoundary(
                child: Container(
                  padding: const EdgeInsets.all(GlassDialogTokens.bezelInset),
                  decoration: BoxDecoration(
                    color: useBlur
                        ? GlassDialogTokens.bezelWell.withValues(alpha: 0.86)
                        : GlassDialogTokens.bezelWell,
                    borderRadius: borderRadius,
                    border: Border.all(
                      color: highlightColor != null
                          ? highlightColor!.withValues(alpha: 0.42)
                          : GlassDialogTokens.outerRim,
                      width: 1.0,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.28),
                        blurRadius: 14,
                        spreadRadius: -2,
                        offset: const Offset(0, 6),
                      ),
                    ],
                  ),
                  child: innerPlate,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Shows a centered Double-Bezel Warm Charcoal Matte modal dialog with smooth
/// `easeOutCubic` scale (`0.95 -> 1.0`) and opacity entrance (210ms).
Future<T?> showGlassDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
  String barrierLabel = 'Tutup dialog',
}) {
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: barrierDismissible,
    barrierLabel: barrierLabel,
    barrierColor: const Color.fromRGBO(12, 11, 10, 0.66),
    transitionDuration: const Duration(milliseconds: 210),
    pageBuilder: (dialogCtx, _, __) => builder(dialogCtx),
    transitionBuilder: (dialogCtx, animation, _, child) {
      if (MediaQuery.disableAnimationsOf(dialogCtx)) {
        return child;
      }
      final curved = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeOutCubic,
      );
      final scale = Tween<double>(begin: 0.95, end: 1.0).animate(curved);
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(
          scale: scale,
          alignment: Alignment.center,
          child: child,
        ),
      );
    },
  );
}

/// Standard Double-Bezel Warm Charcoal Matte confirmation or notice dialog.
Future<bool?> showGlassConfirmDialog({
  required BuildContext context,
  required String title,
  String? message,
  Widget? content,
  IconData? icon,
  String cancelLabel = 'Batal',
  String confirmLabel = 'Lanjut',
  bool showCancel = true,
  bool danger = false,
  bool barrierDismissible = true,
}) {
  return showGlassDialog<bool>(
    context: context,
    barrierDismissible: barrierDismissible,
    builder: (ctx) {
      final accent = Theme.of(ctx).colorScheme.primary;
      const dangerColor = Color(0xFFD16969);
      return GlassDialogShell(
        highlightColor: danger ? dangerColor : null,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (icon != null) ...[
                  Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: (danger ? dangerColor : accent).withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: (danger ? dangerColor : accent).withValues(alpha: 0.36),
                        width: 0.9,
                      ),
                    ),
                    child: Icon(
                      icon,
                      size: 18,
                      color: danger ? dangerColor : accent,
                    ),
                  ),
                  const SizedBox(width: 10),
                ],
                Expanded(
                  child: Text(
                    title,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      letterSpacing: -0.2,
                      color: GlassDialogTokens.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
            if (message != null && message.isNotEmpty) ...[
              const SizedBox(height: 10),
              Text(
                message,
                style: const TextStyle(
                  fontSize: 13.5,
                  height: 1.45,
                  color: GlassDialogTokens.textMuted,
                ),
              ),
            ],
            if (content != null) ...[
              const SizedBox(height: 12),
              content,
            ],
            const SizedBox(height: 18),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (showCancel) ...[
                  TextButton(
                    onPressed: () => Navigator.of(ctx).pop(false),
                    child: Text(cancelLabel),
                  ),
                  const SizedBox(width: 8),
                ],
                FilledButton(
                  style: danger
                      ? FilledButton.styleFrom(
                          backgroundColor: const Color(0xFFD16969),
                          foregroundColor: Colors.white,
                        )
                      : null,
                  onPressed: () {
                    HapticFeedback.selectionClick();
                    Navigator.of(ctx).pop(true);
                  },
                  child: Text(confirmLabel),
                ),
              ],
            ),
          ],
        ),
      );
    },
  );
}

/// Shows a 120fps Machined Double-Bezel Warm Charcoal Matte modal bottom sheet.
Future<T?> showGlassBottomSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  double? heightFactor,
  bool isScrollControlled = true,
  bool useSafeArea = true,
  bool showDragHandle = true,
  double maxWidth = 680,
}) {
  const outerRadius = BorderRadius.vertical(top: Radius.circular(26.0));
  const innerRadius = BorderRadius.vertical(top: Radius.circular(21.5));

  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: isScrollControlled,
    useSafeArea: useSafeArea,
    backgroundColor: Colors.transparent,
    barrierColor: const Color.fromRGBO(12, 11, 10, 0.64),
    sheetAnimationStyle: AnimationStyle(
      duration: const Duration(milliseconds: 240),
      reverseDuration: const Duration(milliseconds: 180),
      curve: GlassDialogTokens.enterCurve,
      reverseCurve: Curves.easeOutCubic,
    ),
    builder: (sheetCtx) {
      final overlayTheme = GlassDialogTokens.darkOverlayTheme(sheetCtx);
      final useBlur = UiStyleController.instance.isGlass;

      Widget innerSheet = CustomPaint(
        foregroundPainter: const _GlassDialogSpecularPainter(
          borderRadius: innerRadius,
          topOnly: true,
        ),
        child: Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: useBlur
                  ? [
                      GlassDialogTokens.surfaceTop.withValues(alpha: 0.90),
                      GlassDialogTokens.sheetBase.withValues(alpha: 0.88),
                      GlassDialogTokens.surfaceBottom.withValues(alpha: 0.92),
                    ]
                  : const [
                      GlassDialogTokens.surfaceTop,
                      GlassDialogTokens.sheetBase,
                      GlassDialogTokens.surfaceBottom,
                    ],
              stops: const [0.0, 0.35, 1.0],
            ),
            borderRadius: innerRadius,
          ),
          child: Column(
            mainAxisSize:
                heightFactor == null ? MainAxisSize.min : MainAxisSize.max,
            children: [
              if (showDragHandle)
                Padding(
                  padding: const EdgeInsets.only(top: 10, bottom: 2),
                  child: Container(
                    width: 38,
                    height: 4,
                    decoration: BoxDecoration(
                      color: GlassDialogTokens.textPrimary.withValues(alpha: 0.20),
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                ),
              if (heightFactor != null)
                Expanded(child: builder(sheetCtx))
              else
                Flexible(child: builder(sheetCtx)),
            ],
          ),
        ),
      );

      if (useBlur) {
        innerSheet = ClipRRect(
          borderRadius: innerRadius,
          child: BackdropFilter(
            filter: ImageFilter.blur(
              sigmaX: GlassDialogTokens.blurSigma,
              sigmaY: GlassDialogTokens.blurSigma,
            ),
            child: innerSheet,
          ),
        );
      }

      Widget content = Theme(
        data: overlayTheme,
        child: RepaintBoundary(
          child: Container(
            padding: const EdgeInsets.fromLTRB(4.5, 4.5, 4.5, 0),
            decoration: BoxDecoration(
              color: useBlur
                  ? GlassDialogTokens.bezelWell.withValues(alpha: 0.86)
                  : GlassDialogTokens.bezelWell,
              borderRadius: outerRadius,
              border: const Border(
                top: BorderSide(color: GlassDialogTokens.outerRim, width: 1.0),
                left: BorderSide(color: GlassDialogTokens.outerRim, width: 1.0),
                right: BorderSide(color: GlassDialogTokens.outerRim, width: 1.0),
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.26),
                  blurRadius: 12,
                  offset: const Offset(0, -3),
                ),
              ],
            ),
            child: innerSheet,
          ),
        ),
      );

      if (heightFactor != null) {
        content = FractionallySizedBox(
          heightFactor: heightFactor,
          child: content,
        );
      }

      return Align(
        alignment: Alignment.bottomCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth),
          child: content,
        ),
      );
    },
  );
}

class GlassOptionItem<T> {
  final T value;
  final String label;
  final String? subtitle;
  final IconData? icon;
  final bool danger;
  final bool selected;

  const GlassOptionItem({
    required this.value,
    required this.label,
    this.subtitle,
    this.icon,
    this.danger = false,
    this.selected = false,
  });
}

/// Double-Bezel Warm Charcoal Matte action / picker sheet replacing ALL legacy
/// `PopupMenuButton` and Material `DropdownButton` menus.
Future<T?> showGlassOptionsSheet<T>({
  required BuildContext context,
  String? title,
  String? subtitle,
  required List<GlassOptionItem<T>> options,
}) {
  return showGlassBottomSheet<T>(
    context: context,
    showDragHandle: true,
    builder: (ctx) {
      final accent = Theme.of(ctx).colorScheme.primary;
      const dangerColor = Color(0xFFD16969);

      return SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (title != null && title.isNotEmpty) ...[
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w600,
                      color: GlassDialogTokens.textPrimary,
                    ),
                  ),
                ),
                if (subtitle != null && subtitle.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12,
                        color: GlassDialogTokens.textMuted,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 12),
              ],
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (int i = 0; i < options.length; i++) ...[
                        if (i > 0) const SizedBox(height: 6),
                        TactilePress(
                          onTap: () => Navigator.of(ctx).pop(options[i].value),
                          pressedScale: 0.975,
                          haptic: TactileHaptic.selection,
                          child: Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 13,
                              vertical: 11,
                            ),
                            decoration: BoxDecoration(
                              color: options[i].selected
                                  ? accent.withValues(alpha: 0.15)
                                  : GlassDialogTokens.cardFill,
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: options[i].selected
                                    ? accent.withValues(alpha: 0.58)
                                    : GlassDialogTokens.hairline,
                                width: options[i].selected ? 1.2 : 0.9,
                              ),
                            ),
                            child: Row(
                              children: [
                                if (options[i].icon != null) ...[
                                  Icon(
                                    options[i].icon,
                                    size: 19,
                                    color: options[i].danger
                                        ? dangerColor
                                        : (options[i].selected
                                            ? accent
                                            : GlassDialogTokens.textPrimary),
                                  ),
                                  const SizedBox(width: 11),
                                ],
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        options[i].label,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: options[i].selected
                                              ? FontWeight.w600
                                              : FontWeight.w500,
                                          color: options[i].danger
                                              ? dangerColor
                                              : (options[i].selected
                                                  ? accent
                                                  : GlassDialogTokens.textPrimary),
                                        ),
                                      ),
                                      if (options[i].subtitle != null &&
                                          options[i].subtitle!.isNotEmpty) ...[
                                        const SizedBox(height: 2),
                                        Text(
                                          options[i].subtitle!,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 11.5,
                                            color: GlassDialogTokens.textMuted,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                if (options[i].selected)
                                  Icon(
                                    Icons.check_rounded,
                                    size: 18,
                                    color: accent,
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

class _GlassDialogSpecularPainter extends CustomPainter {
  final BorderRadius borderRadius;
  final Color? highlightColor;
  final bool topOnly;

  const _GlassDialogSpecularPainter({
    required this.borderRadius,
    this.highlightColor,
    this.topOnly = false,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    const strokeWidth = 1.0;
    final rrect = borderRadius
        .resolve(TextDirection.ltr)
        .toRRect(rect)
        .deflate(strokeWidth * 0.5);

    final topColor = highlightColor != null
        ? highlightColor!.withValues(alpha: 0.62)
        : const Color(0xFFFFF7EB).withValues(alpha: 0.18);
    final bottomColor = topOnly
        ? Colors.transparent
        : Colors.black.withValues(alpha: 0.36);

    final borderPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          topColor,
          Color.lerp(topColor, bottomColor, 0.55)!,
          bottomColor,
        ],
        stops: const [0.0, 0.40, 1.0],
      ).createShader(rect);

    canvas.drawRRect(rrect, borderPaint);

    final topRadius = borderRadius.topLeft.x.clamp(6.0, size.width * 0.35);
    final lineLeft = topRadius;
    final lineRight = size.width - topRadius;
    if (lineRight - lineLeft > 16) {
      final highlightPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.95
        ..shader = LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: [
            Colors.transparent,
            GlassDialogTokens.catchLight,
            Colors.transparent,
          ],
        ).createShader(Rect.fromLTWH(lineLeft, 0, lineRight - lineLeft, 2));

      canvas.drawLine(
        Offset(lineLeft, strokeWidth + 0.35),
        Offset(lineRight, strokeWidth + 0.35),
        highlightPaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _GlassDialogSpecularPainter oldDelegate) {
    return oldDelegate.borderRadius != borderRadius ||
        oldDelegate.highlightColor != highlightColor ||
        oldDelegate.topOnly != topOnly;
  }
}
