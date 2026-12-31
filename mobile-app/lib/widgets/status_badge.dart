import 'package:flutter/material.dart';

import '../models/deck_models.dart';
import '../theme/coredeck_theme.dart';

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
    if (ms < 60) return QoveSemanticColors.good; // Muted Sage Green (#8FB573)
    if (ms <= 150) return QoveSemanticColors.moderate; // Warm Sand Amber (#D9A773)
    return QoveSemanticColors.danger; // Muted Terracotta Red (#D16969)
  }

  static Color latencyBgFor(int ms) {
    if (ms < 60) return QoveSemanticColors.goodBg;
    if (ms <= 150) return QoveSemanticColors.moderateBg;
    return QoveSemanticColors.dangerBg;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ms = status.latencyMs;

    final Color dotColor;
    final Color primaryTextColor;

    if (isConnecting) {
      dotColor = QoveSemanticColors.moderate;
      primaryTextColor = QoveSemanticColors.moderate;
    } else if (status.isOnline) {
      final latColor = ms != null ? latencyColorFor(ms) : QoveSemanticColors.good;
      dotColor = latColor;
      primaryTextColor = latColor;
    } else {
      dotColor = QoveSemanticColors.muted;
      primaryTextColor = theme.colorScheme.secondary;
    }

    final modeText = isConnecting ? 'CONNECTING' : status.compactModeLabel;
    final showLatency = !isConnecting && status.isOnline && ms != null;

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 6,
              height: 6,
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
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.2,
                        color: primaryTextColor,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    if (showLatency)
                      TextSpan(
                        text: ' · ${ms}ms',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: dotColor,
                          fontFeatures: const [FontFeature.tabularFigures()],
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
