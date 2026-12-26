import 'package:flutter/material.dart';

import '../models/deck_models.dart';

class StatusBadge extends StatelessWidget {
  final ConnectionStatusSnapshot status;
  final bool isConnecting;
  final VoidCallback? onTap;

  const StatusBadge({
    super.key,
    required this.status,
    required this.isConnecting,
    this.onTap,
  });

  static Color latencyColorFor(int ms) {
    if (ms < 60) return const Color(0xFF10B981); // Green: snappy LAN/USB
    if (ms <= 150) return const Color(0xFFF59E0B); // Yellow/Amber: moderate
    return const Color(0xFFEF4444); // Red: high latency
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final accent = theme.colorScheme.primary;
    final ms = status.latencyMs;

    final Color dotColor;
    final Color borderColor;
    final Color bgColor;
    final Color primaryTextColor;

    if (isConnecting) {
      dotColor = const Color(0xFFF59E0B);
      borderColor = dotColor.withValues(alpha: 0.35);
      bgColor = dotColor.withValues(alpha: isDark ? 0.12 : 0.10);
      primaryTextColor = isDark ? const Color(0xFFFCD34D) : const Color(0xFFB45309);
    } else if (status.isOnline) {
      final latColor = ms != null ? latencyColorFor(ms) : accent;
      dotColor = latColor;
      borderColor = latColor.withValues(alpha: 0.42);
      bgColor = latColor.withValues(alpha: isDark ? 0.14 : 0.10);
      primaryTextColor = accent;
    } else {
      dotColor = isDark ? const Color(0xFF64748B) : const Color(0xFF94A3B8);
      borderColor = theme.dividerColor;
      bgColor = theme.colorScheme.surface;
      primaryTextColor = theme.colorScheme.secondary;
    }

    final modeText = isConnecting ? 'CONNECTING' : status.compactModeLabel;
    final showLatency = !isConnecting && status.isOnline && ms != null;

    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: borderColor, width: 1),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                color: dotColor,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: modeText,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.35,
                        color: primaryTextColor,
                      ),
                    ),
                    if (showLatency)
                      TextSpan(
                        text: ' · ${ms}ms',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: dotColor,
                        ),
                      ),
                  ],
                ),
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
