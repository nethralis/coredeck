import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../core/ui_style_prefs.dart';
import '../theme/coredeck_theme.dart';

/// Deep obsidian / soft-luminous ambient depth backdrop rendered behind transparent
/// Scaffolds when Glass UI style is active. Static CustomPaint wrapped in a
/// RepaintBoundary costs 0% idle GPU/CPU while giving real BackdropFilter cards,
/// AppBars, and floating navbars rich light pools to refract.
class CoreDeckAmbientBackdrop extends StatelessWidget {
  final AppThemePreset preset;

  const CoreDeckAmbientBackdrop({
    super.key,
    required this.preset,
  });

  @override
  Widget build(BuildContext context) {
    final meta = CoreDeckTheme.metaFor(preset);
    return RepaintBoundary(
      child: CustomPaint(
        painter: _AmbientDepthPainter(preset: preset, meta: meta),
        child: const SizedBox.expand(),
      ),
    );
  }
}

class _AmbientDepthPainter extends CustomPainter {
  final AppThemePreset preset;
  final AppThemeMeta meta;

  const _AmbientDepthPainter({
    required this.preset,
    required this.meta,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final isDark = meta.isDark;

    // 1. Rich deep obsidian (or soft luminous ice on Light) base canvas
    final Color baseTop;
    final Color baseBottom;
    final Color poolTopLeft;
    final double poolTopLeftAlpha;
    final Color poolMidRight;
    final double poolMidRightAlpha;
    final Color poolBottomLeft;
    final double poolBottomLeftAlpha;

    switch (preset) {
      case AppThemePreset.dark:
        baseTop = const Color(0xFF06080C);
        baseBottom = const Color(0xFF040609);
        poolTopLeft = meta.primary; // Muted emerald
        poolTopLeftAlpha = 0.20;
        poolMidRight = const Color(0xFF38BDF8); // Cool cyan/silver mist
        poolMidRightAlpha = 0.11;
        poolBottomLeft = const Color(0xFF94A3B8);
        poolBottomLeftAlpha = 0.08;
      case AppThemePreset.galaxy:
        baseTop = const Color(0xFF050410);
        baseBottom = const Color(0xFF03020A);
        poolTopLeft = meta.primary; // Cosmic violet
        poolTopLeftAlpha = 0.24;
        poolMidRight = meta.tertiary; // Electric blue-cyan
        poolMidRightAlpha = 0.15;
        poolBottomLeft = const Color(0xFF6366F1);
        poolBottomLeftAlpha = 0.10;
      case AppThemePreset.slate:
        baseTop = const Color(0xFF090C11);
        baseBottom = const Color(0xFF06080C);
        poolTopLeft = const Color(0xFF94A3B8); // Silver mist
        poolTopLeftAlpha = 0.18;
        poolMidRight = meta.primary; // Soft pearl-slate
        poolMidRightAlpha = 0.11;
        poolBottomLeft = const Color(0xFF64748B);
        poolBottomLeftAlpha = 0.09;
      case AppThemePreset.monochrome:
        baseTop = const Color(0xFF030406);
        baseBottom = const Color(0xFF000000);
        poolTopLeft = const Color(0xFFFFFFFF); // Studio silver rim
        poolTopLeftAlpha = 0.12;
        poolMidRight = const Color(0xFFD4D4D8); // Platinum haze
        poolMidRightAlpha = 0.08;
        poolBottomLeft = const Color(0xFFA1A1AA);
        poolBottomLeftAlpha = 0.06;
      case AppThemePreset.light:
        baseTop = const Color(0xFFEEF2F8);
        baseBottom = const Color(0xFFE6ECF5);
        poolTopLeft = meta.primary;
        poolTopLeftAlpha = 0.13;
        poolMidRight = const Color(0xFF818CF8);
        poolMidRightAlpha = 0.09;
        poolBottomLeft = const Color(0xFF38BDF8);
        poolBottomLeftAlpha = 0.08;
    }

    final bgPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [baseTop, baseBottom],
      ).createShader(rect);
    canvas.drawRect(rect, bgPaint);

    // 2. Top-left ambient radial light pool
    final topLeftCenter = Offset(size.width * 0.12, size.height * 0.08);
    final topLeftRadius = size.width * 0.92;
    canvas.drawCircle(
      topLeftCenter,
      topLeftRadius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            poolTopLeft.withValues(alpha: poolTopLeftAlpha),
            poolTopLeft.withValues(alpha: poolTopLeftAlpha * 0.35),
            Colors.transparent,
          ],
          stops: const [0.0, 0.48, 1.0],
        ).createShader(Rect.fromCircle(center: topLeftCenter, radius: topLeftRadius)),
    );

    // 3. Mid-right secondary ambient light pool
    final midRightCenter = Offset(size.width * 0.92, size.height * 0.44);
    final midRightRadius = size.width * 0.82;
    canvas.drawCircle(
      midRightCenter,
      midRightRadius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            poolMidRight.withValues(alpha: poolMidRightAlpha),
            poolMidRight.withValues(alpha: poolMidRightAlpha * 0.3),
            Colors.transparent,
          ],
          stops: const [0.0, 0.52, 1.0],
        ).createShader(Rect.fromCircle(center: midRightCenter, radius: midRightRadius)),
    );

    // 4. Subtle bottom-left depth light pool for navbar refraction
    final bottomLeftCenter = Offset(size.width * 0.22, size.height * 0.88);
    final bottomLeftRadius = size.width * 0.78;
    canvas.drawCircle(
      bottomLeftCenter,
      bottomLeftRadius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            poolBottomLeft.withValues(alpha: poolBottomLeftAlpha),
            Colors.transparent,
          ],
          stops: const [0.0, 1.0],
        ).createShader(
          Rect.fromCircle(center: bottomLeftCenter, radius: bottomLeftRadius),
        ),
    );

    // 5. Ultra-subtle edge vignette on dark themes to anchor depth
    if (isDark) {
      canvas.drawRect(
        rect,
        Paint()
          ..shader = RadialGradient(
            center: const Alignment(0, -0.15),
            radius: 1.15,
            colors: [
              Colors.transparent,
              Colors.black.withValues(alpha: 0.28),
            ],
            stops: const [0.62, 1.0],
          ).createShader(rect),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _AmbientDepthPainter oldDelegate) {
    return oldDelegate.preset != preset;
  }
}

