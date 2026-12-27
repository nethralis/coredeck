import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/auto_hide_tab_prefs.dart';

enum _DraggableHudTarget { toolbar, orb, exit, latency }

/// Interactive Settings -> Monitor UI screen with a pinned live 20:9 landscape
/// preview supporting direct drag-mapping of Toolbar, Nara Orb, Exit 'x', and
/// Latency Badge, plus size, opacity, and icon style controls.
class MonitorUiSettingsScreen extends StatefulWidget {
  const MonitorUiSettingsScreen({super.key});

  @override
  State<MonitorUiSettingsScreen> createState() =>
      _MonitorUiSettingsScreenState();
}

class _MonitorUiSettingsScreenState extends State<MonitorUiSettingsScreen> {
  bool _previewCollapsed = false;
  _DraggableHudTarget? _activeDrag;

  static String _styleLabel(MonitorIconStyle style) => switch (style) {
        MonitorIconStyle.plain => 'Polos',
        MonitorIconStyle.glassOutline => 'Outline',
        MonitorIconStyle.solidPill => 'Solid',
      };

  static String _targetLabel(_DraggableHudTarget target) => switch (target) {
        _DraggableHudTarget.toolbar => 'Toolbar',
        _DraggableHudTarget.orb => 'Nara Orb',
        _DraggableHudTarget.exit => 'Tombol Keluar',
        _DraggableHudTarget.latency => 'Badge Latensi',
      };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final muted = theme.colorScheme.secondary;
    final tabPrefs = AutoHideTabController.instance;

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Monitor UI',
          style: TextStyle(fontWeight: FontWeight.w600, fontSize: 17),
        ),
        actions: [
          TextButton(
            onPressed: () {
              HapticFeedback.selectionClick();
              tabPrefs.resetPositions();
            },
            child: const Text('Reset Posisi'),
          ),
        ],
      ),
      body: AnimatedBuilder(
        animation: tabPrefs,
        builder: (context, _) {
          return Column(
            children: [
              // Pinned live 20:9 landscape preview at the top
              Container(
                width: double.infinity,
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                decoration: BoxDecoration(
                  color: theme.scaffoldBackgroundColor,
                  border: Border(
                    bottom: BorderSide(color: theme.dividerColor, width: 1),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            _activeDrag != null
                                ? 'Menggeser ${_targetLabel(_activeDrag!)}'
                                : 'Geser elemen untuk atur posisi',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: _activeDrag != null ? accent : muted,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        _PreviewModeToggle(
                          collapsed: _previewCollapsed,
                          accent: accent,
                          onChanged: (v) {
                            HapticFeedback.selectionClick();
                            setState(() => _previewCollapsed = v);
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    _InteractiveMonitorPreview(
                      tabPrefs: tabPrefs,
                      accent: accent,
                      collapsed: _previewCollapsed,
                      activeDrag: _activeDrag,
                      onDragChanged: (target) {
                        if (_activeDrag != target) {
                          setState(() => _activeDrag = target);
                        }
                      },
                    ),
                  ],
                ),
              ),

              // Scrollable controls below
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 28),
                  children: [
                    // 1. Icon Styles
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.style_outlined,
                                    size: 18, color: accent),
                                const SizedBox(width: 8),
                                const Expanded(
                                  child: Text(
                                    'Gaya Ikon',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 14),
                            _StyleSelectorBlock(
                              label: 'Tombol Keluar (×)',
                              value: tabPrefs.exitIconStyle,
                              valueText: _styleLabel(tabPrefs.exitIconStyle),
                              accent: accent,
                              onSelected: (style) {
                                HapticFeedback.selectionClick();
                                tabPrefs.setExitIconStyle(style);
                              },
                            ),
                            const SizedBox(height: 14),
                            _StyleSelectorBlock(
                              label: 'Toolbar Monitor',
                              value: tabPrefs.toolbarIconStyle,
                              valueText: _styleLabel(tabPrefs.toolbarIconStyle),
                              accent: accent,
                              onSelected: (style) {
                                HapticFeedback.selectionClick();
                                tabPrefs.setToolbarIconStyle(style);
                              },
                            ),
                          ],
                        ),
                      ),
                    ),

                    const SizedBox(height: 12),

                    // 2. Exit Button Size & Opacity
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.close_rounded,
                                    size: 18, color: accent),
                                const SizedBox(width: 8),
                                const Expanded(
                                  child: Text(
                                    'Tombol Keluar (×)',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            _MonitorSliderRow(
                              label: 'Ukuran',
                              valueLabel: '${tabPrefs.exitBtnSize.round()} px',
                              value: tabPrefs.exitBtnSize,
                              min: AutoHideTabController.minExitBtnSize,
                              max: AutoHideTabController.maxExitBtnSize,
                              divisions: 20,
                              accent: accent,
                              muted: muted,
                              onChanged: tabPrefs.setExitBtnSize,
                            ),
                            _MonitorSliderRow(
                              label: 'Opasitas',
                              valueLabel:
                                  '${(tabPrefs.exitBtnOpacity * 100).round()}%',
                              value: tabPrefs.exitBtnOpacity,
                              min: AutoHideTabController.minExitBtnOpacity,
                              max: AutoHideTabController.maxExitBtnOpacity,
                              divisions: 15,
                              accent: accent,
                              muted: muted,
                              onChanged: tabPrefs.setExitBtnOpacity,
                            ),
                          ],
                        ),
                      ),
                    ),

                    const SizedBox(height: 12),

                    // 3. Nara Orb Size & Opacity
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.blur_circular_rounded,
                                    size: 18, color: accent),
                                const SizedBox(width: 8),
                                const Expanded(
                                  child: Text(
                                    'Nara Orb',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            _MonitorSliderRow(
                              label: 'Ukuran',
                              valueLabel: '${tabPrefs.orbSize.round()} px',
                              value: tabPrefs.orbSize,
                              min: AutoHideTabController.minOrbSize,
                              max: AutoHideTabController.maxOrbSize,
                              divisions: 28,
                              accent: accent,
                              muted: muted,
                              onChanged: tabPrefs.setOrbSize,
                            ),
                            _MonitorSliderRow(
                              label: 'Opasitas',
                              valueLabel:
                                  '${(tabPrefs.orbOpacity * 100).round()}%',
                              value: tabPrefs.orbOpacity,
                              min: AutoHideTabController.minOrbOpacity,
                              max: AutoHideTabController.maxOrbOpacity,
                              divisions: 15,
                              accent: accent,
                              muted: muted,
                              onChanged: tabPrefs.setOrbOpacity,
                            ),
                          ],
                        ),
                      ),
                    ),

                    const SizedBox(height: 12),

                    // 4. Auto-Hide Edge Tab
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.dock_rounded,
                                    size: 18, color: accent),
                                const SizedBox(width: 8),
                                const Expanded(
                                  child: Text(
                                    'Tab Auto-Hide',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            _MonitorSliderRow(
                              label: 'Tinggi',
                              valueLabel: '${tabPrefs.height.round()} px',
                              value: tabPrefs.height,
                              min: AutoHideTabController.minHeight,
                              max: AutoHideTabController.maxHeight,
                              divisions: 36,
                              accent: accent,
                              muted: muted,
                              onChanged: tabPrefs.setHeight,
                            ),
                            _MonitorSliderRow(
                              label: 'Lebar',
                              valueLabel: '${tabPrefs.width.round()} px',
                              value: tabPrefs.width,
                              min: AutoHideTabController.minWidth,
                              max: AutoHideTabController.maxWidth,
                              divisions: 8,
                              accent: accent,
                              muted: muted,
                              onChanged: tabPrefs.setWidth,
                            ),
                            _MonitorSliderRow(
                              label: 'Opasitas',
                              valueLabel:
                                  '${(tabPrefs.opacity * 100).round()}%',
                              value: tabPrefs.opacity,
                              min: AutoHideTabController.minOpacity,
                              max: AutoHideTabController.maxOpacity,
                              divisions: 15,
                              accent: accent,
                              muted: muted,
                              onChanged: tabPrefs.setOpacity,
                            ),
                          ],
                        ),
                      ),
                    ),

                    const SizedBox(height: 12),

                    // 5. Latency Badge Toggle
                    Card(
                      child: SwitchListTile(
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 4,
                        ),
                        secondary: Icon(Icons.speed_rounded,
                            size: 20, color: accent),
                        title: const Text(
                          'Badge Latensi (USB / LAN)',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        subtitle: Text(
                          'Tampilkan indikator ping di area hitam mode Fit.',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: muted),
                        ),
                        value: tabPrefs.showLatencyBadge,
                        onChanged: (v) {
                          HapticFeedback.selectionClick();
                          tabPrefs.setShowLatencyBadge(v);
                        },
                      ),
                    ),

                    const SizedBox(height: 16),

                    // Reset Buttons Row
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () {
                              HapticFeedback.selectionClick();
                              tabPrefs.resetPositions();
                            },
                            icon:
                                const Icon(Icons.my_location_rounded, size: 17),
                            label: const Text(
                              'Reset Posisi',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: FilledButton.tonalIcon(
                            onPressed: () {
                              HapticFeedback.selectionClick();
                              tabPrefs.resetDefaults();
                            },
                            icon: const Icon(Icons.restore_rounded, size: 17),
                            label: const Text(
                              'Reset Semua',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _PreviewModeToggle extends StatelessWidget {
  final bool collapsed;
  final Color accent;
  final ValueChanged<bool> onChanged;

  const _PreviewModeToggle({
    required this.collapsed,
    required this.accent,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: theme.dividerColor),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _buildChip(context, label: 'Aktif', selected: !collapsed, onTap: () => onChanged(false)),
          _buildChip(context, label: 'Auto-Hide', selected: collapsed, onTap: () => onChanged(true)),
        ],
      ),
    );
  }

  Widget _buildChip(
    BuildContext context, {
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: selected ? accent.withValues(alpha: 0.16) : Colors.transparent,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            color: selected ? accent : Theme.of(context).colorScheme.secondary,
          ),
        ),
      ),
    );
  }
}

