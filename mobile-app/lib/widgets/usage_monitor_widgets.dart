import 'package:flutter/material.dart';

import '../theme/coredeck_theme.dart';
import 'glass_surface.dart';

/// Usage Monitor Stat Metric Card (Double-Bezel, 0% Idle CPU, Locked 120 FPS):
/// - Small muted label + semantic dot on top.
/// - Large bold tabular number in muted semantic color + small inline unit beside it.
/// - Slim 6px rounded pill progress bar (#D9A773 or semantic) on #2E2D2B track.
/// - Compact secondary metadata line below.
class UsageStatMetricCard extends StatelessWidget {
  final String label;
  final String valueText;
  final String unitText;
  final String secondaryValue;
  final double progress;
  final Color semanticColor;
  final Color? barColor;

  const UsageStatMetricCard({
    super.key,
    required this.label,
    required this.valueText,
    required this.unitText,
    required this.secondaryValue,
    required this.progress,
    required this.semanticColor,
    this.barColor,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.secondary;
    final clamped = progress.clamp(0.0, 1.0);

    return GlassSurface(
      borderRadius: BorderRadius.circular(18),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            children: [
              Container(
                width: 6.5,
                height: 6.5,
                decoration: BoxDecoration(
                  color: semanticColor,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    color: muted,
                  ),
                ),
              ),
            ],
          ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Flexible(
                child: Text(
                  valueText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 23,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.7,
                    color: semanticColor,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              if (unitText.isNotEmpty) ...[
                const SizedBox(width: 3),
                Text(
                  unitText,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    color: muted,
                  ),
                ),
              ],
            ],
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              SlimMetricBarTrack(
                fraction: clamped,
                fillColor: barColor ?? QoveSemanticColors.moderate,
              ),
              const SizedBox(height: 5),
              Text(
                secondaryValue,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10.5,
                  color: muted,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Slim 6px rounded pill progress bar on elevated Warm Charcoal track (#2E2D2B).
class SlimMetricBarTrack extends StatelessWidget {
  final double fraction;
  final Color fillColor;
  final double height;

  const SlimMetricBarTrack({
    super.key,
    required this.fraction,
    this.fillColor = QoveSemanticColors.moderate,
    this.height = 6.0,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final trackColor = isDark ? QoveSemanticColors.track : const Color(0xFFE5E1D8);
    final clamped = fraction.clamp(0.0, 1.0);

    return ClipRRect(
      borderRadius: BorderRadius.circular(999),
      child: Container(
        height: height,
        width: double.infinity,
        color: trackColor,
        alignment: Alignment.centerLeft,
        child: FractionallySizedBox(
          widthFactor: clamped > 0.0 ? clamped.clamp(0.02, 1.0) : 0.0,
          child: Container(
            height: height,
            decoration: BoxDecoration(
              color: fillColor,
              borderRadius: BorderRadius.circular(999),
            ),
          ),
        ),
      ),
    );
  }
}

/// Labeled Slim 6px Progress Row (title left + tabular value right + 6px pill bar).
class SlimProgressMetricRow extends StatelessWidget {
  final String title;
  final String valueLabel;
  final double fraction;
  final Color fillColor;

  const SlimProgressMetricRow({
    super.key,
    required this.title,
    required this.valueLabel,
    required this.fraction,
    this.fillColor = QoveSemanticColors.moderate,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: theme.colorScheme.secondary,
                ),
              ),
            ),
            Text(
              valueLabel,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: theme.colorScheme.onSurface,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        SlimMetricBarTrack(fraction: fraction, fillColor: fillColor),
      ],
    );
  }
}

class UsageSegmentEntry {
  final String label;
  final String valueText;
  final double weight;
  final Color color;

  const UsageSegmentEntry({
    required this.label,
    required this.valueText,
    required this.weight,
    required this.color,
  });
}

/// Usage Monitor Segmented Multi-Metric Bar + 2-Column Legend (8x8px rounded squares + bold right values).
class SegmentedResourceBreakdownCard extends StatelessWidget {
  final String title;
  final String trailingSummary;
  final List<UsageSegmentEntry> entries;

  const SegmentedResourceBreakdownCard({
    super.key,
    required this.title,
    required this.trailingSummary,
    required this.entries,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final muted = theme.colorScheme.secondary;
    final trackColor = isDark ? QoveSemanticColors.track : const Color(0xFFE5E1D8);

    final totalWeight = entries.fold<double>(
      0.0,
      (sum, e) => sum + (e.weight > 0.04 ? e.weight : 0.04),
    );

    final rows = <List<UsageSegmentEntry>>[];
    for (int i = 0; i < entries.length; i += 2) {
      rows.add(entries.sublist(i, i + 2 > entries.length ? entries.length : i + 2));
    }

    return GlassSurface(
      borderRadius: BorderRadius.circular(20),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Text(
                trailingSummary,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: muted,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          // 8px rounded segmented multi-metric bar
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: Container(
              height: 8,
              color: trackColor,
              child: Row(
                children: [
                  for (int i = 0; i < entries.length; i++) ...[
                    if (i > 0)
                      Container(
                        width: 2,
                        color: theme.scaffoldBackgroundColor,
                      ),
                    Expanded(
                      flex: ((entries[i].weight > 0.04 ? entries[i].weight : 0.04) /
                              (totalWeight > 0 ? totalWeight : 1.0) *
                              1000)
                          .round()
                          .clamp(25, 1000),
                      child: Container(color: entries[i].color),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          // 2-Column Legend (8x8px muted square + label + right-aligned bold tabular value)
          for (int r = 0; r < rows.length; r++) ...[
            if (r > 0) const SizedBox(height: 8),
            Row(
              children: [
                for (int c = 0; c < rows[r].length; c++) ...[
                  if (c > 0) const SizedBox(width: 14),
                  Expanded(
                    child: Row(
                      children: [
                        Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            color: rows[r][c].color,
                            borderRadius: BorderRadius.circular(2.5),
                          ),
                        ),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            rows[r][c].label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11.5, color: muted),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          rows[r][c].valueText,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: theme.colorScheme.onSurface,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                if (rows[r].length == 1) const Expanded(child: SizedBox()),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
