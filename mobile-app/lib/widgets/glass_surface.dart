import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../core/ui_style_prefs.dart';
import '../core/wallpaper_prefs.dart';
import '../theme/coredeck_theme.dart';

/// Deep obsidian / soft-luminous ambient depth backdrop rendered behind transparent
/// Scaffolds when Glass UI style is active.
/// Wrapped in [RepaintBoundary] so the static studio light pools rasterize once and
/// cost 0% idle/scroll CPU/GPU while giving glass cards and frosted chrome rich depth.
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
        isComplex: true,
        willChange: false,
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
        baseTop = const Color(0xFF06090E);
        baseBottom = const Color(0xFF04060A);
        poolTopLeft = meta.primary;
        poolTopLeftAlpha = 0.22;
        poolMidRight = const Color(0xFF38BDF8);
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
        baseTop = const Color(0xFFEDF2F8);
        baseBottom = const Color(0xFFE4EBF5);
        poolTopLeft = meta.primary;
        poolTopLeftAlpha = 0.14;
        poolMidRight = const Color(0xFF818CF8);
        poolMidRightAlpha = 0.10;
        poolBottomLeft = const Color(0xFF38BDF8);
        poolBottomLeftAlpha = 0.09;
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
    return oldDelegate.preset != preset;
  }
}

