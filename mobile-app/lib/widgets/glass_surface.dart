import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/ui_style_prefs.dart';
import '../core/wallpaper_prefs.dart';
import '../theme/coredeck_theme.dart';

/// Ambient backdrop rendered behind Scaffolds.
/// - In Matte mode (default): solid Warm Charcoal Matte with an ultra-subtle overhead
///   physical studio light falloff (zero neon, 0% scroll cost).
/// - In Glass mode: deep studio radial light pools wrapped in [RepaintBoundary].
class CoreDeckAmbientBackdrop extends StatelessWidget {
  final AppThemePreset preset;

  const CoreDeckAmbientBackdrop({
    super.key,
    required this.preset,
  });

  @override
  Widget build(BuildContext context) {
    final meta = CoreDeckTheme.metaFor(preset);
    final isMatte = UiStyleController.instance.isMatte;
    return RepaintBoundary(
      child: CustomPaint(
        isComplex: true,
        willChange: false,
        painter: _AmbientDepthPainter(
          preset: preset,
          meta: meta,
          isMatte: isMatte,
        ),
        child: const SizedBox.expand(),
      ),
    );
  }
}

class _AmbientDepthPainter extends CustomPainter {
  final AppThemePreset preset;
  final AppThemeMeta meta;
  final bool isMatte;

  const _AmbientDepthPainter({
    required this.preset,
    required this.meta,
    required this.isMatte,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final isDark = meta.isDark;

    if (isMatte) {
      canvas.drawRect(rect, Paint()..color = meta.bg);
      if (isDark) {
        final topCenter = Offset(size.width * 0.5, -size.height * 0.08);
        final topRadius = math.max(size.width, size.height) * 0.72;
        canvas.drawCircle(
          topCenter,
          topRadius,
          Paint()
            ..shader = RadialGradient(
              colors: [
                meta.primary.withValues(alpha: 0.045),
                const Color(0xFFFFF7EB).withValues(alpha: 0.015),
                Colors.transparent,
              ],
              stops: const [0.0, 0.55, 1.0],
            ).createShader(
              Rect.fromCircle(center: topCenter, radius: topRadius),
            ),
        );
      }
      return;
    }

    final Color baseTop;
    final Color baseBottom;
    final Color poolTopLeft;
    final double poolTopLeftAlpha;
    final Color poolMidRight;
    final double poolMidRightAlpha;
    final Color poolBottomLeft;
    final double poolBottomLeftAlpha;

    switch (preset) {
      case AppThemePreset.charcoal:
        baseTop = const Color(0xFF1A1918);
        baseBottom = const Color(0xFF121110);
        poolTopLeft = meta.primary;
        poolTopLeftAlpha = 0.16;
        poolMidRight = const Color(0xFF8F887E);
        poolMidRightAlpha = 0.10;
        poolBottomLeft = const Color(0xFF5A544B);
        poolBottomLeftAlpha = 0.08;
      case AppThemePreset.dark:
        baseTop = const Color(0xFF06090E);
        baseBottom = const Color(0xFF04060A);
        poolTopLeft = meta.primary;
        poolTopLeftAlpha = 0.22;
        poolMidRight = const Color(0xFF7FA1C3);
        poolMidRightAlpha = 0.12;
        poolBottomLeft = const Color(0xFF64748B);
        poolBottomLeftAlpha = 0.10;
      case AppThemePreset.galaxy:
        baseTop = const Color(0xFF060412);
        baseBottom = const Color(0xFF03020B);
        poolTopLeft = meta.primary;
        poolTopLeftAlpha = 0.26;
        poolMidRight = meta.tertiary;
        poolMidRightAlpha = 0.16;
        poolBottomLeft = const Color(0xFF6366F1);
        poolBottomLeftAlpha = 0.11;
      case AppThemePreset.slate:
        baseTop = const Color(0xFF0A0D13);
        baseBottom = const Color(0xFF06080D);
        poolTopLeft = const Color(0xFF94A3B8);
        poolTopLeftAlpha = 0.19;
        poolMidRight = meta.primary;
        poolMidRightAlpha = 0.12;
        poolBottomLeft = const Color(0xFF64748B);
        poolBottomLeftAlpha = 0.10;
      case AppThemePreset.monochrome:
        baseTop = const Color(0xFF040507);
        baseBottom = const Color(0xFF000000);
        poolTopLeft = const Color(0xFFFFFFFF);
        poolTopLeftAlpha = 0.13;
        poolMidRight = const Color(0xFFD4D4D8);
        poolMidRightAlpha = 0.08;
        poolBottomLeft = const Color(0xFFA1A1AA);
        poolBottomLeftAlpha = 0.06;
      case AppThemePreset.light:
        baseTop = const Color(0xFFF5F4F0);
        baseBottom = const Color(0xFFEBE8E0);
        poolTopLeft = meta.primary;
        poolTopLeftAlpha = 0.12;
        poolMidRight = const Color(0xFFD9A773);
        poolMidRightAlpha = 0.08;
        poolBottomLeft = const Color(0xFF8F887E);
        poolBottomLeftAlpha = 0.06;
    }

    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [baseTop, baseBottom],
        ).createShader(rect),
    );

