import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/auto_hide_tab_prefs.dart';
import '../../core/connection_manager.dart';
import '../../core/ui_style_prefs.dart';
import '../../models/virtual_gamepad_layout.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/tactile_press.dart';
import 'virtual_gamepad_editor_screen.dart';

enum _HudElement { rightBar, exit, orb, latency, toolbar }

/// Standalone route wrapper for Monitor UI Customizer (kept backward-compatible
/// alongside the embedded [MonitorUiSettingsView] tab inside Settings).
class MonitorUiSettingsScreen extends StatelessWidget {
  final VoidCallback? onOpenVirtualPadEditor;

  const MonitorUiSettingsScreen({
    super.key,
    this.onOpenVirtualPadEditor,
  });

  @override
  Widget build(BuildContext context) {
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
            child: const Text('Reset layout'),
          ),
        ],
      ),
      body: MonitorUiSettingsView(
        onOpenVirtualPadEditor: onOpenVirtualPadEditor,
      ),
    );
  }
}

/// Interactive Monitor UI Customizer view:
/// - Pinned live 20:9 landscape phone preview matching `monitor_drawer_preview.html`
/// - Direct drag-mapping of EVERY HUD element on the preview:
///   1. Right black-bar `+` / 3-dot `More` handle / `−`
///   2. Static Exit `×` button in top-right black bar
///   3. iPhone-like translucent glass Nara Floating Orb (strictly inside 16:9)
///   4. Bottom-left `ms` latency pill (nudged up safe from curved corner)
///   5. Top toolbar / auto-hide edge tab
/// - Element selector chips + focused Size/Scale, Opacity, Style, and Reset controls.
class MonitorUiSettingsView extends StatefulWidget {
  final ConnectionManager? connectionManager;
  final VoidCallback? onOpenVirtualPadEditor;

  const MonitorUiSettingsView({
    super.key,
    this.connectionManager,
    this.onOpenVirtualPadEditor,
  });

  @override
  State<MonitorUiSettingsView> createState() => _MonitorUiSettingsViewState();
}

class _MonitorUiSettingsViewState extends State<MonitorUiSettingsView> {
  bool _previewCollapsed = false;
  _HudElement _selected = _HudElement.rightBar;
  _HudElement? _activeDrag;

  // Live ViGEmBus / Gamepad host status (GET /api/v1/gamepad/status)
  bool _loadingGamepadStatus = false;
  bool? _vigemInstalled;
  String? _effectiveGamepadMode;
  bool _rumbleSupported = false;

  @override
  void initState() {
    super.initState();
    widget.connectionManager?.addListener(_onConnChanged);
    if (!VirtualGamepadLayoutController.instance.isLoaded) {
      unawaited(VirtualGamepadLayoutController.instance.load());
    }
    unawaited(_refreshGamepadHostStatus());
  }

  @override
  void dispose() {
    widget.connectionManager?.removeListener(_onConnChanged);
    super.dispose();
  }

  void _onConnChanged() {
    if (!mounted) return;
    if (widget.connectionManager?.status.isOnline == true && _vigemInstalled == null) {
      unawaited(_refreshGamepadHostStatus());
    } else {
      setState(() {});
    }
  }

  Future<void> _refreshGamepadHostStatus() async {
    final cm = widget.connectionManager;
    final baseUrl = cm?.status.activeBaseUrl;
    final creds = cm?.credentials;
    if (cm == null || baseUrl == null || creds == null || !cm.status.isOnline) {
      if (mounted) {
        setState(() {
          _loadingGamepadStatus = false;
          _vigemInstalled = null;
          _effectiveGamepadMode = null;
        });
      }
      return;
    }
    if (mounted) setState(() => _loadingGamepadStatus = true);
    try {
      final json = await cm.apiClient.signedGet(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/gamepad/status',
        creds: creds,
        timeout: const Duration(seconds: 3),
      );
      if (!mounted) return;
      setState(() {
        _vigemInstalled = json['vigemInstalled'] == true || json['VigemInstalled'] == true;
        _effectiveGamepadMode =
            (json['effectiveMode'] ?? json['EffectiveMode'])?.toString();
        _rumbleSupported = json['rumbleSupported'] == true || json['RumbleSupported'] == true;
        _loadingGamepadStatus = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loadingGamepadStatus = false);
    }
  }

  Future<void> _selectGamepadMode(String mode) async {
    HapticFeedback.selectionClick();
    await AutoHideTabController.instance.setGamepadMode(mode);
    final cm = widget.connectionManager;
    final baseUrl = cm?.status.activeBaseUrl;
    final creds = cm?.credentials;
    if (cm != null && baseUrl != null && creds != null && cm.status.isOnline) {
      try {
        final json = await cm.apiClient.signedPost(
          baseUrl: baseUrl,
          pathAndQuery: '/api/v1/gamepad/mode',
          creds: creds,
          payload: {'mode': mode},
          timeout: const Duration(seconds: 3),
        );
        if (mounted) {
          setState(() {
            _vigemInstalled =
                json['vigemInstalled'] == true || json['VigemInstalled'] == true || _vigemInstalled == true;
            _effectiveGamepadMode =
                (json['effectiveMode'] ?? json['EffectiveMode'])?.toString() ?? _effectiveGamepadMode;
          });
        }
      } catch (_) {}
    }
  }

  static String _styleLabel(MonitorIconStyle style) => switch (style) {
        MonitorIconStyle.plain => 'Plain',
        MonitorIconStyle.glassOutline => 'Outline',
        MonitorIconStyle.solidPill => 'Solid',
      };

  static String _elementLabel(_HudElement el) => switch (el) {
        _HudElement.rightBar => 'Right edge',
        _HudElement.exit => 'Exit',
        _HudElement.orb => 'Nara Orb',
        _HudElement.latency => 'Latency',
        _HudElement.toolbar => 'Toolbar',
      };

  static IconData _elementIcon(_HudElement el) => switch (el) {
        _HudElement.rightBar => Icons.more_vert_rounded,
        _HudElement.exit => Icons.close_rounded,
        _HudElement.orb => Icons.blur_circular_rounded,
        _HudElement.latency => Icons.speed_rounded,
        _HudElement.toolbar => Icons.dock_rounded,
      };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final muted = theme.colorScheme.secondary;
    final isDark = theme.brightness == Brightness.dark;
    final isGlass = UiStyleController.instance.isGlass;
    final tabPrefs = AutoHideTabController.instance;
    final vpadCtrl = VirtualGamepadLayoutController.instance;

    return AnimatedBuilder(
      animation: Listenable.merge([tabPrefs, vpadCtrl]),
      builder: (context, _) {
        return ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 40),
          children: [
            // Live Interactive 20:9 Preview Card
            GlassSurface(
              enableBlur: false,
              borderRadius: BorderRadius.circular(20),
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          _activeDrag != null
                              ? 'Dragging: ${_elementLabel(_activeDrag!)}'
                              : 'Drag preview elements to reposition',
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
                    selected: _selected,
                    activeDrag: _activeDrag,
                    onSelect: (el) {
                      if (_selected != el) {
                        HapticFeedback.selectionClick();
                        setState(() => _selected = el);
                      }
                    },
                    onDragChanged: (target) {
                      setState(() {
                        _activeDrag = target;
                        if (target != null) _selected = target;
                      });
                    },
                  ),
                ],
              ),
            ),

