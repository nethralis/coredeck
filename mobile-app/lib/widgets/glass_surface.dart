import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../core/ui_style_prefs.dart';

/// Lightweight Dark Glass / Classic surface container.
/// Uses subtle translucent layered surfaces + crisp specular 1px top/edge border for 60 FPS
/// battery-friendly glass aesthetics, with optional true BackdropFilter on modals/navbars.
class GlassSurface extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final BorderRadius borderRadius;
  final bool enableBlur;
  final double blurSigma;
  final Color? borderColor;
  final Color? tintColor;

  const GlassSurface({
    super.key,
    required this.child,
    this.padding,
    this.margin,
    this.borderRadius = const BorderRadius.all(Radius.circular(16)),
    this.enableBlur = false,
    this.blurSigma = 14.0,
    this.borderColor,
    this.tintColor,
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
            color: borderColor ?? theme.dividerColor.withValues(alpha: isDark ? 0.72 : 0.85),
            width: 0.9,
          ),
        ),
        child: child,
      );
    }

    final baseSurface = tintColor ??
        (isDark
            ? theme.colorScheme.surface.withValues(alpha: enableBlur ? 0.76 : 0.86)
            : theme.colorScheme.surface.withValues(alpha: 0.90));

    final specularBorder = borderColor ??
        (isDark
            ? Colors.white.withValues(alpha: 0.10)
            : theme.dividerColor.withValues(alpha: 0.90));

    final inner = Container(
      padding: padding,
      decoration: BoxDecoration(
        color: baseSurface,
        gradient: isDark
            ? LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Colors.white.withValues(alpha: 0.05),
                  Colors.white.withValues(alpha: 0.01),
                ],
              )
            : null,
        borderRadius: borderRadius,
        border: Border.all(color: specularBorder, width: 0.95),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.34 : 0.06),
            blurRadius: 18,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: child,
    );

    if (!enableBlur) {
      return Container(margin: margin, child: inner);
    }

    return Container(
      margin: margin,
      child: ClipRRect(
        borderRadius: borderRadius,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
          child: inner,
        ),
      ),
    );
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