    final topLeftCenter = Offset(size.width * 0.10, size.height * 0.06);
    final topLeftRadius = size.width * 0.94;
    canvas.drawCircle(
      topLeftCenter,
      topLeftRadius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            poolTopLeft.withValues(alpha: poolTopLeftAlpha),
            poolTopLeft.withValues(alpha: poolTopLeftAlpha * 0.34),
            Colors.transparent,
          ],
          stops: const [0.0, 0.46, 1.0],
        ).createShader(
          Rect.fromCircle(center: topLeftCenter, radius: topLeftRadius),
        ),
    );

    final midRightCenter = Offset(size.width * 0.94, size.height * 0.42);
    final midRightRadius = size.width * 0.84;
    canvas.drawCircle(
      midRightCenter,
      midRightRadius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            poolMidRight.withValues(alpha: poolMidRightAlpha),
            poolMidRight.withValues(alpha: poolMidRightAlpha * 0.30),
            Colors.transparent,
          ],
          stops: const [0.0, 0.50, 1.0],
        ).createShader(
          Rect.fromCircle(center: midRightCenter, radius: midRightRadius),
        ),
    );

    final bottomLeftCenter = Offset(size.width * 0.24, size.height * 0.90);
    final bottomLeftRadius = size.width * 0.80;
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

    if (isDark) {
      canvas.drawRect(
        rect,
        Paint()
          ..shader = RadialGradient(
            center: const Alignment(0, -0.18),
            radius: 1.18,
            colors: [
              Colors.transparent,
              Colors.black.withValues(alpha: 0.32),
            ],
            stops: const [0.60, 1.0],
          ).createShader(rect),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _AmbientDepthPainter oldDelegate) {
    return oldDelegate.preset != preset || oldDelegate.isMatte != isMatte;
  }
}

/// Feathered AppBar backdrop wrapped in [RepaintBoundary] for locked 120 FPS scrolling.
/// - In Matte mode (no wallpaper): zero-boxy feathered Warm Charcoal gradient curtain.
/// - In Glass / Wallpaper mode: feathered vertical [ShaderMask] (`BlendMode.dstIn`) blur curtain.
class CoreDeckFrostedAppBarBackground extends StatelessWidget {
  final double blurSigma;
  final bool feathered;
  final double curtainHeight;