/// Static frosted AppBar backdrop wrapped in [RepaintBoundary] for locked 120 FPS scrolling.
/// When [feathered] is true (default for main Deck header), renders a seamless vertical
/// [ShaderMask] (`BlendMode.dstIn`) blur curtain (zero hard bottom cut line / zero box)
/// mirroring the bottom floating pill navigation bar.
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
    final isDark = theme.brightness == Brightness.dark;
    final hasWallpaper = WallpaperPrefs.notifier.value.hasActiveWallpaper;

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
              child: ShaderMask(
                key: const ValueKey('coredeck_top_feathered_blur_curtain'),
                blendMode: BlendMode.dstIn,
                shaderCallback: (Rect bounds) => const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Colors.white,
                    Color(0xEBFFFFFF),
                    Color(0x6BFFFFFF),
                    Colors.transparent,
                  ],
                  stops: [0.0, 0.48, 0.78, 1.0],
                ).createShader(bounds),
                child: ClipRect(
                  child: BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: isDark
                              ? [
                                  const Color(0xFF080B12).withValues(
                                    alpha: hasWallpaper ? 0.76 : 0.86,
                                  ),
                                  const Color(0xFF080B12).withValues(
                                    alpha: hasWallpaper ? 0.48 : 0.56,
                                  ),
                                  const Color(0xFF080B12).withValues(alpha: 0.0),
                                ]
                              : [
                                  Colors.white.withValues(alpha: hasWallpaper ? 0.80 : 0.90),
                                  Colors.white.withValues(alpha: hasWallpaper ? 0.52 : 0.62),
                                  Colors.white.withValues(alpha: 0.0),
                                ],
                          stops: const [0.0, 0.54, 1.0],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return RepaintBoundary(
      child: ClipRect(
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: isDark
                    ? [
                        const Color(0xFF070B12).withValues(alpha: hasWallpaper ? 0.52 : 0.72),
                        const Color(0xFF0A0F18).withValues(alpha: hasWallpaper ? 0.34 : 0.54),
                      ]
                    : [
                        Colors.white.withValues(alpha: hasWallpaper ? 0.68 : 0.82),
                        Colors.white.withValues(alpha: hasWallpaper ? 0.50 : 0.66),
                      ],
              ),
              border: Border(
                bottom: BorderSide(
                  color: isDark
                      ? Colors.white.withValues(alpha: hasWallpaper ? 0.12 : 0.09)
                      : Colors.white.withValues(alpha: 0.82),
                  width: 0.8,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Frosted Dark Glass / Classic surface container optimized for locked 120 FPS.
///
/// Performance contract:
/// - [enableBlur] defaults to `false` so scrolling list/grid items NEVER run
///   per-item [BackdropFilter] passes. Instead, scrolling glass cards render a
///   multi-stop translucent smoked glass tint + crisp 1px directional specular top/edge
///   highlight + soft elevation shadow so custom HD wallpapers & ambient depth glow
///   through smoothly at 120 FPS.
/// - Set [enableBlur] to `true` ONLY on static chrome (floating navbar, AppBar,
///   modal sheets, popovers), which automatically wraps the blur in [RepaintBoundary].
/// - In Classic mode: flat matte solid surface, crisp hairline border, zero sheen,
///   zero shadow, zero blur — unmistakable architectural contrast vs Glass mode.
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
    final hasWallpaper = WallpaperPrefs.notifier.value.hasActiveWallpaper;

    if (!isGlass) {
      final classicRadius = borderRadius == const BorderRadius.all(Radius.circular(18))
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
        child: child,
      );
    }

    final Color baseTop;
    final Color baseMid;
    final Color baseBottom;

    if (tintColor != null) {
      baseTop = Color.lerp(tintColor!, Colors.white, isDark ? 0.06 : 0.25)!;
      baseMid = tintColor!;
      baseBottom = Color.lerp(tintColor!, Colors.black, isDark ? 0.14 : 0.02)!;
    } else if (isDark) {
      final glassCore = Color.lerp(
        theme.colorScheme.surface,
        const Color(0xFF141E2D),
        0.30,
      )!;
      final topAlpha = enableBlur
          ? (hasWallpaper ? 0.44 : 0.56)
          : (hasWallpaper ? 0.50 : 0.68);
      final midAlpha = enableBlur
          ? (hasWallpaper ? 0.36 : 0.48)
          : (hasWallpaper ? 0.43 : 0.60);
      final botAlpha = enableBlur
          ? (hasWallpaper ? 0.44 : 0.54)
          : (hasWallpaper ? 0.52 : 0.70);
      baseTop = Color.lerp(glassCore, Colors.white, 0.09)!.withValues(alpha: topAlpha);
      baseMid = glassCore.withValues(alpha: midAlpha);
      baseBottom =
          Color.lerp(glassCore, const Color(0xFF06090F), 0.30)!.withValues(alpha: botAlpha);
    } else {
      final topAlpha = enableBlur
          ? (hasWallpaper ? 0.64 : 0.76)
          : (hasWallpaper ? 0.72 : 0.86);
      final midAlpha = enableBlur
          ? (hasWallpaper ? 0.52 : 0.62)
          : (hasWallpaper ? 0.62 : 0.76);
      final botAlpha = enableBlur
          ? (hasWallpaper ? 0.48 : 0.58)
          : (hasWallpaper ? 0.58 : 0.74);
      baseTop = Colors.white.withValues(alpha: topAlpha);
      baseMid = Colors.white.withValues(alpha: midAlpha);
      baseBottom = const Color(0xFFF3F6FB).withValues(alpha: botAlpha);
    }

    final topSpecular = highlightColor != null
        ? highlightColor!.withValues(alpha: isDark ? 0.72 : 0.62)
        : (borderColor ??
            (isDark
                ? Colors.white.withValues(alpha: hasWallpaper ? 0.30 : 0.25)
                : Colors.white.withValues(alpha: 0.95)));

    final bottomRim = highlightColor != null
        ? highlightColor!.withValues(alpha: isDark ? 0.22 : 0.22)
        : (borderColor != null
            ? borderColor!.withValues(alpha: 0.42)
            : (isDark
                ? Colors.white.withValues(alpha: hasWallpaper ? 0.10 : 0.06)
                : theme.dividerColor.withValues(alpha: 0.70)));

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
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [baseTop, baseMid, baseBottom],
            stops: const [0.0, 0.45, 1.0],
          ),
          borderRadius: borderRadius,
        ),
        child: child,
      ),
    );

    if (enableBlur) {
      final filter = ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma);
      glassBody = RepaintBoundary(
        child: ClipRRect(
          borderRadius: borderRadius,
          child: BackdropFilter(filter: filter, child: glassBody),
        ),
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
                  color: Colors.black.withValues(alpha: isDark ? 0.34 : 0.065),
                  blurRadius: 18,
                  spreadRadius: -4,
                  offset: const Offset(0, 7),
                ),
                if (highlightColor != null && isDark)
                  BoxShadow(
                    color: highlightColor!.withValues(alpha: 0.14),
                    blurRadius: 14,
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
        ..strokeWidth = 0.85
        ..shader = LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: [
            Colors.transparent,
            Colors.white.withValues(alpha: isDark ? 0.24 : 0.78),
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
