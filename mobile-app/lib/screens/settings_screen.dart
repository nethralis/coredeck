import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../core/auto_hide_tab_prefs.dart';
import '../core/connection_manager.dart';
import '../core/jarvis_controller.dart';
import '../core/native_media_bridge.dart';
import '../core/phone_mic_controller.dart';
import '../core/quick_access_prefs.dart';
import '../core/ui_style_prefs.dart';
import '../core/wallpaper_prefs.dart';
import '../theme/coredeck_theme.dart';
import '../widgets/automations_settings_card.dart';
import '../widgets/glass_dialog.dart';
import '../widgets/glass_surface.dart';
import '../widgets/nara_api_keys_card.dart';
import '../widgets/sync_utils_settings_card.dart';
import '../widgets/tactile_press.dart';
import '../widgets/wallpaper_backdrop.dart';
import '../widgets/wallpaper_crop_sheet.dart';
import 'nara/nara_chat_sheet.dart';
import 'nara/nara_memory_sheet.dart';
import 'settings/monitor_ui_settings_screen.dart';

class SettingsScreen extends StatefulWidget {
  final ConnectionManager connectionManager;
  final QuickAccessController quickAccessController;
  final JarvisController? jarvisController;
  final PhoneMicController? phoneMicController;
  final AppThemePreset themePreset;
  final ValueChanged<AppThemePreset> onThemePresetChanged;
  final VoidCallback onScanQr;