/// Frosted Dark Glass / Classic surface container.
/// - In Glass mode: real BackdropFilter blur (auto-uses BackdropFilter.grouped inside
///   a BackdropGroup for 60 FPS scrolling), translucent glass fill, crisp 1px specular
///   top-edge light catch, and clean depth shadow.
/// - In Classic mode: flat solid surface, crisp hairline border, zero blur, zero glow.
class GlassSurface extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final BorderRadius borderRadius;
  final bool enableBlur;
  final double blurSigma;
  final Color? borderColor;
  final Color? tintColor;
  final Color? highlightColor;
  final bool showShadow;
  final double borderWidth;

  const GlassSurface({
    super.key,
    required this.child,
    this.padding,
    this.margin,
    this.borderRadius = const BorderRadius.all(Radius.circular(18)),
    this.enableBlur = false,
    this.blurSigma = 16.0,
    this.borderColor,
    this.tintColor,
    this.highlightColor,
    this.showShadow = true,
    this.borderWidth = 1.0,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final isGlass = UiStyleController.instance.isGlass;

    if (!isGlass) {
      return Container(
        margin: margin,
        padding: padding,
        decoration: BoxDecoration(
          color: tintColor ?? theme.colorScheme.surface,
          borderRadius: borderRadius,
          border: Border.all(
            color: borderColor ??
                highlightColor ??
                theme.dividerColor.withValues(alpha: isDark ? 0.72 : 0.85),
            width: highlightColor != null ? 1.25 : 0.9,
          ),
        ),
        child: child,
      );
    }

    final baseSurface = tintColor ??
        (isDark
            ? Color.lerp(theme.colorScheme.surface, const Color(0xFF151C26), 0.32)!
                .withValues(alpha: enableBlur ? 0.54 : 0.68)
            : Colors.white.withValues(alpha: enableBlur ? 0.64 : 0.80));

    final topSpecular = highlightColor != null
        ? highlightColor!.withValues(alpha: isDark ? 0.62 : 0.55)
        : (borderColor ??
            (isDark
                ? Colors.white.withValues(alpha: 0.24)
                : Colors.white.withValues(alpha: 0.92)));

    final bottomRim = highlightColor != null
        ? highlightColor!.withValues(alpha: isDark ? 0.18 : 0.20)
        : (borderColor != null
            ? borderColor!.withValues(alpha: 0.45)
            : (isDark
                ? Colors.white.withValues(alpha: 0.055)
                : theme.dividerColor.withValues(alpha: 0.65)));

    Widget glassBody = CustomPaint(
      foregroundPainter: _GlassSpecularBorderPainter(
        borderRadius: borderRadius,
        topColor: topSpecular,
        bottomColor: bottomRim,
        strokeWidth: highlightColor != null ? 1.2 : borderWidth,
        isDark: isDark,
      ),
      child: Container(
        padding: padding,
        decoration: BoxDecoration(
          color: baseSurface,
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: isDark
                ? [
                    Colors.white.withValues(alpha: 0.10),
                    Colors.white.withValues(alpha: 0.028),
                    Colors.white.withValues(alpha: 0.008),
                  ]
                : [
                    Colors.white.withValues(alpha: 0.55),
                    Colors.white.withValues(alpha: 0.18),
                    Colors.white.withValues(alpha: 0.05),
                  ],
            stops: const [0.0, 0.45, 1.0],
          ),
          borderRadius: borderRadius,
        ),
        child: child,
      ),
    );

    if (enableBlur) {
      final filter = ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma);
      final inGroup = BackdropGroup.of(context) != null;
      glassBody = ClipRRect(
        borderRadius: borderRadius,
        child: inGroup
            ? BackdropFilter.grouped(filter: filter, child: glassBody)
            : BackdropFilter(filter: filter, child: glassBody),
      );
    }

    if (!showShadow && margin == null) {
      return glassBody;
    }

    return Container(
      margin: margin,
      decoration: showShadow
          ? BoxDecoration(
              borderRadius: borderRadius,
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: isDark ? 0.36 : 0.07),
                  blurRadius: 20,
                  spreadRadius: -4,
                  offset: const Offset(0, 8),
                ),
                if (highlightColor != null && isDark)
                  BoxShadow(
                    color: highlightColor!.withValues(alpha: 0.12),
                    blurRadius: 16,
                    spreadRadius: -4,
                    offset: const Offset(0, 2),
                  ),
              ],
            )
          : null,
      child: glassBody,
    );
  }
}

