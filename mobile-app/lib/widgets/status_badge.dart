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

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final accent = theme.colorScheme.primary;

    final Color dotColor;
    final Color borderColor;
    final Color bgColor;
    final Color textColor;

    if (isConnecting) {
      dotColor = const Color(0xFFF59E0B);
      borderColor = dotColor.withValues(alpha: 0.35);
      bgColor = dotColor.withValues(alpha: isDark ? 0.12 : 0.10);
      textColor = isDark ? const Color(0xFFFCD34D) : const Color(0xFFB45309);
    } else if (status.isOnline) {
      dotColor = accent;
      borderColor = accent.withValues(alpha: 0.40);
      bgColor = accent.withValues(alpha: isDark ? 0.14 : 0.10);
      textColor = accent;
    } else {
      dotColor = isDark ? const Color(0xFF64748B) : const Color(0xFF94A3B8);
      borderColor = theme.dividerColor;
      bgColor = theme.colorScheme.surface;
      textColor = theme.colorScheme.secondary;
    }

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
            Text(
              isConnecting ? 'CONNECTING...' : status.badgeLabel,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.4,
                color: textColor,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