  const SettingsScreen({
    super.key,
    required this.connectionManager,
    required this.quickAccessController,
    this.jarvisController,
    this.phoneMicController,
    required this.themePreset,
    required this.onThemePresetChanged,
    required this.onScanQr,
  });

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen>
    with SingleTickerProviderStateMixin {
  static const String _appVersion = '0.23.1';
  static const String _appBuildLabel = 'v0.23.1 (build 49)';
  static const String _githubLatestReleaseUrl =
      'https://api.github.com/repos/nethralis/coredeck/releases/latest';
  bool _exportingDebugLogs = false;

  late final TabController _tabController;
  late AppThemePreset _selectedPreset;
  int _lastSettingsTab = 0;
  bool _settingsEdgeHapticFired = false;

  bool _checkingUpdate = false;
  String? _updateStatus;
  bool _updateAvailable = false;
  String? _latestReleaseUrl;

  @override
  void initState() {
    super.initState();
    _selectedPreset = widget.themePreset;
    _tabController = TabController(length: 4, vsync: this)
      ..addListener(() {
        if (_tabController.index != _lastSettingsTab) {
          _lastSettingsTab = _tabController.index;
          HapticFeedback.selectionClick();
        }
        if (!_tabController.indexIsChanging && mounted) {
          setState(() {});
        }
      });
  }

  @override
  void didUpdateWidget(covariant SettingsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.themePreset != widget.themePreset) {
      _selectedPreset = widget.themePreset;
    }
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  void _selectTheme(AppThemePreset preset) {
    HapticFeedback.selectionClick();
    setState(() => _selectedPreset = preset);
    widget.onThemePresetChanged(preset);
  }

  Future<void> _confirmUnpair(BuildContext context) async {
    final confirmed = await showGlassConfirmDialog(
      context: context,
      title: 'Unpair device?',
      message:
          'The token in Android Keystore will be deleted and this device will be revoked from your PC if connected.',
      icon: Icons.link_off_rounded,
      cancelLabel: 'Cancel',
      confirmLabel: 'Unpair',
      danger: true,
    );

    if (confirmed == true) {
      await widget.connectionManager.unpairAndRevoke();
    }
  }

  static List<int> _parseSemver(String raw) {
    final cleaned = raw.trim().replaceFirst(RegExp(r'^[vV]'), '').split('-').first;
    final parts = cleaned.split('.');
    return [
      for (int i = 0; i < 3; i++)
        i < parts.length ? (int.tryParse(parts[i]) ?? 0) : 0,
    ];
  }

  static bool _isNewerVersion(String remoteTag, String localVersion) {
    final r = _parseSemver(remoteTag);
    final l = _parseSemver(localVersion);
    for (int i = 0; i < 3; i++) {
      if (r[i] != l[i]) return r[i] > l[i];
    }
    return false;
  }

  Future<void> _checkForUpdates() async {
    if (_checkingUpdate) return;
    HapticFeedback.selectionClick();
    setState(() {
      _checkingUpdate = true;
      _updateStatus = 'Checking latest release...';
      _updateAvailable = false;
      _latestReleaseUrl = null;
    });

    try {
      final resp = await http.get(
        Uri.parse(_githubLatestReleaseUrl),
        headers: const {
          'Accept': 'application/vnd.github+json',
          'User-Agent': 'CoreDeck-Android/$_appVersion',
        },
      ).timeout(const Duration(seconds: 10));

      if (!mounted) return;
      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body);
        if (data is Map<String, dynamic>) {
          final tag = (data['tag_name'] ?? '').toString().trim();
          final htmlUrl = (data['html_url'] ?? '').toString().trim();
          if (tag.isEmpty) {
            setState(() {
              _updateStatus = 'No public releases found.';
            });
          } else if (_isNewerVersion(tag, _appVersion)) {
            setState(() {
              _updateAvailable = true;
              _latestReleaseUrl =
                  htmlUrl.isNotEmpty ? htmlUrl : 'https://github.com/nethralis/coredeck/releases';
              _updateStatus = 'New version available: $tag';
            });
          } else {
            setState(() {
              _updateAvailable = false;
              _updateStatus = 'Qove v$_appVersion is up to date ($tag).';
            });
          }
        }
      } else {
        setState(() {
          _updateStatus = 'Update check failed (HTTP ${resp.statusCode}).';
        });
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _updateStatus = 'Could not reach GitHub Releases.';
      });
    } finally {
      if (mounted) setState(() => _checkingUpdate = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final accent = theme.colorScheme.primary;
    final muted = theme.colorScheme.secondary;

    return AnimatedBuilder(
      animation: UiStyleController.instance,
      builder: (context, _) {
        final uiCtrl = UiStyleController.instance;
        final hairline = theme.dividerColor;

        return ValueListenableBuilder<WallpaperConfig>(
          valueListenable: WallpaperPrefs.notifier,
          builder: (context, wpConfig, _) {
            final useTranslucentChrome = wpConfig.hasActiveWallpaper;
            return Stack(
              children: [
                if (useTranslucentChrome)
                  Positioned.fill(
                    child: WallpaperBackdrop(preset: _selectedPreset),
                  ),
                Scaffold(
                  backgroundColor: useTranslucentChrome
                      ? Colors.transparent
                      : theme.scaffoldBackgroundColor,
                  appBar: AppBar(
                    backgroundColor:
                        useTranslucentChrome ? Colors.transparent : null,
                    flexibleSpace: useTranslucentChrome
                        ? const CoreDeckFrostedAppBarBackground()
                        : null,
                title: const Text(
                  'Settings',
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 18,
                    letterSpacing: -0.3,
                  ),
                ),
                bottom: PreferredSize(
                  preferredSize: const Size.fromHeight(54),
                  child: RepaintBoundary(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 2, 16, 10),
                      child: _SettingsSegmentedTabBar(
                        controller: _tabController,
                        accent: accent,
                        muted: muted,
                      ),
                    ),
                  ),
                ),
              ),
              body: NotificationListener<ScrollNotification>(
                onNotification: (notification) {
                  if (notification.depth != 0) return false;
                  if (notification is ScrollStartNotification) {
                    _settingsEdgeHapticFired = false;
                  } else if (notification is ScrollUpdateNotification &&
                      notification.dragDetails != null) {
                    final m = notification.metrics;
                    final overscrolled = m.pixels < m.minScrollExtent - 18 ||
                        m.pixels > m.maxScrollExtent + 18;
                    if (overscrolled && !_settingsEdgeHapticFired) {
                      _settingsEdgeHapticFired = true;
                      HapticFeedback.selectionClick();
                    } else if (!overscrolled &&
                        m.pixels >= m.minScrollExtent &&
                        m.pixels <= m.maxScrollExtent) {
                      _settingsEdgeHapticFired = false;
                    }
                  } else if (notification is ScrollEndNotification) {
                    _settingsEdgeHapticFired = false;
                  }
                  return false;
                },
                child: TabBarView(
                  controller: _tabController,
                  children: [
                    _buildUmumTab(
                      context,
                      theme: theme,
                      isDark: isDark,
                      isGlass: false,
                      accent: accent,
                      muted: muted,
                      hairline: hairline,
                      uiCtrl: uiCtrl,
                    ),
                    _buildNaraAiTab(
                      context,
                      theme: theme,
                      accent: accent,
                      muted: muted,
                      hairline: hairline,
                    ),
                    MonitorUiSettingsView(
                      connectionManager: widget.connectionManager,
                    ),
                    _buildSistemTab(
                      context,
                      theme: theme,
                      accent: accent,
                      muted: muted,
                      hairline: hairline,
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
          },
        );
      },
    );
  }

  // =========================================================================
  // TAB 1: UMUM (Tema, Gaya UI, Custom HD Wallpaper, Floating Quick Access)
  // =========================================================================
  Widget _buildUmumTab(
    BuildContext context, {
    required ThemeData theme,
    required bool isDark,
    required bool isGlass,
    required Color accent,
    required Color muted,
    required Color hairline,
    required UiStyleController uiCtrl,
  }) {
    final qaCtrl = widget.quickAccessController;
    final activeActions = qaCtrl.actions;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 44),
      children: [
        // 1. Color Theme & Interface Style
        _SettingsSectionTitle(title: 'Appearance & style', muted: muted),
        const SizedBox(height: 10),
        GlassSurface(
          enableBlur: false,
          borderRadius: BorderRadius.circular(20),
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Expanded(
                    child: Text(
                      'Color theme',
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Text(
                    CoreDeckTheme.metaFor(_selectedPreset).name,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: accent,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              // Responsive Wrap layout — guaranteed zero overflow on any screen width
              LayoutBuilder(
                builder: (_, constraints) {
                  const spacing = 8.0;
                  final cols = constraints.maxWidth >= 420 ? 3 : 2;
                  final tileW =
                      (constraints.maxWidth - spacing * (cols - 1)) / cols;
                  return Wrap(
                    spacing: spacing,
                    runSpacing: spacing,
                    children: [
                      for (final meta in CoreDeckTheme.presets)
                        SizedBox(
                          width: tileW,
                          height: 66,
                          child: _ThemePresetTile(
                            meta: meta,
                            selected: meta.preset == _selectedPreset,
                            accent: accent,
                            onTap: () => _selectTheme(meta.preset),
                          ),
                        ),
                    ],
                  );
                },
              ),
              const SizedBox(height: 16),
              Divider(height: 1, color: hairline),
              const SizedBox(height: 14),
              Row(
                children: [
                  const Expanded(
                    child: Text(
                      'Interface style',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Text(
                    uiCtrl.isClassic ? 'Classic' : 'Warm Matte',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: accent,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: SegmentedButton<AppUiStyle>(
                  segments: const [
                    ButtonSegment(
                      value: AppUiStyle.matte,
                      icon: Icon(Icons.layers_rounded, size: 15),
                      label: Text('Matte'),
                    ),
                    ButtonSegment(
                      value: AppUiStyle.classic,
                      icon: Icon(Icons.crop_square_rounded, size: 15),
                      label: Text('Classic'),
                    ),
                  ],
                  selected: {uiCtrl.isClassic ? AppUiStyle.classic : AppUiStyle.matte},
                  onSelectionChanged: (set) {
                    HapticFeedback.selectionClick();
                    uiCtrl.setStyle(set.first);
                  },
                ),
              ),
            ],
          ),
        ),

        // 2. Custom HD Wallpaper + Crop/Zoom
        const SizedBox(height: 20),
        _SettingsSectionTitle(title: 'Background wallpaper', muted: muted),
        const SizedBox(height: 10),
        ValueListenableBuilder<WallpaperConfig>(
          valueListenable: WallpaperPrefs.notifier,
          builder: (context, wpConfig, _) {
            final hasWp = wpConfig.hasActiveWallpaper;
            final file =
                hasWp ? File(wpConfig.imagePath!) : null;
            final fileExists = file != null && file.existsSync();

            return GlassSurface(
              enableBlur: false,
              borderRadius: BorderRadius.circular(20),
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      // Preview Thumbnail
                      Container(
                        width: 52,
                        height: 72,
                        decoration: BoxDecoration(
                          color: isGlass
                              ? (isDark
                                  ? Colors.white.withValues(alpha: 0.06)
                                  : Colors.white.withValues(alpha: 0.65))
                              : theme.scaffoldBackgroundColor,
                          borderRadius: BorderRadius.circular(11),
                          border: Border.all(
                            color: hasWp
                                ? accent.withValues(alpha: 0.55)
                                : hairline,
                            width: 1,
                          ),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: fileExists
                            ? Stack(
                                fit: StackFit.expand,
                                children: [
                                  Image.file(
                                    file,
                                    key: ValueKey<int>(wpConfig.revision),
                                    fit: BoxFit.cover,
                                  ),
                                  if (wpConfig.scrimOpacity > 0.01)
                                    ColoredBox(
                                      color: (isDark
                                              ? Colors.black
                                              : const Color(0xFFF4F7FB))
                                          .withValues(
                                        alpha: wpConfig.scrimOpacity,
                                      ),
                                    ),
                                ],
                              )
                            : Icon(
                                Icons.wallpaper_rounded,
                                size: 22,
                                color: muted,
                              ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Custom HD Wallpaper',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              fileExists
                                  ? 'Active behind glass cards.'
                                  : 'Pick a photo from gallery, then crop & zoom.',
                              style: TextStyle(fontSize: 12, color: muted),
                            ),
                            const SizedBox(height: 10),
                            Row(
                              children: [
                                Expanded(
                                  child: FilledButton.tonalIcon(
                                    style: FilledButton.styleFrom(
                                      minimumSize: const Size(0, 36),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                      ),
                                    ),
                                    onPressed: () async {
                                      HapticFeedback.selectionClick();
                                      await showWallpaperCropSheet(context);
                                    },
                                    icon: const Icon(
                                      Icons.crop_rounded,
                                      size: 16,
                                    ),
                                    label: Text(
                                      fileExists ? 'Change' : 'Pick & crop',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontSize: 12),
                                    ),
                                  ),
                                ),
                                if (hasWp) ...[
                                  const SizedBox(width: 8),
                                  OutlinedButton(
                                    style: OutlinedButton.styleFrom(
                                      minimumSize: const Size(0, 36),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12,
                                      ),
                                    ),
                                    onPressed: () async {
                                      HapticFeedback.selectionClick();
                                      await WallpaperPrefs.clear();
                                    },
                                    child: const Text(
                                      'Reset',
                                      style: TextStyle(fontSize: 12),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  if (hasWp) ...[
                    const SizedBox(height: 14),
                    Divider(height: 1, color: hairline),
                    const SizedBox(height: 10),
                    _TabSliderRow(
                      label: 'Dim background (scrim)',
                      valueLabel: '${(wpConfig.scrimOpacity * 100).round()}%',
                      value: wpConfig.scrimOpacity,
                      min: 0.0,
                      max: 0.75,
                      divisions: 15,
                      accent: accent,
                      muted: muted,
                      onChanged: (v) => WallpaperPrefs.setScrimOpacity(v),
                    ),
                  ],
                ],
              ),
            );
          },
        ),

        // 3. Floating Quick Access
        const SizedBox(height: 20),
        _SettingsSectionTitle(title: 'Quick access', muted: muted),
        const SizedBox(height: 10),
        AnimatedBuilder(
          animation: qaCtrl,
          builder: (_, __) => GlassSurface(
            enableBlur: false,
            borderRadius: BorderRadius.circular(20),
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.widgets_outlined, size: 19, color: accent),
                    const SizedBox(width: 10),
                    const Expanded(
                      child: Text(
                        'Floating Quick Access',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Switch(
                      value: qaCtrl.enabled,
                      onChanged: (v) {
                        HapticFeedback.selectionClick();
                        qaCtrl.setEnabled(v);
                      },
                    ),
                  ],
                ),
                if (qaCtrl.enabled) ...[
                  const SizedBox(height: 12),
                  Divider(height: 1, color: hairline),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Active order (${activeActions.length})',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: muted,
                          ),
                        ),
                      ),
                      Text(
                        'Min. 1 action',
                        style: TextStyle(fontSize: 11, color: muted),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Container(
                    decoration: BoxDecoration(
                      color: isGlass
                          ? (isDark
                              ? Colors.white.withValues(alpha: 0.04)
                              : Colors.white.withValues(alpha: 0.54))
                          : theme.scaffoldBackgroundColor,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: hairline, width: 0.85),
                    ),
                    child: Column(
                      children: [
                        for (int i = 0; i < activeActions.length; i++) ...[
                          if (i > 0) Divider(height: 1, color: hairline),
                          _ActiveQuickActionRow(
                            meta: quickAccessMetaFor(activeActions[i]),
                            canMoveUp: i > 0,
                            canMoveDown: i < activeActions.length - 1,
                            canRemove: activeActions.length > 1,
                            accent: accent,
                            muted: muted,
                            onMoveUp: () {
                              HapticFeedback.selectionClick();
                              qaCtrl.moveAction(activeActions[i], -1);
                            },
                            onMoveDown: () {
                              HapticFeedback.selectionClick();
                              qaCtrl.moveAction(activeActions[i], 1);
                            },
                            onRemove: () {
                              HapticFeedback.selectionClick();
                              qaCtrl.toggleAction(activeActions[i], false);
                            },
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    'Choose quick actions',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: muted,
                    ),
                  ),
                  const SizedBox(height: 8),
                  GridView.builder(
                    itemCount: allQuickAccessActions.length,
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 2,
                      mainAxisSpacing: 8,
                      crossAxisSpacing: 8,
                      childAspectRatio: 2.8,
                    ),
                    itemBuilder: (_, idx) {
                      final meta = allQuickAccessActions[idx];
                      final selected = activeActions.contains(meta.id);
                      return TactilePress(
                        onTap: () {
                          HapticFeedback.selectionClick();
                          qaCtrl.toggleAction(meta.id, !selected);
                        },
                        pressedScale: 0.96,
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 160),
                          curve: const Cubic(0.23, 1.0, 0.32, 1.0),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: selected
                                ? accent.withValues(
                                    alpha: isDark ? 0.18 : 0.12,
                                  )
                                : (isGlass
                                    ? (isDark
                                        ? Colors.white.withValues(alpha: 0.04)
                                        : Colors.white.withValues(alpha: 0.54))
                                    : theme.scaffoldBackgroundColor),
                            borderRadius: BorderRadius.circular(11),
                            border: Border.all(
                              color: selected
                                  ? accent.withValues(alpha: 0.65)
                                  : hairline,
                              width: selected ? 1.2 : 0.9,
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                meta.icon,
                                size: 16,
                                color: selected ? accent : muted,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  meta.shortLabel,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: selected
                                        ? FontWeight.w600
                                        : FontWeight.w500,
                                    color: selected ? accent : null,
                                  ),
                                ),
                              ),
                              Icon(
                                selected
                                    ? Icons.check_circle_rounded
                                    : Icons.add_circle_outline_rounded,
                                size: 16,
                                color: selected
                                    ? accent
                                    : muted.withValues(alpha: 0.65),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton.icon(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: () {
                        qaCtrl.resetPosition();
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text(
                              'Floating button position reset to bottom right.',
                            ),
                            duration: Duration(milliseconds: 1400),
                          ),
                        );
                      },
                      icon: const Icon(Icons.my_location_rounded, size: 15),
                      label: const Text(
                        'Reset position',
                        style: TextStyle(fontSize: 12),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }

  // =========================================================================
  // TAB 2: NARA AI (Voice Controls, Memory, Multi-Provider API Keys Card)
  // =========================================================================
  Widget _buildNaraAiTab(
    BuildContext context, {
    required ThemeData theme,
    required Color accent,
    required Color muted,
    required Color hairline,
  }) {
    final jarvis = widget.jarvisController;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 44),
      children: [
        if (jarvis != null) ...[
          _SettingsSectionTitle(title: 'Voice assistant & memory', muted: muted),
          const SizedBox(height: 10),
          AnimatedBuilder(
            animation: jarvis,
            builder: (_, __) => GlassSurface(
              enableBlur: false,
              borderRadius: BorderRadius.circular(20),
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.graphic_eq_rounded, size: 20, color: accent),
                      const SizedBox(width: 10),
                      const Expanded(
                        child: Text(
                          'Nara Assistant',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      Switch(
                        value: jarvis.enabled,
                        onChanged: (v) {
                          HapticFeedback.selectionClick();
                          jarvis.setEnabled(v);
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: _ActionPillButton(
                          icon: Icons.forum_outlined,
                          label: 'Nara Chat',
                          accent: accent,
                          primaryTint: true,
                          onTap: () => showNaraChatSheet(context, jarvis),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: _ActionPillButton(
                          icon: Icons.psychology_alt_outlined,
                          label: 'Nara Memory',
                          accent: accent,
                          onTap: () => showNaraMemorySheet(
                            context,
                            widget.connectionManager,
                            jarvisController: jarvis,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (jarvis.enabled) ...[
                    const SizedBox(height: 14),
                    Divider(height: 1, color: hairline),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      title: const Text(
                        'Mute Nara voice',
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      subtitle: Text(
                        jarvis.muteNaraVoice
                            ? 'Replies appear as text without TTS audio.'
                            : 'Nara replies with TTS voice and text.',
                        style: TextStyle(fontSize: 11.5, color: muted),
                      ),
                      value: jarvis.muteNaraVoice,
                      onChanged: (v) {
                        HapticFeedback.selectionClick();
                        jarvis.setMuteNaraVoice(v);
                      },
                    ),
                    Divider(height: 1, color: hairline),
                    const SizedBox(height: 12),
                    Text(
                      'Voice input mode',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: muted,
                      ),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: SegmentedButton<NaraInputMode>(
                        segments: const [
                          ButtonSegment(
                            value: NaraInputMode.holdToTalk,
                            icon: Icon(Icons.touch_app_rounded, size: 15),
                            label: Text('Hold'),
                          ),
                          ButtonSegment(
                            value: NaraInputMode.handsFree,
                            icon: Icon(Icons.hearing_rounded, size: 15),
                            label: Text('Hands-Free'),
                          ),
                          ButtonSegment(
                            value: NaraInputMode.tapToToggle,
                            icon: Icon(Icons.mic_rounded, size: 15),
                            label: Text('Tap'),
                          ),
                        ],
                        selected: {jarvis.inputMode},
                        onSelectionChanged: (set) {
                          HapticFeedback.selectionClick();
                          jarvis.setInputMode(set.first);
                        },
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      jarvis.isHandsFreeMode
                          ? 'Auto dB Gate: listens automatically above the dB threshold.'
                          : (jarvis.isHoldToTalk
                              ? 'Hold orb to speak, release to send.'
                              : 'Tap orb once to start, tap again to send.'),
                      style: TextStyle(fontSize: 11.5, color: muted),
                    ),
                    if (jarvis.isHandsFreeMode) ...[
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.04),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: hairline),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(
                                  jarvis.handsFreeQuickMuted
                                      ? Icons.mic_off_rounded
                                      : (jarvis.isHandsFreeGateOpen
                                          ? Icons.graphic_eq_rounded
                                          : Icons.hearing_rounded),
                                  size: 15,
                                  color: jarvis.handsFreeQuickMuted
                                      ? const Color(0xFFD9A773)
                                      : (jarvis.isHandsFreeGateOpen
                                          ? const Color(0xFF8FB573)
                                          : accent),
                                ),
                                const SizedBox(width: 6),
                                const Expanded(
                                  child: Text(
                                    'Auto dB Gate',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                Text(
                                  '${jarvis.liveMicDb.toStringAsFixed(1)} dB',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    fontFamily: 'monospace',
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                    color: jarvis.liveMicDb >= jarvis.handsFreeThresholdDb
                                        ? const Color(0xFF8FB573)
                                        : muted,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                InkWell(
                                  borderRadius: BorderRadius.circular(999),
                                  onTap: () {
                                    HapticFeedback.selectionClick();
                                    jarvis.setHandsFreeQuickMuted(!jarvis.handsFreeQuickMuted);
                                  },
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 9,
                                      vertical: 4,
                                    ),
                                    decoration: BoxDecoration(
                                      color: jarvis.handsFreeQuickMuted
                                          ? const Color(0xFFD9A773).withValues(alpha: 0.18)
                                          : Colors.white.withValues(alpha: 0.07),
                                      borderRadius: BorderRadius.circular(999),
                                      border: Border.all(
                                        color: jarvis.handsFreeQuickMuted
                                            ? const Color(0xFFD9A773).withValues(alpha: 0.55)
                                            : hairline,
                                      ),
                                    ),
                                    child: Text(
                                      jarvis.handsFreeQuickMuted ? 'Muted' : 'Quick mute',
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w600,
                                        color: jarvis.handsFreeQuickMuted
                                            ? const Color(0xFFD9A773)
                                            : muted,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            // Live dB meter bar with threshold marker
                            LayoutBuilder(
                              builder: (ctx, box) {
                                final barW = box.maxWidth;
                                final meterFrac =
                                    JarvisController.dbToMeterFraction(jarvis.liveMicDb);
                                final threshFrac = JarvisController.dbToMeterFraction(
                                  jarvis.handsFreeThresholdDb,
                                );
                                final aboveGate =
                                    jarvis.liveMicDb >= jarvis.handsFreeThresholdDb &&
                                    !jarvis.handsFreeQuickMuted;
                                return SizedBox(
                                  height: 12,
                                  child: Stack(
                                    alignment: Alignment.centerLeft,
                                    children: [
                                      ClipRRect(
                                        borderRadius: BorderRadius.circular(999),
                                        child: Container(
                                          height: 8,
                                          width: barW,
                                          color: hairline,
                                          alignment: Alignment.centerLeft,
                                          child: AnimatedContainer(
                                            duration: const Duration(milliseconds: 90),
                                            width: (barW * meterFrac).clamp(4.0, barW),
                                            decoration: BoxDecoration(
                                              color: aboveGate
                                                  ? const Color(0xFF8FB573)
                                                  : accent.withValues(alpha: 0.65),
                                              borderRadius: BorderRadius.circular(999),
                                            ),
                                          ),
                                        ),
                                      ),
                                      Positioned(
                                        left: (barW * threshFrac - 1.5).clamp(0.0, barW - 3.0),
                                        child: Container(
                                          width: 3,
                                          height: 12,
                                          decoration: BoxDecoration(
                                            color: const Color(0xFFD9A773),
                                            borderRadius: BorderRadius.circular(2),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                );
                              },
                            ),
                            const SizedBox(height: 8),
                            _TabSliderRow(
                              label: 'dB Gate threshold',
                              valueLabel: '${jarvis.handsFreeThresholdDb.round()} dB',
                              value: jarvis.handsFreeThresholdDb,
                              min: JarvisController.minHandsFreeDb,
                              max: JarvisController.maxHandsFreeDb,
                              divisions: 40,
                              accent: accent,
                              muted: muted,
                              onChanged: (v) => jarvis.setHandsFreeThresholdDb(v),
                            ),
                            const SizedBox(height: 6),
                            Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      const Text(
                                        'Auto Barge-In',
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        'Interrupt Nara when you speak (+14 dB, >=400ms). Turn off in noisy places.',
                                        style: TextStyle(
                                          fontSize: 11,
                                          height: 1.32,
                                          color: muted,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Switch(
                                  key: const ValueKey('settings_auto_barge_in_switch'),
                                  value: jarvis.handsFreeAutoBargeInEnabled,
                                  onChanged: (v) {
                                    HapticFeedback.selectionClick();
                                    jarvis.setHandsFreeAutoBargeInEnabled(v);
                                  },
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(
                              'Tip: use Quick mute when PC speakers are loud so speaker audio does not trigger Hands-Free.',
                              style: TextStyle(
                                fontSize: 11,
                                height: 1.38,
                                color: const Color(0xFFD9A773).withValues(alpha: 0.88),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    Text(
                      'Nara voice tone',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: muted,
                      ),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: SegmentedButton<String>(
                        segments: const [
                          ButtonSegment(
                            value: 'casual',
                            label: Text('Casual'),
                          ),
                          ButtonSegment(
                            value: 'neutral',
                            label: Text('Neutral'),
                          ),
                        ],
                        selected: {jarvis.personaTone},
                        onSelectionChanged: (set) {
                          HapticFeedback.selectionClick();
                          jarvis.setPersonaTone(set.first);
                        },
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'Speech recognition language',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: muted,
                      ),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: SegmentedButton<String>(
                        segments: const [
                          ButtonSegment(
                            value: 'id_ID',
                            label: Text('Indonesian'),
                          ),
                          ButtonSegment(
                            value: 'en_US',
                            label: Text('English'),
                          ),
                        ],
                        selected: {jarvis.isEnglish ? 'en_US' : 'id_ID'},
                        onSelectionChanged: (set) {
                          HapticFeedback.selectionClick();
                          jarvis.setLocale(set.first);
                        },
                      ),
                    ),
                    const SizedBox(height: 10),
                    Divider(height: 1, color: hairline),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      title: const Text(
                        'Wake Word "Nara"',
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      subtitle: Text(
                        'Active only while the app is open.',
                        style: TextStyle(fontSize: 11.5, color: muted),
                      ),
                      value: jarvis.wakeWordEnabled,
                      onChanged: (v) {
                        HapticFeedback.selectionClick();
                        jarvis.setWakeWordEnabled(v);
                      },
                    ),
                    Divider(height: 1, color: hairline),
                    const SizedBox(height: 10),
                    AnimatedBuilder(
                      animation: AutoHideTabController.instance,
                      builder: (_, __) {
                        final tabPrefs = AutoHideTabController.instance;
                        return Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _TabSliderRow(
                              label: 'Nara Orb size',
                              valueLabel: '${tabPrefs.orbSize.round()} dp',
                              value: tabPrefs.orbSize,
                              min: AutoHideTabController.minOrbSize,
                              max: AutoHideTabController.maxOrbSize,
                              divisions: 22,
                              accent: accent,
                              muted: muted,
                              onChanged: tabPrefs.setOrbSize,
                            ),
                            const SizedBox(height: 6),
                            _TabSliderRow(
                              label: 'Nara Orb opacity',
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
                      },
                    ),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton.icon(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: () {
                          jarvis.resetPosition();
                          AutoHideTabController.instance
                              .setCustomOrbNormPos(null);
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text('Nara Orb position reset.'),
                              duration: Duration(milliseconds: 1400),
                            ),
                          );
                        },
                        icon: const Icon(Icons.my_location_rounded, size: 15),
                        label: const Text(
                          'Reset orb position',
                          style: TextStyle(fontSize: 12),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
        ],

        _SettingsSectionTitle(title: 'Provider & API Keys', muted: muted),
        const SizedBox(height: 10),
        NaraApiKeysCard(connectionManager: widget.connectionManager),
      ],
    );
  }

  // =========================================================================
  // TAB 4: SISTEM (Connection & Pairing, Automations, Auto-Update, About)
  // =========================================================================
  Widget _buildSistemTab(
    BuildContext context, {
    required ThemeData theme,
    required Color accent,
    required Color muted,
    required Color hairline,
  }) {
    final creds = widget.connectionManager.credentials;
    final agentVer = widget.connectionManager.status.agentVersion;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 44),
      children: [
        // 1. Connection & Pairing
        _SettingsSectionTitle(title: 'Connection & pairing', muted: muted),
        const SizedBox(height: 10),
        GlassSurface(
          enableBlur: false,
          borderRadius: BorderRadius.circular(20),
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (creds == null) ...[
                Text(
                  'No PC paired yet.',
                  style: TextStyle(fontSize: 13, color: muted),
                ),
              ] else ...[
                _InfoRow(label: 'Host PC', value: creds.hostName),
                Divider(height: 14, color: hairline),
                _InfoRow(
                  label: 'LAN IP',
                  value: creds.lanIps.isEmpty
                      ? 'USB Only'
                      : creds.lanIps.join(', '),
                ),
                Divider(height: 14, color: hairline),
                _InfoRow(label: 'Port', value: '${creds.port}'),
                Divider(height: 14, color: hairline),
                _InfoRow(
                  label: 'Client ID',
                  value:
                      '${creds.clientId.substring(0, creds.clientId.length.clamp(0, 12))}...',
                ),
                Divider(height: 14, color: hairline),
                const _InfoRow(
                  label: 'Storage',
                  value: 'Android Keystore (HMAC-SHA256)',
                ),
              ],
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: widget.onScanQr,
                      icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
                      label: Text(
                        creds == null ? 'Pair QR' : 'Re-pair',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  if (creds != null) ...[
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton.tonalIcon(
                        onPressed: () => _confirmUnpair(context),
                        icon: const Icon(Icons.link_off_rounded, size: 18),
                        label: const Text(
                          'Unpair PC',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),

        // 2. Live Mic Diagnostic (VB-Cable status, active Windows default mic, live volume meter)
        if (widget.phoneMicController != null) ...[
          const SizedBox(height: 20),
          _SettingsSectionTitle(title: 'Live Mic Diagnostic', muted: muted),
          const SizedBox(height: 10),
          _LiveMicDiagnosticCard(
            mic: widget.phoneMicController!,
            online: widget.connectionManager.status.isOnline,
            accent: accent,
            muted: muted,
            hairline: hairline,
          ),
        ],

        // 2b. Clipboard Sync & Daily Utilities (2-Way Image, OTP, Shizuku, Ring Phone)
        const SizedBox(height: 20),
        _SettingsSectionTitle(title: 'Sync & daily utilities', muted: muted),
        const SizedBox(height: 10),
        const SyncUtilsSettingsCard(),

        // 3. Automations PC
        const SizedBox(height: 20),
        _SettingsSectionTitle(title: 'PC automations', muted: muted),
        const SizedBox(height: 10),
        AutomationsSettingsCard(connectionManager: widget.connectionManager),

        // 3. Auto-Update & Info/About
        const SizedBox(height: 20),
        _SettingsSectionTitle(title: 'Updates & about', muted: muted),
        const SizedBox(height: 10),
        GlassSurface(
          enableBlur: false,
          borderRadius: BorderRadius.circular(20),
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.info_outline_rounded, size: 19, color: accent),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      'Qove v$_appVersion · by Qeifry',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              const _InfoRow(label: 'App version', value: _appBuildLabel),
              Divider(height: 14, color: hairline),
              _InfoRow(
                label: 'PC Agent version',
                value: agentVer != null && agentVer.isNotEmpty
                    ? 'v$agentVer'
                    : (widget.connectionManager.status.isOnline
                        ? 'Connected'
                        : 'Offline'),
              ),
              if (_updateStatus != null) ...[
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 11,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: (_updateAvailable ? accent : muted)
                        .withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: (_updateAvailable ? accent : muted)
                          .withValues(alpha: 0.30),
                      width: 0.85,
                    ),
                  ),
                  child: Text(
                    _updateStatus!,
                    style: TextStyle(
                      fontSize: 12,
                      color: _updateAvailable
                          ? accent
                          : theme.colorScheme.onSurface,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _checkingUpdate ? null : _checkForUpdates,
                      icon: _checkingUpdate
                          ? SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: accent,
                              ),
                            )
                          : const Icon(Icons.system_update_rounded, size: 17),
                      label: Text(
                        _checkingUpdate ? 'Checking...' : 'Check updates',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  if (_updateAvailable && _latestReleaseUrl != null) ...[
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: () {
                          NativeMediaBridge.openExternalUrl(_latestReleaseUrl!);
                        },
                        icon: const Icon(Icons.open_in_new_rounded, size: 16),
                        label: const Text(
                          'Download',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  key: const ValueKey('settings_export_debug_log_btn'),
                  onPressed: (_exportingDebugLogs || !widget.connectionManager.status.isOnline)
                      ? null
                      : _exportDebugLogs,
                  icon: _exportingDebugLogs
                      ? SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: accent,
                          ),
                        )
                      : const Icon(Icons.bug_report_outlined, size: 17),
                  label: Text(
                    _exportingDebugLogs ? 'Preparing log ZIP...' : 'Export debug logs',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Future<void> _exportDebugLogs() async {
    final baseUrl = widget.connectionManager.status.activeBaseUrl;
    final creds = widget.connectionManager.credentials;
    if (baseUrl == null || creds == null || !widget.connectionManager.status.isOnline) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('PC is offline, cannot export logs.')),
        );
      }
      return;
    }

    setState(() => _exportingDebugLogs = true);
    try {
      final zipBytes = await widget.connectionManager.apiClient.signedGetBytes(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/debug/logs/export',
        creds: creds,
        timeout: const Duration(seconds: 12),
      );
      final tempDir = await getTemporaryDirectory();
      final ts = DateTime.now().toIso8601String().replaceAll(RegExp(r'[:.]'), '-');
      final file = File('${tempDir.path}/qove-debug-v$_appVersion-$ts.zip');
      await file.writeAsBytes(zipBytes, flush: true);

      await Share.shareXFiles(
        [XFile(file.path, mimeType: 'application/zip')],
        subject: 'Qove Debug Log v$_appVersion',
        text: 'Qove v$_appVersion (by Qeifry) Debug Logs (last 200 lines, all secrets redacted).',
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to export debug logs: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _exportingDebugLogs = false);
    }
  }
}

/// Live Mic Diagnostic card in Settings (0% idle CPU when Settings is closed):
/// polls `/api/v1/media/mic/diagnostic` every 400ms while mounted & online to render
/// VB-Cable status, active Windows default recording mic, live volume meter bar + dB,
/// and quick Phone-as-Mic toggle test.
class _LiveMicDiagnosticCard extends StatefulWidget {
  final PhoneMicController mic;
  final bool online;
  final Color accent;
  final Color muted;
  final Color hairline;

  const _LiveMicDiagnosticCard({
    required this.mic,
    required this.online,
    required this.accent,
    required this.muted,
    required this.hairline,
  });

  @override
  State<_LiveMicDiagnosticCard> createState() => _LiveMicDiagnosticCardState();
}

class _LiveMicDiagnosticCardState extends State<_LiveMicDiagnosticCard> {
  Timer? _pollTimer;

  @override
  void initState() {
    super.initState();
    if (widget.online) {
      unawaited(widget.mic.pollLiveDiagnostic());
      _startPolling();
    }
  }

  @override
  void didUpdateWidget(covariant _LiveMicDiagnosticCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.online && !oldWidget.online) {
      unawaited(widget.mic.pollLiveDiagnostic());
      _startPolling();
    } else if (!widget.online && oldWidget.online) {
      _pollTimer?.cancel();
      _pollTimer = null;
    }
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(milliseconds: 420), (_) {
      if (mounted && widget.online) {
        unawaited(widget.mic.pollLiveDiagnostic());
      }
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mic = widget.mic;
    final online = widget.online;
    final accent = widget.accent;
    final muted = widget.muted;
    final hairline = widget.hairline;
    const amber = Color(0xFFD9A773);
    const emerald = Color(0xFF8FB573);

    return AnimatedBuilder(
      animation: mic,
      builder: (context, _) {
        final vbOk = mic.vbCableDetected;
        final badgeColor = !online ? muted : (vbOk ? emerald : amber);
        final badgeText = !online
            ? 'PC Offline'
            : (vbOk ? 'VB-Cable ready' : 'VB-Cable not installed');
        final liveLevel = online
            ? (mic.isActive
                ? (mic.level > mic.diagnosticLevel ? mic.level : mic.diagnosticLevel)
                : mic.diagnosticLevel)
            : 0.0;
        final liveDb = online ? mic.diagnosticDb : -60.0;
        final meterColor = liveLevel > 0.80
            ? const Color(0xFFD16969)
            : (liveLevel > 0.45 ? amber : emerald);

        return GlassSurface(
          enableBlur: false,
          borderRadius: BorderRadius.circular(20),
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                    decoration: BoxDecoration(
                      color: badgeColor.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: badgeColor.withValues(alpha: 0.42)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          !online
                              ? Icons.cloud_off_rounded
                              : (vbOk
                                  ? Icons.check_circle_rounded
                                  : Icons.warning_amber_rounded),
                          size: 13.5,
                          color: badgeColor,
                        ),
                        const SizedBox(width: 5),
                        Text(
                          badgeText,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: badgeColor,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    tooltip: 'Refresh diagnostic',
                    visualDensity: VisualDensity.compact,
                    onPressed: online
                        ? () {
                            HapticFeedback.selectionClick();
                            mic.pollLiveDiagnostic();
                          }
                        : null,
                    icon: Icon(
                      Icons.refresh_rounded,
                      size: 18,
                      color: online ? accent : muted,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                !online
                    ? 'Connect to your PC to monitor VB-Cable, default mic, and live volume meter.'
                    : (mic.statusMessage ??
                        (vbOk
                            ? 'When Phone Mic is on, Windows default mic switches to CABLE Output and restores when off.'
                            : 'VB-Cable is not installed. Install VB-Audio Virtual Cable so Phone Mic appears as a Windows microphone.')),
                style: TextStyle(
                  fontSize: 12.5,
                  height: 1.42,
                  color: (!online || vbOk) ? muted : amber,
                ),
              ),
              if (online) ...[
                const SizedBox(height: 12),
                // Live Volume Meter bar
                Row(
                  children: [
                    Icon(
                      mic.isActive ? Icons.mic_rounded : Icons.graphic_eq_rounded,
                      size: 15,
                      color: mic.isActive ? emerald : muted,
                    ),
                    const SizedBox(width: 6),
                    const Expanded(
                      child: Text(
                        'Live Volume Meter',
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                      ),
                    ),
                    Text(
                      '${liveDb.toStringAsFixed(1)} dB',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        fontFamily: 'monospace',
                        fontFeatures: const [FontFeature.tabularFigures()],
                        color: liveLevel > 0.05 ? meterColor : muted,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: Container(
                    height: 8,
                    color: hairline,
                    alignment: Alignment.centerLeft,
                    child: FractionallySizedBox(
                      widthFactor: liveLevel.clamp(0.02, 1.0),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 120),
                        decoration: BoxDecoration(
                          color: meterColor,
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Divider(height: 1, color: hairline),
                const SizedBox(height: 10),
                _InfoRow(
                  label: 'CABLE Input (Output)',
                  value: mic.cableInputDetected ? 'Detected' : 'Not found',
                ),
                Divider(height: 14, color: hairline),
                _InfoRow(
                  label: 'CABLE Output (Mic)',
                  value: mic.cableOutputDetected ? 'Detected' : 'Not found',
                ),
                Divider(height: 14, color: hairline),
                _InfoRow(
                  label: 'Active default mic',
                  value: mic.activeDefaultCaptureDevice ?? 'Not detected',
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.tonalIcon(
                        onPressed: mic.isConnecting
                            ? null
                            : () async {
                                HapticFeedback.mediumImpact();
                                await mic.toggle();
                                await mic.pollLiveDiagnostic();
                              },
                        icon: Icon(
                          mic.isActive ? Icons.mic_off_rounded : Icons.mic_rounded,
                          size: 16,
                        ),
                        label: Text(
                          mic.isActive ? 'Stop Phone Mic' : 'Test Phone Mic',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    if (!vbOk) ...[
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () {
                            NativeMediaBridge.openExternalUrl('https://vb-audio.com/Cable/');
                          },
                          icon: const Icon(Icons.open_in_new_rounded, size: 15),
                          label: const Text(
                            'VB-Cable',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _SettingsSegmentedTabBar extends StatelessWidget {
  final TabController controller;
  final Color accent;
  final Color muted;

  const _SettingsSegmentedTabBar({
    required this.controller,
    required this.accent,
    required this.muted,
  });

  static const _tabs = [
    (label: 'General', icon: Icons.tune_rounded),
    (label: 'Nara AI', icon: Icons.graphic_eq_rounded),
    (label: 'Monitor UI', icon: Icons.monitor_rounded),
    (label: 'System', icon: Icons.settings_suggest_outlined),
  ];

  @override
  Widget build(BuildContext context) {
    return GlassSurface(
      enableBlur: false,
      showShadow: false,
      borderRadius: BorderRadius.circular(22),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
      child: SizedBox(
        height: 38,
        child: AnimatedBuilder(
          animation: controller,
          builder: (context, _) {
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onHorizontalDragEnd: (details) {
                final v = details.primaryVelocity ?? 0.0;
                if (v < -180 && controller.index < _tabs.length - 1) {
                  HapticFeedback.selectionClick();
                  controller.animateTo(
                    controller.index + 1,
                    duration: const Duration(milliseconds: 220),
                    curve: const Cubic(0.23, 1.0, 0.32, 1.0),
                  );
                } else if (v > 180 && controller.index > 0) {
                  HapticFeedback.selectionClick();
                  controller.animateTo(
                    controller.index - 1,
                    duration: const Duration(milliseconds: 220),
                    curve: const Cubic(0.23, 1.0, 0.32, 1.0),
                  );
                } else {
                  HapticFeedback.selectionClick();
                }
              },
              child: Row(
                children: [
                  for (int i = 0; i < _tabs.length; i++)
                    Expanded(
                      child: TactilePress(
                        onTap: () {
                          HapticFeedback.selectionClick();
                          controller.animateTo(
                            i,
                            duration: const Duration(milliseconds: 220),
                            curve: const Cubic(0.23, 1.0, 0.32, 1.0),
                          );
                        },
                        pressedScale: 0.96,
                        haptic: TactileHaptic.none,
                        child: Center(
                          child: AnimatedScale(
                            duration: const Duration(milliseconds: 160),
                            curve: Curves.easeOutCubic,
                            scale: controller.index == i ? 1.03 : 1.0,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 4),
                              child: Text(
                                _tabs[i].label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: controller.index == i
                                      ? FontWeight.w600
                                      : FontWeight.w500,
                                  color: controller.index == i ? accent : muted,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

class _SettingsSectionTitle extends StatelessWidget {
  final String title;
  final Color muted;

  const _SettingsSectionTitle({
    required this.title,
    required this.muted,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: Text(
        title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          letterSpacing: -0.1,
          color: muted,
        ),
      ),
    );
  }
}

class _ActionPillButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color accent;
  final bool primaryTint;
  final VoidCallback onTap;

  const _ActionPillButton({
    required this.icon,
    required this.label,
    required this.accent,
    this.primaryTint = false,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return TactilePress(
      onTap: onTap,
      pressedScale: 0.96,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: primaryTint
              ? accent.withValues(alpha: isDark ? 0.18 : 0.12)
              : theme.scaffoldBackgroundColor,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: primaryTint
                ? accent.withValues(alpha: 0.36)
                : theme.dividerColor,
            width: 0.9,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 17, color: accent),
            const SizedBox(width: 7),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: primaryTint ? accent : theme.colorScheme.onSurface,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ThemePresetTile extends StatelessWidget {
  final AppThemeMeta meta;
  final bool selected;
  final Color accent;
  final VoidCallback onTap;

  const _ThemePresetTile({
    required this.meta,
    required this.selected,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final isGlass = UiStyleController.instance.isGlass;

    return TactilePress(
      onTap: onTap,
      pressedScale: 0.965,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        curve: const Cubic(0.23, 1.0, 0.32, 1.0),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
        decoration: BoxDecoration(
          color: selected
              ? accent.withValues(alpha: isDark ? 0.14 : 0.09)
              : (isGlass
                  ? (isDark
                      ? Colors.white.withValues(alpha: 0.045)
                      : Colors.white.withValues(alpha: 0.56))
                  : theme.scaffoldBackgroundColor),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected
                ? accent.withValues(alpha: 0.82)
                : (isGlass
                    ? (isDark
                        ? Colors.white.withValues(alpha: 0.10)
                        : Colors.white.withValues(alpha: 0.78))
                    : theme.dividerColor),
            width: selected ? 1.45 : 0.9,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Row(
              children: [
                Container(
                  width: 44,
                  height: 20,
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    color: meta.bg,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: meta.border, width: 1),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Container(
                          decoration: BoxDecoration(
                            color: meta.surface,
                            borderRadius: BorderRadius.circular(3),
                          ),
                        ),
                      ),
                      const SizedBox(width: 3),
                      Container(
                        width: 10,
                        decoration: BoxDecoration(
                          color: meta.primary,
                          borderRadius: BorderRadius.circular(3),
                        ),
                      ),
                      if (meta.tertiary != meta.primary) ...[
                        const SizedBox(width: 2),
                        Container(
                          width: 6,
                          decoration: BoxDecoration(
                            color: meta.tertiary,
                            borderRadius: BorderRadius.circular(3),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const Spacer(),
                Icon(
                  selected
                      ? Icons.check_circle_rounded
                      : Icons.radio_button_unchecked_rounded,
                  size: 16,
                  color: selected
                      ? accent
                      : theme.colorScheme.secondary.withValues(alpha: 0.45),
                ),
              ],
            ),
            Text(
              meta.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: selected ? accent : theme.colorScheme.onSurface,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ActiveQuickActionRow extends StatelessWidget {
  final QuickAccessActionMeta meta;
  final bool canMoveUp;
  final bool canMoveDown;
  final bool canRemove;
  final Color accent;
  final Color muted;
  final VoidCallback onMoveUp;
  final VoidCallback onMoveDown;
  final VoidCallback onRemove;

  const _ActiveQuickActionRow({
    required this.meta,
    required this.canMoveUp,
    required this.canMoveDown,
    required this.canRemove,
    required this.accent,
    required this.muted,
    required this.onMoveUp,
    required this.onMoveDown,
    required this.onRemove,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      child: Row(
        children: [
          Icon(meta.icon, size: 16, color: accent),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              meta.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
            ),
          ),
          IconButton(
            tooltip: 'Move up',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
            onPressed: canMoveUp ? onMoveUp : null,
            icon: Icon(
              Icons.keyboard_arrow_up_rounded,
              size: 18,
              color: canMoveUp ? muted : muted.withValues(alpha: 0.28),
            ),
          ),
          IconButton(
            tooltip: 'Move down',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
            onPressed: canMoveDown ? onMoveDown : null,
            icon: Icon(
              Icons.keyboard_arrow_down_rounded,
              size: 18,
              color: canMoveDown ? muted : muted.withValues(alpha: 0.28),
            ),
          ),
          IconButton(
            tooltip: canRemove ? 'Remove from menu' : 'Minimum 1 active action',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
            onPressed: canRemove ? onRemove : null,
            icon: Icon(
              Icons.close_rounded,
              size: 16,
              color: canRemove
                  ? Theme.of(context).colorScheme.error
                  : muted.withValues(alpha: 0.28),
            ),
          ),
        ],
      ),
    );
  }
}

class _TabSliderRow extends StatelessWidget {
  final String label;
  final String valueLabel;
  final double value;
  final double min;
  final double max;
  final int divisions;
  final Color accent;
  final Color muted;
  final ValueChanged<double> onChanged;

  const _TabSliderRow({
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
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              label,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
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

class _InfoRow extends StatelessWidget {
  final String label;
  final String value;

  const _InfoRow({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          label,
          style: TextStyle(fontSize: 12.5, color: theme.colorScheme.secondary),
        ),
        const SizedBox(width: 12),
        Flexible(
          child: Text(
            value,
            textAlign: TextAlign.right,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );
  }
}