class _InteractiveMonitorPreview extends StatelessWidget {
  final AutoHideTabController tabPrefs;
  final Color accent;
  final bool collapsed;
  final _DraggableHudTarget? activeDrag;
  final ValueChanged<_DraggableHudTarget?> onDragChanged;

  const _InteractiveMonitorPreview({
    required this.tabPrefs,
    required this.accent,
    required this.collapsed,
    required this.activeDrag,
    required this.onDragChanged,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AspectRatio(
      aspectRatio: 20 / 9,
      child: Container(
        decoration: BoxDecoration(
          color: const Color(0xFF040507),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: theme.dividerColor, width: 1.2),
        ),
        clipBehavior: Clip.antiAlias,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final w = constraints.maxWidth;
            final h = constraints.maxHeight;
            final scale = (h / 412.0).clamp(0.32, 0.72);

            // Simulated 16:9 video centered in 20:9 phone landscape
            final videoH = h;
            final videoW = (videoH * 16.0 / 9.0).clamp(0.0, w);
            final videoLeft = (w - videoW) / 2.0;
            final videoRect = Rect.fromLTWH(videoLeft, 0, videoW, videoH);

            // Safe area inset on left (punch-hole cutout)
            final punchSafeLeft = (14.0 * scale).clamp(8.0, 18.0);
            final safeScreen = Rect.fromLTRB(
              punchSafeLeft,
              4.0,
              w - 4.0,
              h - 4.0,
            );

            // Proportional sizes
            final exitSize = (tabPrefs.exitBtnSize * scale).clamp(16.0, 30.0);
            final orbSize = (tabPrefs.orbSize * scale).clamp(20.0, 40.0);
            final tabW = (tabPrefs.width * scale).clamp(5.0, 12.0);
            final tabH = (tabPrefs.height * scale).clamp(18.0, 42.0);

            // Right black bar handle center
            final rightBarW = w - videoRect.right;
            final rightHandleLeft = videoRect.right + (rightBarW - 3.0) / 2.0;

            // Toolbar position inside 16:9 video frame
            final toolbarW = collapsed ? tabW : (videoW * 0.62).clamp(112.0, 178.0);
            final toolbarH = collapsed ? tabH : 20.0;
            final tbAvailW = (videoRect.width - toolbarW - 6.0).clamp(1.0, videoRect.width);
            final tbAvailH = (videoRect.height - toolbarH - 6.0).clamp(1.0, videoRect.height);
            final tbNorm = tabPrefs.customToolbarNormPos;
            final tbLeft = collapsed
                ? (tbNorm.dx <= 0.5 ? videoRect.left : videoRect.right - tabW)
                : videoRect.left + 3.0 + tbNorm.dx * tbAvailW;
            final tbTop = videoRect.top + 3.0 + tbNorm.dy * tbAvailH;

            // Nara Orb position strictly inside 16:9 video frame
            final orbNorm = tabPrefs.customOrbNormPos ?? const Offset(0.04, 0.78);
            final orbBoxW = collapsed ? tabW : orbSize;
            final orbBoxH = collapsed ? tabH : orbSize;
            final orbAvailW = (videoRect.width - orbBoxW - 4.0).clamp(1.0, videoRect.width);
            final orbAvailH = (videoRect.height - orbBoxH - 4.0).clamp(1.0, videoRect.height);
            final orbLeft = collapsed
                ? (orbNorm.dx < 0.5 ? videoRect.left : videoRect.right - tabW)
                : videoRect.left + 2.0 + orbNorm.dx * orbAvailW;
            final orbTop = videoRect.top + 2.0 + orbNorm.dy * orbAvailH;

            // Exit 'x' position inside safe 20:9 screen
            final exitAvailW = (safeScreen.width - exitSize).clamp(1.0, safeScreen.width);
            final exitAvailH = (safeScreen.height - exitSize).clamp(1.0, safeScreen.height);
            final exitLeft = safeScreen.left + tabPrefs.customExitNormPos.dx * exitAvailW;
            final exitTop = safeScreen.top + tabPrefs.customExitNormPos.dy * exitAvailH;

            // Latency badge position inside safe 20:9 screen
            const badgeW = 46.0;
            const badgeH = 14.0;
            final latAvailW = (safeScreen.width - badgeW).clamp(1.0, safeScreen.width);
            final latAvailH = (safeScreen.height - badgeH).clamp(1.0, safeScreen.height);
            final latLeft = safeScreen.left + tabPrefs.customLatencyNormPos.dx * latAvailW;
            final latTop = safeScreen.top + tabPrefs.customLatencyNormPos.dy * latAvailH;

            return Stack(
              fit: StackFit.expand,
              children: [
                // 16:9 Simulated Desktop Video Frame
                Positioned.fromRect(
                  rect: videoRect,
                  child: Container(
                    decoration: BoxDecoration(
                      color: const Color(0xFF101520),
                      border: Border.symmetric(
                        vertical: BorderSide(
                          color: Colors.white.withValues(alpha: 0.08),
                          width: 0.8,
                        ),
                      ),
                    ),
                    child: Stack(
                      children: [
                        // Subtle desktop grid hint + bottom Windows taskbar simulation
                        Positioned(
                          left: 8,
                          right: 8,
                          bottom: 0,
                          height: 10,
                          child: Container(
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.48),
                              borderRadius: const BorderRadius.vertical(
                                top: Radius.circular(3),
                              ),
                            ),
                            child: Center(
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  for (int i = 0; i < 4; i++)
                                    Container(
                                      width: 5,
                                      height: 5,
                                      margin: const EdgeInsets.symmetric(
                                          horizontal: 2),
                                      decoration: BoxDecoration(
                                        color:
                                            Colors.white.withValues(alpha: 0.28),
                                        borderRadius: BorderRadius.circular(1.5),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                        Center(
                          child: Text(
                            '16:9 PC',
                            style: TextStyle(
                              color: Colors.white.withValues(alpha: 0.16),
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              letterSpacing: 1.0,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),

                // Simulated Left Camera Punch-Hole
                Positioned(
                  left: 5,
                  top: (h - 9) / 2,
                  child: Container(
                    width: 9,
                    height: 9,
                    decoration: BoxDecoration(
                      color: const Color(0xFF0A0C10),
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: Colors.white.withValues(alpha: 0.16),
                        width: 0.8,
                      ),
                    ),
                  ),
                ),

                // Right Black Bar: strictly 1 thin grey handle (no glow, no extra widgets)
                Positioned(
                  left: rightHandleLeft,
                  top: (h - 26) / 2,
                  child: Container(
                    width: 3,
                    height: 26,
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.34),
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                ),

                // Draggable 1: Monitor Toolbar (Expanded or Flat Auto-Hide Tab)
                Positioned(
                  left: tbLeft,
                  top: tbTop,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onPanStart: (_) {
                      HapticFeedback.selectionClick();
                      onDragChanged(_DraggableHudTarget.toolbar);
                    },
                    onPanUpdate: (d) {
                      final curX = tabPrefs.customToolbarNormPos.dx * tbAvailW + d.delta.dx;
                      final curY = tabPrefs.customToolbarNormPos.dy * tbAvailH + d.delta.dy;
                      tabPrefs.setCustomToolbarNormPos(
                        Offset(
                          (curX / tbAvailW).clamp(0.0, 1.0),
                          (curY / tbAvailH).clamp(0.0, 1.0),
                        ),
                      );
                    },
                    onPanEnd: (_) => onDragChanged(null),
                    onPanCancel: () => onDragChanged(null),
                    child: _PreviewToolbarWidget(
                      collapsed: collapsed,
                      style: tabPrefs.toolbarIconStyle,
                      tabW: tabW,
                      tabH: tabH,
                      tabOpacity: tabPrefs.opacity,
                      isLeftEdge: tbNorm.dx <= 0.5,
                      accent: accent,
                      dragging: activeDrag == _DraggableHudTarget.toolbar,
                    ),
                  ),
                ),

                // Draggable 2: Nara Orb (or collapsed edge tab)
                Positioned(
                  left: orbLeft,
                  top: orbTop,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onPanStart: (_) {
                      HapticFeedback.selectionClick();
                      onDragChanged(_DraggableHudTarget.orb);
                    },
                    onPanUpdate: (d) {
                      final base = tabPrefs.customOrbNormPos ?? const Offset(0.04, 0.78);
                      final curX = base.dx * orbAvailW + d.delta.dx;
                      final curY = base.dy * orbAvailH + d.delta.dy;
                      tabPrefs.setCustomOrbNormPos(
                        Offset(
                          (curX / orbAvailW).clamp(0.0, 1.0),
                          (curY / orbAvailH).clamp(0.0, 1.0),
                        ),
                      );
                    },
                    onPanEnd: (_) => onDragChanged(null),
                    onPanCancel: () => onDragChanged(null),
                    child: collapsed
                        ? Opacity(
                            opacity: tabPrefs.opacity,
                            child: Container(
                              width: tabW,
                              height: tabH,
                              decoration: BoxDecoration(
                                color: const Color(0xE614161B),
                                borderRadius: orbNorm.dx < 0.5
                                    ? BorderRadius.horizontal(
                                        right: Radius.circular(tabW),
                                      )
                                    : BorderRadius.horizontal(
                                        left: Radius.circular(tabW),
                                      ),
                                border: Border.all(
                                  color: activeDrag == _DraggableHudTarget.orb
                                      ? accent
                                      : Colors.white.withValues(alpha: 0.26),
                                  width: 0.9,
                                ),
                              ),
                              child: Center(
                                child: Container(
                                  width: (tabW * 0.25).clamp(1.6, 3.0),
                                  height: (tabH * 0.44).clamp(8.0, 20.0),
                                  decoration: BoxDecoration(
                                    color: accent,
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                ),
                              ),
                            ),
                          )
                        : Opacity(
                            opacity: tabPrefs.orbOpacity,
                            child: Container(
                              width: orbSize,
                              height: orbSize,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: const Color(0xFF141B24),
                                border: Border.all(
                                  color: activeDrag == _DraggableHudTarget.orb
                                      ? Colors.white
                                      : accent.withValues(alpha: 0.85),
                                  width: activeDrag == _DraggableHudTarget.orb
                                      ? 1.6
                                      : 1.2,
                                ),
                              ),
                              child: Center(
                                child: Container(
                                  width: orbSize * 0.42,
                                  height: orbSize * 0.42,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: accent.withValues(alpha: 0.72),
                                  ),
                                ),
                              ),
                            ),
                          ),
                  ),
                ),

                // Draggable 3: Exit 'x' Button
                Positioned(
                  left: exitLeft,
                  top: exitTop,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onPanStart: (_) {
                      HapticFeedback.selectionClick();
                      onDragChanged(_DraggableHudTarget.exit);
                    },
                    onPanUpdate: (d) {
                      final curX = tabPrefs.customExitNormPos.dx * exitAvailW + d.delta.dx;
                      final curY = tabPrefs.customExitNormPos.dy * exitAvailH + d.delta.dy;
                      tabPrefs.setCustomExitNormPos(
                        Offset(
                          (curX / exitAvailW).clamp(0.0, 1.0),
                          (curY / exitAvailH).clamp(0.0, 1.0),
                        ),
                      );
                    },
                    onPanEnd: (_) => onDragChanged(null),
                    onPanCancel: () => onDragChanged(null),
                    child: Opacity(
                      opacity: tabPrefs.exitBtnOpacity,
                      child: Container(
                        width: exitSize,
                        height: exitSize,
                        decoration: _previewExitDecoration(
                          tabPrefs.exitIconStyle,
                          exitSize,
                          activeDrag == _DraggableHudTarget.exit ? accent : null,
                        ),
                        child: Icon(
                          Icons.close_rounded,
                          size: (exitSize * 0.56).clamp(10.0, 18.0),
                          color: Colors.white.withValues(alpha: 0.92),
                        ),
                      ),
                    ),
                  ),
                ),

                // Draggable 4: USB·2ms Latency Badge
                if (tabPrefs.showLatencyBadge)
                  Positioned(
                    left: latLeft,
                    top: latTop,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onPanStart: (_) {
                        HapticFeedback.selectionClick();
                        onDragChanged(_DraggableHudTarget.latency);
                      },
                      onPanUpdate: (d) {
                        final curX =
                            tabPrefs.customLatencyNormPos.dx * latAvailW + d.delta.dx;
                        final curY =
                            tabPrefs.customLatencyNormPos.dy * latAvailH + d.delta.dy;
                        tabPrefs.setCustomLatencyNormPos(
                          Offset(
                            (curX / latAvailW).clamp(0.0, 1.0),
                            (curY / latAvailH).clamp(0.0, 1.0),
                          ),
                        );
                      },
                      onPanEnd: (_) => onDragChanged(null),
                      onPanCancel: () => onDragChanged(null),
                      child: Container(
                        height: badgeH,
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        decoration: BoxDecoration(
                          color: const Color(0xCC14161B),
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(
                            color: activeDrag == _DraggableHudTarget.latency
                                ? accent
                                : const Color(0xFF2B303B),
                            width: 0.8,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 4,
                              height: 4,
                              decoration: BoxDecoration(
                                color: accent,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 3),
                            const Text(
                              'USB·2ms',
                              style: TextStyle(
                                color: Color(0xFFCBD5E1),
                                fontSize: 7.5,
                                fontFamily: 'monospace',
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  static BoxDecoration _previewExitDecoration(
    MonitorIconStyle style,
    double size,
    Color? dragRing,
  ) {
    if (dragRing != null) {
      return BoxDecoration(
        color: style == MonitorIconStyle.plain
            ? Colors.black.withValues(alpha: 0.25)
            : const Color(0xCC14161B),
        borderRadius: BorderRadius.circular(
          style == MonitorIconStyle.solidPill ? size / 2 : size * 0.3,
        ),
        border: Border.all(color: dragRing, width: 1.2),
      );
    }
    return switch (style) {
      MonitorIconStyle.plain => const BoxDecoration(color: Colors.transparent),
      MonitorIconStyle.glassOutline => BoxDecoration(
          color: const Color(0x5C101319),
          borderRadius: BorderRadius.circular(size * 0.3),
          border: Border.all(
            color: Colors.white.withValues(alpha: 0.28),
            width: 0.9,
          ),
        ),
      MonitorIconStyle.solidPill => BoxDecoration(
          color: const Color(0xF014161B),
          borderRadius: BorderRadius.circular(size / 2),
          border: Border.all(
            color: Colors.white.withValues(alpha: 0.14),
            width: 0.9,
          ),
        ),
    };
  }
}

class _PreviewToolbarWidget extends StatelessWidget {
  final bool collapsed;
  final MonitorIconStyle style;
  final double tabW;
  final double tabH;
  final double tabOpacity;
  final bool isLeftEdge;
  final Color accent;
  final bool dragging;

  const _PreviewToolbarWidget({
    required this.collapsed,
    required this.style,
    required this.tabW,
    required this.tabH,
    required this.tabOpacity,
    required this.isLeftEdge,
    required this.accent,
    required this.dragging,
  });

  @override
  Widget build(BuildContext context) {
    if (collapsed) {
      return Opacity(
        opacity: tabOpacity,
        child: Container(
          width: tabW,
          height: tabH,
          decoration: BoxDecoration(
            color: const Color(0xE614161B),
            borderRadius: isLeftEdge
                ? BorderRadius.horizontal(right: Radius.circular(tabW))
                : BorderRadius.horizontal(left: Radius.circular(tabW)),
            border: Border.all(
              color: dragging ? accent : Colors.white.withValues(alpha: 0.24),
              width: 0.9,
            ),
          ),
          child: Center(
            child: Container(
              width: (tabW * 0.25).clamp(1.6, 3.0),
              height: (tabH * 0.44).clamp(8.0, 20.0),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.72),
                borderRadius: BorderRadius.circular(999),
              ),
            ),
          ),
        ),
      );
    }

    final BoxDecoration deco = switch (style) {
      MonitorIconStyle.plain => BoxDecoration(
          color: Colors.black.withValues(alpha: 0.38),
          borderRadius: BorderRadius.circular(6),
          border: dragging ? Border.all(color: accent, width: 1) : null,
        ),
      MonitorIconStyle.glassOutline => BoxDecoration(
          color: const Color(0xB8101319),
          borderRadius: BorderRadius.circular(7),
          border: Border.all(
            color: dragging ? accent : Colors.white.withValues(alpha: 0.22),
            width: 0.9,
          ),
        ),
      MonitorIconStyle.solidPill => BoxDecoration(
          color: const Color(0xF514161B),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: dragging ? accent : const Color(0xFF2A2E38),
            width: 0.9,
          ),
        ),
    };

    Widget divider() => Container(
          width: 0.8,
          height: 9,
          margin: const EdgeInsets.symmetric(horizontal: 3),
          color: Colors.white.withValues(alpha: 0.16),
        );

    return Container(
      height: 20,
      padding: const EdgeInsets.symmetric(horizontal: 5),
      decoration: deco,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.chevron_left_rounded, size: 10, color: accent),
          divider(),
          const Text(
            'Mon 1',
            style: TextStyle(
              color: Colors.white,
              fontSize: 7.5,
              fontWeight: FontWeight.w600,
            ),
          ),
          divider(),
          Icon(Icons.touch_app_rounded, size: 9.5, color: accent),
          divider(),
          const Text(
            'Fit',
            style: TextStyle(color: Color(0xFFCBD5E1), fontSize: 7.5),
          ),
          divider(),
          const Text(
            'Eco',
            style: TextStyle(color: Color(0xFFCBD5E1), fontSize: 7.5),
          ),
          divider(),
          const Text(
            'Auto',
            style: TextStyle(color: Color(0xFFCBD5E1), fontSize: 7.5),
          ),
          divider(),
          const Icon(Icons.keyboard_rounded, size: 9.5, color: Color(0xFFCBD5E1)),
        ],
      ),
    );
  }
}

class _StyleSelectorBlock extends StatelessWidget {
  final String label;
  final MonitorIconStyle value;
  final String valueText;
  final Color accent;
  final ValueChanged<MonitorIconStyle> onSelected;

  const _StyleSelectorBlock({
    required this.label,
    required this.value,
    required this.valueText,
    required this.accent,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              valueText,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: accent,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        SizedBox(
          width: double.infinity,
          child: SegmentedButton<MonitorIconStyle>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment(
                value: MonitorIconStyle.plain,
                label: Text('Polos', maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
              ButtonSegment(
                value: MonitorIconStyle.glassOutline,
                label: Text('Outline', maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
              ButtonSegment(
                value: MonitorIconStyle.solidPill,
                label: Text('Solid', maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
            ],
            selected: {value},
            onSelectionChanged: (set) => onSelected(set.first),
          ),
        ),
      ],
    );
  }
}

class _MonitorSliderRow extends StatelessWidget {
  final String label;
  final String valueLabel;
  final double value;
  final double min;
  final double max;
  final int divisions;
  final Color accent;
  final Color muted;
  final ValueChanged<double> onChanged;

  const _MonitorSliderRow({
    required this.label,
    required this.valueLabel,
    required this.value,
    required this.min,
    required this.max,
    required this.divisions,
    required this.accent,
    required this.muted,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              valueLabel,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: accent,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 4,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
            activeTrackColor: accent,
            thumbColor: accent,
            inactiveTrackColor: muted.withValues(alpha: 0.25),
          ),
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            divisions: divisions,
            onChanged: onChanged,
          ),
        ),
      ],
    );
  }
}