  const CoreDeckFrostedAppBarBackground({
    super.key,
    this.blurSigma = 16.0,
    this.feathered = false,
    this.curtainHeight = 112.0,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final curtainTint = theme.scaffoldBackgroundColor;

    if (feathered) {
      return IgnorePointer(
        child: RepaintBoundary(
          child: OverflowBox(
            alignment: Alignment.topCenter,
            minHeight: curtainHeight,
            maxHeight: curtainHeight,
            child: SizedBox(
              height: curtainHeight,
              width: double.infinity,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      curtainTint,
                      curtainTint.withValues(alpha: 0.98),
                      curtainTint.withValues(alpha: 0.0),
                    ],
                    stops: const [0.0, 0.72, 1.0],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return RepaintBoundary(
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: curtainTint,
          border: Border(
            bottom: BorderSide(
              color: theme.dividerColor.withValues(alpha: 0.45),
              width: 0.75,
            ),
          ),
        ),
      ),
    );
  }
}

/// Machined Double-Bezel Matte / Glass / Classic surface container optimized for locked 120 FPS.
///
/// - **Matte (Default):** Physical Double-Bezel! Recessed outer shell (`#151413`) + raised inner
///   matte plate (`#2C2A28 → #262523 → #22211F`) with bright top catch-light, directional rim,
///   and soft ambient shadow below — zero blur cost, locked 120 FPS.
/// - **Glass (Optional):** Multi-stop translucent smoked glass + directional specular rim.
/// - **Classic (Optional):** Flat single-border matte card.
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
  final bool elevated;

  const GlassSurface({
    super.key,
    required this.child,
    this.padding,
    this.margin,
    this.borderRadius = const BorderRadius.all(Radius.circular(20)),
    this.enableBlur = false,
    this.blurSigma = 16.0,
    this.borderColor,
    this.tintColor,
    this.highlightColor,
    this.showShadow = true,
    this.borderWidth = 1.0,
    this.elevated = false,
  });

  BorderRadius _deflateRadius(BorderRadius outer, double delta) {
    Radius shrink(Radius r) => Radius.elliptical(
          math.max(4.0, r.x - delta),
          math.max(4.0, r.y - delta),
        );
    return BorderRadius.only(
      topLeft: shrink(outer.topLeft),
      topRight: shrink(outer.topRight),
      bottomLeft: shrink(outer.bottomLeft),
      bottomRight: shrink(outer.bottomRight),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final uiStyle = UiStyleController.instance.style;
    final hasWallpaper = WallpaperPrefs.notifier.value.hasActiveWallpaper;

    if (uiStyle != AppUiStyle.classic) {
      final bezelInset = borderRadius.topLeft.x >= 22 ? 2.5 : 2.0;
      final innerRadius = _deflateRadius(borderRadius, bezelInset);
      final wellColor = CoreDeckTheme.bezelWellFor(theme.scaffoldBackgroundColor, isDark);
      final baseSurface = tintColor ??
          (elevated ? theme.colorScheme.surfaceContainerHigh : theme.colorScheme.surface);
      final effectiveMid = hasWallpaper && tintColor == null
          ? baseSurface.withValues(alpha: isDark ? 0.92 : 0.94)
          : baseSurface;
      final plateTop = isDark
          ? Color.lerp(effectiveMid, const Color(0xFFFFF7EB), 0.032)!
          : Colors.white;
      final plateBot = isDark
          ? Color.lerp(effectiveMid, Colors.black, 0.06)!
          : Color.lerp(effectiveMid, const Color(0xFFE5E1D8), 0.25)!;

      final outerBorderColor = highlightColor != null
          ? highlightColor!.withValues(alpha: isDark ? 0.36 : 0.32)
          : (borderColor != null
              ? borderColor!.withValues(alpha: 0.42)
              : (isDark
                  ? const Color(0xFFEDE6DA).withValues(alpha: 0.06)
                  : Colors.black.withValues(alpha: 0.06)));

      final innerTopRim = highlightColor != null
          ? highlightColor!.withValues(alpha: isDark ? 0.55 : 0.48)
          : (borderColor ??
              (isDark
                  ? const Color(0xFFFFF7EB).withValues(alpha: 0.11)
                  : Colors.white));
      final innerBotRim = highlightColor != null
          ? highlightColor!.withValues(alpha: 0.16)
          : (isDark
              ? const Color(0xFFEDE6DA).withValues(alpha: 0.035)
              : Colors.black.withValues(alpha: 0.08));
      final catchLight = highlightColor != null
          ? highlightColor!.withValues(alpha: isDark ? 0.30 : 0.26)
          : (isDark
              ? const Color(0xFFFFF7EB).withValues(alpha: 0.14)
              : const Color(0xFFFFF7EB).withValues(alpha: 0.88));

      return Container(
        margin: margin,
        padding: EdgeInsets.all(bezelInset),
        decoration: BoxDecoration(
          color: hasWallpaper ? wellColor.withValues(alpha: 0.88) : wellColor,
          borderRadius: borderRadius,
          border: Border.all(color: outerBorderColor, width: 0.85),
          boxShadow: showShadow
              ? [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: isDark ? 0.16 : 0.05),
                    blurRadius: 6,
                    spreadRadius: -1,
                    offset: const Offset(0, 2),
                  ),
                ]
              : null,
        ),
        child: CustomPaint(
          foregroundPainter: _GlassSpecularBorderPainter(
            borderRadius: innerRadius,
            topColor: innerTopRim,
            bottomColor: innerBotRim,
            catchLightColor: catchLight,
            strokeWidth: highlightColor != null ? 1.15 : borderWidth,
            isDark: isDark,
          ),
          child: Container(
            padding: padding,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [plateTop, effectiveMid, plateBot],
                stops: const [0.0, 0.46, 1.0],
              ),
              borderRadius: innerRadius,
            ),
            child: Material(
              type: MaterialType.transparency,
              child: child,
            ),
          ),
        ),
      );
    }