class _GlassSpecularBorderPainter extends CustomPainter {
  final BorderRadius borderRadius;
  final Color topColor;
  final Color bottomColor;
  final double strokeWidth;
  final bool isDark;

  const _GlassSpecularBorderPainter({
    required this.borderRadius,
    required this.topColor,
    required this.bottomColor,
    required this.strokeWidth,
    required this.isDark,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final inset = strokeWidth * 0.5;
    final rrect = borderRadius
        .resolve(TextDirection.ltr)
        .toRRect(rect)
        .deflate(inset);

    // 1. Directional 1px specular border (bright top catch -> soft bottom rim)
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
        stops: const [0.0, 0.38, 1.0],
      ).createShader(rect);

    canvas.drawRRect(rrect, borderPaint);

    // 2. Subtle top-edge inner specular catch line (iOS glass rim highlight)
    final topRadius = borderRadius.topLeft.x.clamp(4.0, size.width * 0.35);
    final lineLeft = topRadius;
    final lineRight = size.width - topRadius;
    if (lineRight - lineLeft > 12) {
      final highlightPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.8
        ..shader = LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: [
            Colors.transparent,
            Colors.white.withValues(alpha: isDark ? 0.20 : 0.70),
            Colors.transparent,
          ],
        ).createShader(Rect.fromLTWH(lineLeft, 0, lineRight - lineLeft, 2));

      canvas.drawLine(
        Offset(lineLeft, strokeWidth + 0.4),
        Offset(lineRight, strokeWidth + 0.4),
        highlightPaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _GlassSpecularBorderPainter oldDelegate) {
    return oldDelegate.borderRadius != borderRadius ||
        oldDelegate.topColor != topColor ||
        oldDelegate.bottomColor != bottomColor ||
        oldDelegate.strokeWidth != strokeWidth ||
        oldDelegate.isDark != isDark;
  }
}

/// Springy modal bottom sheet helper using Emil's crisp ease-out curve.
Future<T?> showSpringModalSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool isScrollControlled = true,
  bool useSafeArea = true,
}) {
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: isScrollControlled,
    useSafeArea: useSafeArea,
    backgroundColor: Colors.transparent,
    sheetAnimationStyle: AnimationStyle(
      duration: const Duration(milliseconds: 260),
      reverseDuration: const Duration(milliseconds: 190),
      curve: const Cubic(0.23, 1.0, 0.32, 1.0),
      reverseCurve: Curves.easeOutCubic,
    ),
    builder: builder,
  );
}