            const SizedBox(height: 12),

            // Element Selector Strip
            SizedBox(
              height: 40,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: _HudElement.values.length,
                separatorBuilder: (_, __) => const SizedBox(width: 8),
                itemBuilder: (_, idx) {
                  final el = _HudElement.values[idx];
                  final selected = el == _selected;
                  return TactilePress(
                    onTap: () {
                      HapticFeedback.selectionClick();
                      setState(() => _selected = el);
                    },
                    pressedScale: 0.96,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 160),
                      curve: const Cubic(0.23, 1.0, 0.32, 1.0),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: selected
                            ? accent.withValues(alpha: isDark ? 0.20 : 0.14)
                            : (isGlass
                                ? (isDark
                                    ? Colors.white.withValues(alpha: 0.05)
                                    : Colors.white.withValues(alpha: 0.65))
                                : theme.colorScheme.surface),
                        borderRadius: BorderRadius.circular(11),
                        border: Border.all(
                          color: selected
                              ? accent.withValues(alpha: 0.72)
                              : (isGlass
                                  ? (isDark
                                      ? Colors.white.withValues(alpha: 0.10)
                                      : Colors.white.withValues(alpha: 0.80))
                                  : theme.dividerColor),
                          width: selected ? 1.2 : 0.9,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _elementIcon(el),
                            size: 15,
                            color: selected ? accent : muted,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            _elementLabel(el),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight:
                                  selected ? FontWeight.w600 : FontWeight.w500,
                              color: selected
                                  ? accent
                                  : theme.colorScheme.onSurface,
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),

            const SizedBox(height: 12),

            // Active Element Tuning Card
            GlassSurface(
              enableBlur: false,
              borderRadius: BorderRadius.circular(20),
              padding: const EdgeInsets.all(16),
              child: _buildSelectedControls(
                context,
                tabPrefs: tabPrefs,
                accent: accent,
                muted: muted,
              ),
            ),

            const SizedBox(height: 14),

            // Gaming & Gamepad Companion Card (v0.21.0)
            _buildGamingGamepadCard(
              context,
              tabPrefs: tabPrefs,
              accent: accent,
              muted: muted,
              isDark: isDark,
              isGlass: isGlass,
            ),

            const SizedBox(height: 14),

            // Reset Row
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () {
                      HapticFeedback.selectionClick();
                      tabPrefs.resetPositions();
                    },
                    icon: const Icon(Icons.my_location_rounded, size: 17),
                    label: const Text(
                      'Reset layout',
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
                      'Reset defaults',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ],
            ),
          ],
        );
      },
    );
  }

  Widget _buildSelectedControls(
    BuildContext context, {
    required AutoHideTabController tabPrefs,
    required Color accent,
    required Color muted,
  }) {
    switch (_selected) {
      case _HudElement.rightBar:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _CardHeader(
              icon: Icons.more_vert_rounded,
              title: 'Right edge panel (+ / More / -)',
              accent: accent,
            ),
            const SizedBox(height: 12),
            _MonitorSliderRow(
              label: 'Vertical position',
              valueLabel: '${(tabPrefs.rightBarNormY * 100).round()}%',
              value: tabPrefs.rightBarNormY,
              min: AutoHideTabController.minRightBarNormY,
              max: AutoHideTabController.maxRightBarNormY,
              divisions: 28,
              accent: accent,
              muted: muted,
              onChanged: tabPrefs.setRightBarNormY,
            ),
            _MonitorSliderRow(
              label: 'Scale',
              valueLabel: '${(tabPrefs.rightBarScale * 100).round()}%',
              value: tabPrefs.rightBarScale,
              min: AutoHideTabController.minRightBarScale,
              max: AutoHideTabController.maxRightBarScale,
              divisions: 12,
              accent: accent,
              muted: muted,
              onChanged: tabPrefs.setRightBarScale,
            ),
            _MonitorSliderRow(
              label: 'Opacity',
              valueLabel: '${(tabPrefs.rightBarOpacity * 100).round()}%',
              value: tabPrefs.rightBarOpacity,
              min: AutoHideTabController.minRightBarOpacity,
              max: AutoHideTabController.maxRightBarOpacity,
              divisions: 15,
              accent: accent,
              muted: muted,
              onChanged: tabPrefs.setRightBarOpacity,
            ),
          ],
        );

      case _HudElement.exit:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _CardHeader(
              icon: Icons.close_rounded,
              title: 'Exit button (×)',
              accent: accent,
            ),
            const SizedBox(height: 12),
            _StyleSelectorBlock(
              label: 'Icon style',
              value: tabPrefs.exitIconStyle,
              valueText: _styleLabel(tabPrefs.exitIconStyle),
              accent: accent,
              onSelected: (style) {
                HapticFeedback.selectionClick();
                tabPrefs.setExitIconStyle(style);
              },
            ),
            const SizedBox(height: 12),
            _MonitorSliderRow(
              label: 'Size',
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
              label: 'Opacity',
              valueLabel: '${(tabPrefs.exitBtnOpacity * 100).round()}%',
              value: tabPrefs.exitBtnOpacity,
              min: AutoHideTabController.minExitBtnOpacity,
              max: AutoHideTabController.maxExitBtnOpacity,
              divisions: 15,
              accent: accent,
              muted: muted,
              onChanged: tabPrefs.setExitBtnOpacity,
            ),
          ],
        );

      case _HudElement.orb:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _CardHeader(
              icon: Icons.blur_circular_rounded,
              title: 'Nara Floating Orb',
              accent: accent,
            ),
            const SizedBox(height: 12),
            _MonitorSliderRow(
              label: 'Size',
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
              label: 'Opacity',
              valueLabel: '${(tabPrefs.orbOpacity * 100).round()}%',
              value: tabPrefs.orbOpacity,
              min: AutoHideTabController.minOrbOpacity,
              max: AutoHideTabController.maxOrbOpacity,
              divisions: 15,
              accent: accent,
              muted: muted,
              onChanged: tabPrefs.setOrbOpacity,
            ),
          ],
        );

      case _HudElement.latency:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: _CardHeader(
                    icon: Icons.speed_rounded,
                    title: 'Latency badge (ms)',
                    accent: accent,
                  ),
                ),
                Switch(
                  value: tabPrefs.showLatencyBadge,
                  onChanged: (v) {
                    HapticFeedback.selectionClick();
                    tabPrefs.setShowLatencyBadge(v);
                  },
                ),
              ],
            ),
            if (tabPrefs.showLatencyBadge) ...[
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Show video latency',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        Text(
                          'Display video ms row below ping',
                          style: TextStyle(fontSize: 11, color: muted),
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    value: tabPrefs.showVideoLatency,
                    onChanged: (v) {
                      HapticFeedback.selectionClick();
                      tabPrefs.setShowVideoLatency(v);
                    },
                  ),
                ],
              ),
              const SizedBox(height: 8),
              _MonitorSliderRow(
                label: 'Scale',
                valueLabel: '${(tabPrefs.latencyScale * 100).round()}%',
                value: tabPrefs.latencyScale,
                min: AutoHideTabController.minLatencyScale,
                max: AutoHideTabController.maxLatencyScale,
                divisions: 12,
                accent: accent,
                muted: muted,
                onChanged: tabPrefs.setLatencyScale,
              ),
              _MonitorSliderRow(
                label: 'Opacity',
                valueLabel: '${(tabPrefs.latencyOpacity * 100).round()}%',
                value: tabPrefs.latencyOpacity,
                min: AutoHideTabController.minLatencyOpacity,
                max: AutoHideTabController.maxLatencyOpacity,
                divisions: 15,
                accent: accent,
                muted: muted,
                onChanged: tabPrefs.setLatencyOpacity,
              ),
            ],
          ],
        );

      case _HudElement.toolbar:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _CardHeader(
              icon: Icons.dock_rounded,
              title: 'Toolbar & auto-hide tab',
              accent: accent,
            ),
            const SizedBox(height: 12),
            _StyleSelectorBlock(
              label: 'Toolbar style',
              value: tabPrefs.toolbarIconStyle,
              valueText: _styleLabel(tabPrefs.toolbarIconStyle),
              accent: accent,
              onSelected: (style) {
                HapticFeedback.selectionClick();
                tabPrefs.setToolbarIconStyle(style);
              },
            ),
            const SizedBox(height: 12),
            _MonitorSliderRow(
              label: 'Toolbar scale',
              valueLabel: '${(tabPrefs.toolbarScale * 100).round()}%',
              value: tabPrefs.toolbarScale,
              min: AutoHideTabController.minToolbarScale,
              max: AutoHideTabController.maxToolbarScale,
              divisions: 9,
              accent: accent,
              muted: muted,
              onChanged: tabPrefs.setToolbarScale,
            ),
            _MonitorSliderRow(
              label: 'Toolbar opacity',
              valueLabel: '${(tabPrefs.toolbarOpacity * 100).round()}%',
              value: tabPrefs.toolbarOpacity,
              min: AutoHideTabController.minToolbarOpacity,
              max: AutoHideTabController.maxToolbarOpacity,
              divisions: 13,
              accent: accent,
              muted: muted,
              onChanged: tabPrefs.setToolbarOpacity,
            ),
            _MonitorSliderRow(
              label: 'Auto-hide tab height',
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
              label: 'Auto-hide tab width',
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
              label: 'Auto-hide tab opacity',
              valueLabel: '${(tabPrefs.opacity * 100).round()}%',
              value: tabPrefs.opacity,
              min: AutoHideTabController.minOpacity,
              max: AutoHideTabController.maxOpacity,
              divisions: 15,
              accent: accent,
              muted: muted,
              onChanged: tabPrefs.setOpacity,
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: Text(
                    'Auto-hide PC cursor',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: Theme.of(context).colorScheme.onSurface,
                    ),
                  ),
                ),
                Switch(
                  value: tabPrefs.autoHideCursor,
                  onChanged: (v) {
                    HapticFeedback.selectionClick();
                    tabPrefs.setAutoHideCursor(v);
                  },
                ),
              ],
            ),
          ],
        );
    }
  }

  Widget _buildGamingGamepadCard(
    BuildContext context, {
    required AutoHideTabController tabPrefs,
    required Color accent,
    required Color muted,
    required bool isDark,
    required bool isGlass,
  }) {
    final theme = Theme.of(context);
    final hairline = isGlass
        ? (isDark
            ? Colors.white.withValues(alpha: 0.08)
            : theme.dividerColor.withValues(alpha: 0.65))
        : theme.dividerColor;
    final online = widget.connectionManager?.status.isOnline == true;
    const emerald = Color(0xFF8FB573);
    const amber = Color(0xFFD9A773);

    final String vigemLabel;
    final Color vigemColor;
    if (!online) {
      vigemLabel = 'PC Offline';
      vigemColor = muted;
    } else if (_loadingGamepadStatus) {
      vigemLabel = 'Checking ViGEmBus...';
      vigemColor = muted;
    } else if (_vigemInstalled == true) {
      vigemLabel = _rumbleSupported
          ? 'ViGEmBus active · XInput + Rumble'
          : 'ViGEmBus active · XInput';
      vigemColor = emerald;
    } else if (_vigemInstalled == false) {
      vigemLabel = 'ViGEmBus not installed · WASD fallback';
      vigemColor = amber;
    } else {
      vigemLabel = 'ViGEmBus status not loaded';
      vigemColor = muted;
    }

    final selectedGp = switch (tabPrefs.gamepadMode) {
      'wasd' => 'wasd',
      'off' => 'off',
      _ => 'auto',
    };

    return GlassSurface(
      key: const ValueKey('settings_gaming_gamepad_card'),
      enableBlur: false,
      borderRadius: BorderRadius.circular(20),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: _CardHeader(
                  icon: Icons.sports_esports_rounded,
                  title: 'Gaming & Gamepad',
                  accent: accent,
                ),
              ),
              if (online)
                IconButton(
                  tooltip: 'Refresh ViGEmBus status',
                  visualDensity: VisualDensity.compact,
                  onPressed: _loadingGamepadStatus ? null : _refreshGamepadHostStatus,
                  icon: Icon(
                    Icons.refresh_rounded,
                    size: 17,
                    color: _loadingGamepadStatus ? muted : accent,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),

          // Live ViGEmBus Status Pill
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: vigemColor.withValues(alpha: isDark ? 0.12 : 0.10),
              borderRadius: BorderRadius.circular(11),
              border: Border.all(
                color: vigemColor.withValues(alpha: 0.35),
                width: 0.9,
              ),
            ),
            child: Row(
              children: [
                Icon(
                  _vigemInstalled == true
                      ? Icons.verified_rounded
                      : Icons.info_outline_rounded,
                  size: 15,
                  color: vigemColor,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _effectiveGamepadMode != null && online
                        ? '$vigemLabel (${_effectiveGamepadMode!.toUpperCase()})'
                        : vigemLabel,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: vigemColor,
                    ),
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: 14),
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Gamepad mode',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
              ),
              Text(
                switch (selectedGp) {
                  'wasd' => 'WASD + Mouse',
                  'off' => 'Off',
                  _ => 'Auto XInput',
                },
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
            child: SegmentedButton<String>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(
                  value: 'auto',
                  label: Text('Auto XInput', maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
                ButtonSegment(
                  value: 'wasd',
                  label: Text('WASD+Mouse', maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
                ButtonSegment(
                  value: 'off',
                  label: Text('Off', maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
              ],
              selected: {selectedGp},
              onSelectionChanged: (set) => _selectGamepadMode(set.first),
            ),
          ),

          const SizedBox(height: 12),
          Divider(height: 1, color: hairline),
          const SizedBox(height: 6),

          // Dual-Motor Rumble Toggle
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Controller rumble',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Dual-motor rumble (Android 12+) with phone haptic fallback',
                      style: TextStyle(fontSize: 11.5, color: muted),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Switch(
                value: tabPrefs.rumbleEnabled,
                onChanged: (v) {
                  HapticFeedback.selectionClick();
                  tabPrefs.setRumbleEnabled(v);
                },
              ),
            ],
          ),

          const SizedBox(height: 8),
          Divider(height: 1, color: hairline),
          const SizedBox(height: 10),

          // Gyro Aiming Selector + Full Tuning Controls
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Gyro Aiming',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
              ),
              Text(
                switch (tabPrefs.gyroAimMode) {
                  'hold_lt' => 'Hold-to-Aim',
                  'always' => 'Always-On',
                  _ => 'Off',
                },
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
            child: SegmentedButton<String>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(
                  value: 'off',
                  label: Text('Off', maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
                ButtonSegment(
                  value: 'hold_lt',
                  label: Text('Hold-to-Aim', maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
                ButtonSegment(
                  value: 'always',
                  label: Text('Always-On', maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
              ],
              selected: {tabPrefs.gyroAimMode},
              onSelectionChanged: (set) {
                HapticFeedback.selectionClick();
                tabPrefs.setGyroAimMode(set.first);
              },
            ),
          ),
          if (tabPrefs.gyroAimMode != 'off') ...[
            const SizedBox(height: 8),
            _MonitorSliderRow(
              label: 'Gyro sensitivity',
              valueLabel: '${tabPrefs.gyroSensitivity.toStringAsFixed(2)}x',
              value: tabPrefs.gyroSensitivity,
              min: AutoHideTabController.minGyroSensitivity,
              max: AutoHideTabController.maxGyroSensitivity,
              divisions: 11,
              accent: accent,
              muted: muted,
              onChanged: tabPrefs.setGyroSensitivity,
            ),
            _MonitorSliderRow(
              label: 'Gyro deadzone',
              valueLabel: '${tabPrefs.gyroDeadzone.toStringAsFixed(3)} rad/s',
              value: tabPrefs.gyroDeadzone,
              min: AutoHideTabController.minGyroDeadzone,
              max: AutoHideTabController.maxGyroDeadzone,
              divisions: 15,
              accent: accent,
              muted: muted,
              onChanged: tabPrefs.setGyroDeadzone,
            ),
            Row(
              children: [
                const Expanded(
                  child: Text(
                    'Invert X (Horizontal)',
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500),
                  ),
                ),
                Switch(
                  key: const Key('gyro_invert_x_switch'),
                  value: tabPrefs.gyroInvertX,
                  onChanged: (v) {
                    HapticFeedback.selectionClick();
                    tabPrefs.setGyroInvertX(v);
                  },
                ),
              ],
            ),
            Row(
              children: [
                const Expanded(
                  child: Text(
                    'Invert Y (Vertical)',
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500),
                  ),
                ),
                Switch(
                  key: const Key('gyro_invert_y_switch'),
                  value: tabPrefs.gyroInvertY,
                  onChanged: (v) {
                    HapticFeedback.selectionClick();
                    tabPrefs.setGyroInvertY(v);
                  },
                ),
              ],
            ),
          ],

          const SizedBox(height: 10),
          Divider(height: 1, color: hairline),
          const SizedBox(height: 6),

          // Mode Default (Tampilkan Semua VPad) Toggle
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Default mode (show all VPad)',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Show all controls including L3/R3, D-Pad, RS, and 4 shoulders',
                      style: TextStyle(fontSize: 11.5, color: muted),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Switch(
                key: const Key('vpad_default_all_switch'),
                value: tabPrefs.defaultFullVpadMode,
                onChanged: (v) {
                  HapticFeedback.selectionClick();
                  tabPrefs.setDefaultFullVpadMode(v);
                },
              ),
            ],
          ),

          const SizedBox(height: 6),
          Divider(height: 1, color: hairline),
          const SizedBox(height: 6),

          // Auto-hide saat controller fisik nyambung Toggle (wired live to VirtualGamepadLayoutController)
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Auto-hide with physical controller',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Hide Virtual Pad automatically when a USB/Bluetooth gamepad is connected',
                      style: TextStyle(fontSize: 11.5, color: muted),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Switch(
                key: const Key('vpad_autohide_physical_switch'),
                value: VirtualGamepadLayoutController
                    .instance.activePreset.settings.autoHideWithPhysicalGamepad,
                onChanged: (v) {
                  HapticFeedback.selectionClick();
                  final vpadCtrl = VirtualGamepadLayoutController.instance;
                  vpadCtrl.updateSettings(
                    vpadCtrl.activePreset.settings.copyWith(
                      autoHideWithPhysicalGamepad: v,
                    ),
                  );
                  unawaited(vpadCtrl.saveCurrentPreset());
                },
              ),
            ],
          ),

          const SizedBox(height: 8),
          Divider(height: 1, color: hairline),
          const SizedBox(height: 10),

          // Mode Shoulder Selector (Biasa 4 tombol vs Slide 2 tombol)
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Shoulder mode',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
              ),
              Text(
                VirtualGamepadLayoutController
                        .instance.activePreset.settings.isSlideShoulderMode
                    ? 'Slide (2)'
                    : 'Standard (4)',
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
            child: SegmentedButton<String>(
              key: const Key('vpad_shoulder_mode_selector'),
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(
                  value: VirtualPadSettings.shoulderModeNormal,
                  label: Text('Standard (4)', maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
                ButtonSegment(
                  value: VirtualPadSettings.shoulderModeSlide,
                  label: Text('Slide (2)', maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
              ],
              selected: {
                VirtualGamepadLayoutController
                    .instance.activePreset.settings.shoulderMode,
              },
              onSelectionChanged: (set) {
                final next = set.first;
                HapticFeedback.selectionClick();
                final vpadCtrl = VirtualGamepadLayoutController.instance;
                vpadCtrl.updateSettings(
                  vpadCtrl.activePreset.settings.copyWith(shoulderMode: next),
                );
                unawaited(vpadCtrl.saveCurrentPreset());
                if (next == VirtualPadSettings.shoulderModeSlide &&
                    tabPrefs.defaultFullVpadMode) {
                  unawaited(tabPrefs.setDefaultFullVpadMode(false));
                }
              },
            ),
          ),

          const SizedBox(height: 10),
          Divider(height: 1, color: hairline),
          const SizedBox(height: 10),

          // Virtual Pad Fullscreen Layout & Remap Editor Entry
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              key: const Key('open_virtual_pad_editor_btn'),
              onPressed: () {
                HapticFeedback.selectionClick();
                if (widget.onOpenVirtualPadEditor != null) {
                  widget.onOpenVirtualPadEditor!.call();
                } else {
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => VirtualGamepadEditorScreen(accent: accent),
                    ),
                  );
                }
              },
              icon: const Icon(Icons.tune_rounded, size: 17),
              label: const Text(
                'Edit Virtual Pad layout & remap',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),

          const SizedBox(height: 10),
          Divider(height: 1, color: hairline),
          const SizedBox(height: 6),

          // Mini Live HUD Toggle (strictly D3cold-safe when OFF)
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Mini Live HUD (Black Bar)',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'CPU/GPU/VRAM/FPS above Ping. Off: 0% polling, dGPU stays in D3cold.',
                      style: TextStyle(fontSize: 11.5, color: muted),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Switch(
                value: tabPrefs.showMiniLiveHud,
                onChanged: (v) {
                  HapticFeedback.selectionClick();
                  tabPrefs.setShowMiniLiveHud(v);
                },
              ),
            ],
          ),

          const SizedBox(height: 6),
          Divider(height: 1, color: hairline),
          const SizedBox(height: 6),

          // Remote Play: Auto-Pause Saat Game Toggle
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Auto-pause during games',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Pause stream on fullscreen games (turn off for Remote Play)',
                      style: TextStyle(fontSize: 11.5, color: muted),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Switch(
                value: tabPrefs.autoPauseOnGame,
                onChanged: (v) {
                  HapticFeedback.selectionClick();
                  tabPrefs.setAutoPauseOnGame(v);
                },
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _CardHeader extends StatelessWidget {
  final IconData icon;
  final String title;
  final Color accent;

  const _CardHeader({
    required this.icon,
    required this.title,
    required this.accent,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 18, color: accent),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600),
          ),
        ),
      ],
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
          _buildChip(
            context,
            label: 'Active',
            selected: !collapsed,
            onTap: () => onChanged(false),
          ),
          _buildChip(
            context,
            label: 'Auto-Hide',
            selected: collapsed,
            onTap: () => onChanged(true),
          ),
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
      onTap: () {
        HapticFeedback.selectionClick();
        onTap();
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        curve: const Cubic(0.23, 1.0, 0.32, 1.0),
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: selected ? accent.withValues(alpha: 0.16) : Colors.transparent,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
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
  final _HudElement selected;
  final _HudElement? activeDrag;
  final ValueChanged<_HudElement> onSelect;
  final ValueChanged<_HudElement?> onDragChanged;

  const _InteractiveMonitorPreview({
    required this.tabPrefs,
    required this.accent,
    required this.collapsed,
    required this.selected,
    required this.activeDrag,
    required this.onSelect,
    required this.onDragChanged,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AspectRatio(
      aspectRatio: 20 / 9,
      child: Container(
        decoration: BoxDecoration(
          color: const Color(0xFF000000),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: theme.dividerColor.withValues(alpha: 0.9),
            width: 1.2,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final w = constraints.maxWidth;
            final h = constraints.maxHeight;
            final scale = (h / 412.0).clamp(0.32, 0.72);

            // 16:9 PC display centered between left & right black bars
            final videoH = h;
            final videoW = (videoH * 16.0 / 9.0).clamp(0.0, w);
            final videoLeft = (w - videoW) / 2.0;
            final videoRect = Rect.fromLTWH(videoLeft, 0, videoW, videoH);

            final rightBarW = (w - videoRect.right).clamp(18.0, w);

            // Safe bounds for full-screen overlays (ignoring punch-hole horizontally,
            // nudged away from rounded corners just like Xiaomi 15T)
            final exitBounds = Rect.fromLTRB(6.0, 9.0, w - 6.0, h - 10.0);
            final latencyBounds = Rect.fromLTRB(6.0, 8.0, w - 6.0, h - 12.0);

            // Proportional sizes
            final exitSize = (tabPrefs.exitBtnSize * scale).clamp(16.0, 28.0);
            final orbSize = (tabPrefs.orbSize * scale).clamp(20.0, 38.0);
            final tabW = (tabPrefs.width * scale).clamp(5.0, 12.0);
            final tabH = (tabPrefs.height * scale).clamp(18.0, 40.0);

            // Right black bar controls (+ / 3-dot More handle / -)
            final rScale = tabPrefs.rightBarScale;
            final rightGroupH = (62.0 * rScale).clamp(44.0, h - 24.0);
            final rightGroupW = (20.0 * rScale).clamp(14.0, rightBarW - 2.0);
            final rightGroupLeft =
                videoRect.right + ((rightBarW - rightGroupW) / 2.0).clamp(0.0, rightBarW);
            final rightTop =
                (tabPrefs.rightBarNormY * h - rightGroupH / 2.0).clamp(8.0, h - rightGroupH - 8.0);

            // Top Toolbar position strictly inside 16:9 video frame
            final toolbarW = collapsed
                ? tabW
                : ((videoW * 0.56) * tabPrefs.toolbarScale).clamp(96.0, videoW - 8.0);
            final toolbarH = collapsed ? tabH : (18.0 * tabPrefs.toolbarScale).clamp(14.0, 24.0);
            final tbAvailW = (videoRect.width - toolbarW - 6.0).clamp(1.0, videoRect.width);
            final tbAvailH = (videoRect.height - toolbarH - 6.0).clamp(1.0, videoRect.height);
            final tbNorm = tabPrefs.customToolbarNormPos;
            final tbLeft = collapsed
                ? (tbNorm.dx <= 0.5 ? videoRect.left : videoRect.right - tabW)
                : videoRect.left + 3.0 + tbNorm.dx * tbAvailW;
            final tbTop = videoRect.top + 3.0 + tbNorm.dy * tbAvailH;

            // Nara Orb strictly inside 16:9 video frame (defaults to bottom-right inside 16:9)
            final orbNorm = tabPrefs.customOrbNormPos ?? const Offset(0.94, 0.86);
            final orbBoxW = collapsed ? tabW : orbSize;
            final orbBoxH = collapsed ? tabH : orbSize;
            final orbAvailW = (videoRect.width - orbBoxW - 6.0).clamp(1.0, videoRect.width);
            final orbAvailH = (videoRect.height - orbBoxH - 6.0).clamp(1.0, videoRect.height);
            final orbLeft = collapsed
                ? (orbNorm.dx < 0.5 ? videoRect.left : videoRect.right - tabW)
                : videoRect.left + 3.0 + orbNorm.dx * orbAvailW;
            final orbTop = videoRect.top + 3.0 + orbNorm.dy * orbAvailH;

            // Exit 'x' position
            final exitAvailW = (exitBounds.width - exitSize).clamp(1.0, exitBounds.width);
            final exitAvailH = (exitBounds.height - exitSize).clamp(1.0, exitBounds.height);
            final exitLeft = exitBounds.left + tabPrefs.customExitNormPos.dx * exitAvailW;
            final exitTop = exitBounds.top + tabPrefs.customExitNormPos.dy * exitAvailH;

            // Latency pill position
            final badgeW = (34.0 * tabPrefs.latencyScale).clamp(24.0, 54.0);
            final badgeH = (13.0 * tabPrefs.latencyScale).clamp(10.0, 20.0);
            final latAvailW = (latencyBounds.width - badgeW).clamp(1.0, latencyBounds.width);
            final latAvailH = (latencyBounds.height - badgeH).clamp(1.0, latencyBounds.height);
            final latLeft = latencyBounds.left + tabPrefs.customLatencyNormPos.dx * latAvailW;
            final latTop = latencyBounds.top + tabPrefs.customLatencyNormPos.dy * latAvailH;

            bool isHighlighted(_HudElement el) => activeDrag == el || selected == el;

            return Stack(
              fit: StackFit.expand,
              children: [
                // 16:9 Simulated Desktop Video Frame
                Positioned.fromRect(
                  rect: videoRect,
                  child: Container(
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          Color(0xFF121826),
                          Color(0xFF1C1B1A),
                          Color(0xFF0E131D),
                        ],
                      ),
                      border: Border.symmetric(
                        vertical: BorderSide(
                          color: Colors.white.withValues(alpha: 0.08),
                          width: 0.8,
                        ),
                      ),
                    ),
                    child: Center(
                      child: Text(
                        'PC DISPLAY · 16:9',
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.22),
                          fontSize: 9.5,
                          fontFamily: 'monospace',
                          fontWeight: FontWeight.w600,
                          letterSpacing: 0.8,
                        ),
                      ),
                    ),
                  ),
                ),

                // Left camera punch-hole indicator
                Positioned(
                  left: 5,
                  top: (h - 8) / 2,
                  child: Container(
                    width: 8,
                    height: 8,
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

                // Draggable 1: Right Edge Bar (+ / 3-dot More Handle / -)
                Positioned(
                  left: rightGroupLeft,
                  top: rightTop,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onSelect(_HudElement.rightBar),
                    onPanStart: (_) {
                      HapticFeedback.selectionClick();
                      onDragChanged(_HudElement.rightBar);
                    },
                    onPanUpdate: (d) {
                      final nextNormY =
                          ((rightTop + rightGroupH / 2.0 + d.delta.dy) / h).clamp(
                        AutoHideTabController.minRightBarNormY,
                        AutoHideTabController.maxRightBarNormY,
                      );
                      tabPrefs.setRightBarNormY(nextNormY);
                    },
                    onPanEnd: (_) => onDragChanged(null),
                    onPanCancel: () => onDragChanged(null),
                    child: Opacity(
                      opacity: tabPrefs.rightBarOpacity,
                      child: Container(
                        width: rightGroupW,
                        height: rightGroupH,
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        decoration: isHighlighted(_HudElement.rightBar)
                            ? BoxDecoration(
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(
                                  color: accent.withValues(alpha: 0.8),
                                  width: 1,
                                ),
                              )
                            : null,
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            _PreviewMiniZoomBox(symbol: '+', scale: rScale),
                            Container(
                              width: (13.0 * rScale).clamp(10.0, 18.0),
                              height: (24.0 * rScale).clamp(18.0, 32.0),
                              decoration: BoxDecoration(
                                color: const Color(0xFF1C2029),
                                borderRadius: BorderRadius.circular(999),
                                border: Border.all(
                                  color: isHighlighted(_HudElement.rightBar)
                                      ? accent
                                      : Colors.white.withValues(alpha: 0.18),
                                  width: 0.9,
                                ),
                              ),
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  for (int i = 0; i < 3; i++)
                                    Container(
                                      width: 2.2,
                                      height: 2.2,
                                      margin: const EdgeInsets.symmetric(vertical: 1.1),
                                      decoration: const BoxDecoration(
                                        color: Color(0xFFEDE6DA),
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            _PreviewMiniZoomBox(symbol: '−', scale: rScale),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),

                // Draggable 2: Monitor Toolbar / Auto-Hide Tab
                Positioned(
                  left: tbLeft,
                  top: tbTop,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onSelect(_HudElement.toolbar),
                    onPanStart: (_) {
                      HapticFeedback.selectionClick();
                      onDragChanged(_HudElement.toolbar);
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
                    child: Opacity(
                      opacity: collapsed ? tabPrefs.opacity : tabPrefs.toolbarOpacity,
                      child: _PreviewToolbarWidget(
                        collapsed: collapsed,
                        style: tabPrefs.toolbarIconStyle,
                        tabW: tabW,
                        tabH: tabH,
                        height: toolbarH,
                        isLeftEdge: tbNorm.dx <= 0.5,
                        accent: accent,
                        highlighted: isHighlighted(_HudElement.toolbar),
                      ),
                    ),
                  ),
                ),

                // Draggable 3: Translucent Glass Nara Orb (strictly inside 16:9)
                Positioned(
                  left: orbLeft,
                  top: orbTop,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onSelect(_HudElement.orb),
                    onPanStart: (_) {
                      HapticFeedback.selectionClick();
                      onDragChanged(_HudElement.orb);
                    },
                    onPanUpdate: (d) {
                      final base = tabPrefs.customOrbNormPos ?? const Offset(0.94, 0.86);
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
                                color: const Color(0xFF262523),
                                borderRadius: orbNorm.dx < 0.5
                                    ? BorderRadius.horizontal(
                                        right: Radius.circular(tabW),
                                      )
                                    : BorderRadius.horizontal(
                                        left: Radius.circular(tabW),
                                      ),
                                border: Border.all(
                                  color: isHighlighted(_HudElement.orb)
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
                                color: Colors.white.withValues(alpha: 0.10),
                                border: Border.all(
                                  color: isHighlighted(_HudElement.orb)
                                      ? accent
                                      : Colors.white.withValues(alpha: 0.36),
                                  width: isHighlighted(_HudElement.orb) ? 1.5 : 1.0,
                                ),
                              ),
                              child: Center(
                                child: Container(
                                  width: orbSize * 0.40,
                                  height: orbSize * 0.40,
                                  decoration: const BoxDecoration(
                                    shape: BoxShape.circle,
                                    gradient: LinearGradient(
                                      begin: Alignment.bottomLeft,
                                      end: Alignment.topRight,
                                      colors: [
                                        Color(0xCCD9A773),
                                        Color(0xCCEDE6DA),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                  ),
                ),

                // Draggable 4: Static Exit '×' Button (top-right black bar)
                Positioned(
                  left: exitLeft,
                  top: exitTop,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onSelect(_HudElement.exit),
                    onPanStart: (_) {
                      HapticFeedback.selectionClick();
                      onDragChanged(_HudElement.exit);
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
                          isHighlighted(_HudElement.exit) ? accent : null,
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

                // Draggable 5: Bottom-Left Latency Pill
                if (tabPrefs.showLatencyBadge)
                  Positioned(
                    left: latLeft,
                    top: latTop,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => onSelect(_HudElement.latency),
                      onPanStart: (_) {
                        HapticFeedback.selectionClick();
                        onDragChanged(_HudElement.latency);
                      },
                      onPanUpdate: (d) {
                        final curX = tabPrefs.customLatencyNormPos.dx * latAvailW + d.delta.dx;
                        final curY = tabPrefs.customLatencyNormPos.dy * latAvailH + d.delta.dy;
                        tabPrefs.setCustomLatencyNormPos(
                          Offset(
                            (curX / latAvailW).clamp(0.0, 1.0),
                            (curY / latAvailH).clamp(0.0, 1.0),
                          ),
                        );
                      },
                      onPanEnd: (_) => onDragChanged(null),
                      onPanCancel: () => onDragChanged(null),
                      child: Opacity(
                        opacity: tabPrefs.latencyOpacity,
                        child: Container(
                          height: badgeH,
                          padding: const EdgeInsets.symmetric(horizontal: 5),
                          decoration: BoxDecoration(
                            color: const Color(0xE60B0F14),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: isHighlighted(_HudElement.latency)
                                  ? accent
                                  : const Color(0xFF8FB573).withValues(alpha: 0.45),
                              width: 0.85,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 4,
                                height: 4,
                                decoration: const BoxDecoration(
                                  color: Color(0xFF8FB573),
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 3),
                              Text(
                                '12ms',
                                style: TextStyle(
                                  color: const Color(0xFF8FB573),
                                  fontSize: (7.5 * tabPrefs.latencyScale).clamp(6.0, 10.5),
                                  fontFamily: 'monospace',
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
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
    Color? highlightRing,
  ) {
    if (highlightRing != null) {
      return BoxDecoration(
        color: style == MonitorIconStyle.plain
            ? Colors.black.withValues(alpha: 0.25)
            : const Color(0xE6262523),
        borderRadius: BorderRadius.circular(
          style == MonitorIconStyle.solidPill ? size / 2 : size * 0.3,
        ),
        border: Border.all(color: highlightRing, width: 1.2),
      );
    }
    return switch (style) {
      MonitorIconStyle.plain => const BoxDecoration(color: Colors.transparent),
      MonitorIconStyle.glassOutline => BoxDecoration(
          color: const Color(0x5C262523),
          borderRadius: BorderRadius.circular(size * 0.3),
          border: Border.all(
            color: Colors.white.withValues(alpha: 0.28),
            width: 0.9,
          ),
        ),
      MonitorIconStyle.solidPill => BoxDecoration(
          color: const Color(0xF5262523),
          borderRadius: BorderRadius.circular(size / 2),
          border: Border.all(
            color: Colors.white.withValues(alpha: 0.14),
            width: 0.9,
          ),
        ),
    };
  }
}

class _PreviewMiniZoomBox extends StatelessWidget {
  final String symbol;
  final double scale;

  const _PreviewMiniZoomBox({required this.symbol, required this.scale});

  @override
  Widget build(BuildContext context) {
    final dim = (13.0 * scale).clamp(10.0, 18.0);
    return Container(
      width: dim,
      height: dim,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(3.5),
        border: Border.all(color: Colors.white.withValues(alpha: 0.14), width: 0.7),
      ),
      child: Text(
        symbol,
        style: TextStyle(
          color: const Color(0xFFEDE6DA),
          fontSize: (8.5 * scale).clamp(7.0, 11.0),
          fontFamily: 'monospace',
          fontWeight: FontWeight.w600,
          height: 1.0,
        ),
      ),
    );
  }
}

class _PreviewToolbarWidget extends StatelessWidget {
  final bool collapsed;
  final MonitorIconStyle style;
  final double tabW;
  final double tabH;
  final double height;
  final bool isLeftEdge;
  final Color accent;
  final bool highlighted;

  const _PreviewToolbarWidget({
    required this.collapsed,
    required this.style,
    required this.tabW,
    required this.tabH,
    required this.height,
    required this.isLeftEdge,
    required this.accent,
    required this.highlighted,
  });

  @override
  Widget build(BuildContext context) {
    if (collapsed) {
      return Container(
        width: tabW,
        height: tabH,
        decoration: BoxDecoration(
          color: const Color(0xFF262523),
          borderRadius: isLeftEdge
              ? BorderRadius.horizontal(right: Radius.circular(tabW))
              : BorderRadius.horizontal(left: Radius.circular(tabW)),
          border: Border.all(
            color: highlighted ? accent : Colors.white.withValues(alpha: 0.24),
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
      );
    }

    final BoxDecoration deco = switch (style) {
      MonitorIconStyle.plain => BoxDecoration(
          color: Colors.black.withValues(alpha: 0.38),
          borderRadius: BorderRadius.circular(6),
          border: highlighted ? Border.all(color: accent, width: 1) : null,
        ),
      MonitorIconStyle.glassOutline => BoxDecoration(
          color: const Color(0xB8262523),
          borderRadius: BorderRadius.circular(7),
          border: Border.all(
            color: highlighted ? accent : Colors.white.withValues(alpha: 0.22),
            width: 0.9,
          ),
        ),
      MonitorIconStyle.solidPill => BoxDecoration(
          color: const Color(0xF5262523),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: highlighted ? accent : const Color(0xFF3A3835),
            width: 0.9,
          ),
        ),
    };

    Widget divider() => Container(
          width: 0.8,
          height: 8,
          margin: const EdgeInsets.symmetric(horizontal: 3),
          color: Colors.white.withValues(alpha: 0.16),
        );

    return Container(
      height: height,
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
          Icon(Icons.touch_app_rounded, size: 9, color: accent),
          divider(),
          const Text(
            'Fit',
            style: TextStyle(color: Color(0xFFEDE6DA), fontSize: 7.5),
          ),
          divider(),
          const Text(
            'Eco',
            style: TextStyle(color: Color(0xFFEDE6DA), fontSize: 7.5),
          ),
          divider(),
          const Icon(Icons.keyboard_rounded, size: 9, color: Color(0xFFEDE6DA)),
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
                  fontSize: 12.5,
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
                label: Text('Plain', maxLines: 1, overflow: TextOverflow.ellipsis),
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
            onSelectionChanged: (set) {
              HapticFeedback.selectionClick();
              onSelected(set.first);
            },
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
                fontWeight: FontWeight.w600,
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
            onChangeStart: (_) => HapticFeedback.selectionClick(),
            onChanged: (v) {
              final span = (max - min).abs();
              final prevStep = span > 0 ? (((value - min) / span) * divisions).round() : 0;
              final nextStep = span > 0 ? (((v - min) / span) * divisions).round() : 0;
              if (nextStep != prevStep) {
                HapticFeedback.selectionClick();
              }
              onChanged(v);
            },
          ),
        ),
      ],
    );
  }
}