    final classicRadius = borderRadius == const BorderRadius.all(Radius.circular(20))
        ? const BorderRadius.all(Radius.circular(14))
        : borderRadius;
    return Container(
      margin: margin,
      padding: padding,
      decoration: BoxDecoration(
        color: tintColor ??
            (hasWallpaper
                ? theme.colorScheme.surface.withValues(alpha: isDark ? 0.86 : 0.90)
                : theme.colorScheme.surface),
        borderRadius: classicRadius,
        border: Border.all(
          color: borderColor ??
              highlightColor ??
              theme.dividerColor.withValues(alpha: isDark ? 0.88 : 0.92),
          width: highlightColor != null ? 1.3 : 1.0,
        ),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: child,
      ),
    );
  }
}

/// Reusable recessed double-bezel input bar cradle (outer bezel + inner input child).
class DoubleBezelInputBar extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry? margin;
  final double outerRadius;

  const DoubleBezelInputBar({
    super.key,
    required this.child,
    this.margin,
    this.outerRadius = 15.0,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final wellColor = CoreDeckTheme.bezelWellFor(theme.scaffoldBackgroundColor, isDark);

    return Container(
      margin: margin,
      padding: const EdgeInsets.all(3.0),
      decoration: BoxDecoration(
        color: wellColor,
        borderRadius: BorderRadius.circular(outerRadius),
        border: Border.all(
          color: isDark
              ? const Color(0xFFEDE6DA).withValues(alpha: 0.07)
              : Colors.black.withValues(alpha: 0.08),
          width: 0.9,
        ),
      ),
      child: child,
    );
  }
}

class _GlassSpecularBorderPainter extends CustomPainter {
  final BorderRadius borderRadius;
  final Color topColor;
  final Color bottomColor;
  final Color catchLightColor;
  final double strokeWidth;
  final bool isDark;

  const _GlassSpecularBorderPainter({
    required this.borderRadius,
    required this.topColor,
    required this.bottomColor,
    required this.catchLightColor,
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

    final topRadius = borderRadius.topLeft.x.clamp(4.0, size.width * 0.35);
    final lineLeft = topRadius;
    final lineRight = size.width - topRadius;
    if (lineRight - lineLeft > 12) {
      final highlightPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.9
        ..shader = LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: [
            Colors.transparent,
            catchLightColor,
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
        oldDelegate.catchLightColor != catchLightColor ||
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
    barrierColor: const Color.fromRGBO(12, 11, 10, 0.64),
    sheetAnimationStyle: AnimationStyle(
      duration: const Duration(milliseconds: 250),
      reverseDuration: const Duration(milliseconds: 185),
      curve: const Cubic(0.23, 1.0, 0.32, 1.0),
      reverseCurve: Curves.easeOutCubic,
    ),
    builder: builder,
  );
}
