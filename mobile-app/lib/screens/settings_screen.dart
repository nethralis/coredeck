import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/auto_hide_tab_prefs.dart';
import '../core/connection_manager.dart';
import '../core/jarvis_controller.dart';
import '../core/quick_access_prefs.dart';
import '../core/ui_style_prefs.dart';
import '../theme/coredeck_theme.dart';
import '../widgets/automations_settings_card.dart';
import '../widgets/glass_surface.dart';
import '../widgets/nara_api_keys_card.dart';
import '../widgets/tactile_press.dart';
import 'nara/nara_chat_sheet.dart';
import 'nara/nara_memory_sheet.dart';
import 'settings/monitor_ui_settings_screen.dart';

class SettingsScreen extends StatefulWidget {
  final ConnectionManager connectionManager;
  final QuickAccessController quickAccessController;
  final JarvisController? jarvisController;
  final AppThemePreset themePreset;
  final ValueChanged<AppThemePreset> onThemePresetChanged;
  final VoidCallback onScanQr;

  const SettingsScreen({
    super.key,
    required this.connectionManager,
    required this.quickAccessController,
    this.jarvisController,
    required this.themePreset,
    required this.onThemePresetChanged,
    required this.onScanQr,
  });

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late AppThemePreset _selectedPreset;

  @override
  void initState() {
    super.initState();
    _selectedPreset = widget.themePreset;
  }

  @override
  void didUpdateWidget(covariant SettingsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.themePreset != widget.themePreset) {
      _selectedPreset = widget.themePreset;
    }
  }

  void _selectTheme(AppThemePreset preset) {
    HapticFeedback.selectionClick();
    setState(() => _selectedPreset = preset);
    widget.onThemePresetChanged(preset);
  }

  Future<void> _confirmUnpair(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Lepas Perangkat?'),
        content: const Text(
          'Token di Android Keystore akan dihapus dan perangkat ini akan dicabut dari PC jika sedang terhubung.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Batal'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Lepas'),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      await widget.connectionManager.unpairAndRevoke();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final accent = theme.colorScheme.primary;
    final muted = theme.colorScheme.secondary;
    final creds = widget.connectionManager.credentials;
    final qaCtrl = widget.quickAccessController;
    final activeActions = qaCtrl.actions;
    final jarvis = widget.jarvisController;

    return AnimatedBuilder(
      animation: UiStyleController.instance,
      builder: (context, _) {
        final uiCtrl = UiStyleController.instance;
        final isGlass = uiCtrl.isGlass;
        final hairline = isGlass
            ? (isDark
                ? Colors.white.withValues(alpha: 0.08)
                : theme.dividerColor.withValues(alpha: 0.65))
            : theme.dividerColor;

        return Stack(
          children: [
            if (isGlass)
              Positioned.fill(
                child: CoreDeckAmbientBackdrop(preset: _selectedPreset),
              ),
            Scaffold(
              backgroundColor:
                  isGlass ? Colors.transparent : theme.scaffoldBackgroundColor,
              appBar: AppBar(
                backgroundColor: isGlass ? Colors.transparent : null,
                flexibleSpace: isGlass
                    ? const CoreDeckFrostedAppBarBackground(blurSigma: 16.0)
                    : null,
                title: const Text(
                  'Pengaturan',
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 18,
                    letterSpacing: -0.3,
                  ),
                ),
              ),
              body: ListView(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 44),
                children: [
                  // =========================================================
                  // 1. Tampilan & Gaya
                  // =========================================================
                  _SettingsSectionTitle(title: 'Tampilan & Gaya', muted: muted),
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
                                'Tema Warna',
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
                        SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          clipBehavior: Clip.none,
                          child: Row(
                            children: [
                              for (int idx = 0;
                                  idx < CoreDeckTheme.presets.length;
                                  idx++) ...[
                                if (idx > 0) const SizedBox(width: 10),
                                SizedBox(
                                  width: 126,
                                  height: 68,
                                  child: _ThemePresetTile(
                                    meta: CoreDeckTheme.presets[idx],
                                    selected: CoreDeckTheme.presets[idx].preset ==
                                        _selectedPreset,
                                    accent: accent,
                                    onTap: () => _selectTheme(
                                      CoreDeckTheme.presets[idx].preset,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(height: 16),
                        Divider(height: 1, color: hairline),
                        const SizedBox(height: 14),
                        Row(
                          children: [
                            const Expanded(
                              child: Text(
                                'Gaya Antarmuka',
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            Text(
                              uiCtrl.isGlass ? 'Dark Glass' : 'Classic',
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
                                value: AppUiStyle.glass,
                                icon: Icon(Icons.blur_on_rounded, size: 16),
                                label: Text('Glass'),
                              ),
                              ButtonSegment(
                                value: AppUiStyle.classic,
                                icon: Icon(Icons.layers_outlined, size: 16),
                                label: Text('Classic'),
                              ),
                            ],
                            selected: {uiCtrl.style},
                            onSelectionChanged: (set) {
                              HapticFeedback.selectionClick();
                              uiCtrl.setStyle(set.first);
                            },
                          ),
                        ),
                        const SizedBox(height: 14),
                        Divider(height: 1, color: hairline),
                        const SizedBox(height: 4),
                        _MonitorUiInlineRow(accent: accent, muted: muted),
                      ],
                    ),
                  ),

                  // =========================================================
                  // 2. Nara AI & Suara
                  // =========================================================
                  if (jarvis != null) ...[
                    const SizedBox(height: 24),
                    _SettingsSectionTitle(title: 'Nara AI & Suara', muted: muted),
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
                                Icon(
                                  Icons.graphic_eq_rounded,
                                  size: 20,
                                  color: accent,
                                ),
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
                                  'Mute Suara Nara',
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                subtitle: Text(
                                  jarvis.muteNaraVoice
                                      ? 'Aktif: balasan tetap tampil di teks tanpa suara TTS'
                                      : 'Nara membalas dengan suara TTS dan teks',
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
                                'Mode input suara',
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
                                      icon: Icon(Icons.touch_app_rounded, size: 16),
                                      label: Text('Hold-to-Talk'),
                                    ),
                                    ButtonSegment(
                                      value: NaraInputMode.tapToToggle,
                                      icon: Icon(Icons.mic_rounded, size: 16),
                                      label: Text('Tap-to-Toggle'),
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
                                jarvis.isHoldToTalk
                                    ? 'Tahan orb untuk bicara, lepas untuk kirim.'
                                    : 'Tap orb sekali untuk mulai, tap lagi untuk kirim.',
                                style: TextStyle(fontSize: 11.5, color: muted),
                              ),
                              const SizedBox(height: 12),
                              Text(
                                'Bahasa pengenalan suara',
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
                                      label: Text('Indonesia'),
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
                                  'Hanya aktif saat aplikasi terbuka.',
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
                                  return _TabSliderRow(
                                    label: 'Opasitas Nara Orb',
                                    valueLabel:
                                        '${(tabPrefs.orbOpacity * 100).round()}%',
                                    value: tabPrefs.orbOpacity,
                                    min: AutoHideTabController.minOrbOpacity,
                                    max: AutoHideTabController.maxOrbOpacity,
                                    divisions: 15,
                                    accent: accent,
                                    muted: muted,
                                    onChanged: tabPrefs.setOrbOpacity,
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
                                        content: Text(
                                          'Posisi Nara Orb di-reset ke kiri bawah.',
                                        ),
                                        duration: Duration(milliseconds: 1400),
                                      ),
                                    );
                                  },
                                  icon: const Icon(
                                    Icons.my_location_rounded,
                                    size: 15,
                                  ),
                                  label: const Text(
                                    'Reset posisi orb',
                                    style: TextStyle(fontSize: 12),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    NaraApiKeysCard(connectionManager: widget.connectionManager),
                  ],

                  // =========================================================
                  // 3. Akses Cepat & Otomasi
                  // =========================================================
                  const SizedBox(height: 24),
                  _SettingsSectionTitle(
                    title: 'Akses Cepat & Otomasi',
                    muted: muted,
                  ),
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
                            Icon(
                              Icons.widgets_outlined,
                              size: 19,
                              color: accent,
                            ),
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
                                  'Urutan aktif (${activeActions.length})',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: muted,
                                  ),
                                ),
                              ),
                              Text(
                                'Min. 1 aksi',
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
                              border: Border.all(
                                color: hairline,
                                width: 0.85,
                              ),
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
                                      qaCtrl.toggleAction(
                                        activeActions[i],
                                        false,
                                      );
                                    },
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(height: 14),
                          Text(
                            'Pilih aksi cepat',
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
                                                ? Colors.white
                                                    .withValues(alpha: 0.04)
                                                : Colors.white
                                                    .withValues(alpha: 0.54))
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
                                      'Posisi Floating Button di-reset ke kanan bawah.',
                                    ),
                                    duration: Duration(milliseconds: 1400),
                                  ),
                                );
                              },
                              icon: const Icon(
                                Icons.my_location_rounded,
                                size: 15,
                              ),
                              label: const Text(
                                'Reset posisi',
                                style: TextStyle(fontSize: 12),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  AutomationsSettingsCard(
                    connectionManager: widget.connectionManager,
                  ),

                  // =========================================================
                  // 4. Perangkat & Koneksi
                  // =========================================================
                  const SizedBox(height: 24),
                  _SettingsSectionTitle(
                    title: 'Perangkat & Koneksi',
                    muted: muted,
                  ),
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
                            'Belum ada PC yang dipasangkan.',
                            style: TextStyle(fontSize: 13, color: muted),
                          ),
                          const SizedBox(height: 10),
                          const _InfoRow(
                            label: 'Versi App',
                            value: 'v0.16.2 (build 31)',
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
                          Divider(height: 14, color: hairline),
                          const _InfoRow(
                            label: 'Versi App',
                            value: 'v0.16.2 (build 31)',
                          ),
                          Divider(height: 14, color: hairline),
                          _InfoRow(
                            label: 'Versi Agent PC',
                            value: widget.connectionManager.status.agentVersion !=
                                        null &&
                                    widget.connectionManager.status.agentVersion!
                                        .isNotEmpty
                                ? 'v${widget.connectionManager.status.agentVersion}'
                                : (widget.connectionManager.status.isOnline
                                    ? 'Terhubung'
                                    : 'Offline'),
                          ),
                        ],
                        const SizedBox(height: 16),
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: widget.onScanQr,
                                icon: const Icon(
                                  Icons.qr_code_scanner_rounded,
                                  size: 18,
                                ),
                                label: Text(
                                  creds == null ? 'Pair QR' : 'Pair Ulang',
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
                                  icon: const Icon(
                                    Icons.link_off_rounded,
                                    size: 18,
                                  ),
                                  label: const Text(
                                    'Lepas PC',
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
                ],
              ),
            ),
          ],
        );
      },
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
    final isGlass = UiStyleController.instance.isGlass;

    return TactilePress(
      onTap: onTap,
      pressedScale: 0.96,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: primaryTint
              ? accent.withValues(alpha: isDark ? 0.18 : 0.12)
              : (isGlass
                  ? (isDark
                      ? Colors.white.withValues(alpha: 0.055)
                      : Colors.white.withValues(alpha: 0.62))
                  : theme.scaffoldBackgroundColor),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: primaryTint
                ? accent.withValues(alpha: 0.36)
                : (isGlass
                    ? (isDark
                        ? Colors.white.withValues(alpha: 0.11)
                        : Colors.white.withValues(alpha: 0.80))
                    : theme.dividerColor),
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
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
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
                  width: 46,
                  height: 22,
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
                fontSize: 12.5,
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
            tooltip: 'Naikkan urutan',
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
            tooltip: 'Turunkan urutan',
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
            tooltip: canRemove ? 'Hapus dari menu' : 'Minimal 1 aksi aktif',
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

class _MonitorUiInlineRow extends StatelessWidget {
  final Color accent;
  final Color muted;

  const _MonitorUiInlineRow({
    required this.accent,
    required this.muted,
  });

  static String _styleName(MonitorIconStyle style) => switch (style) {
        MonitorIconStyle.plain => 'Polos',
        MonitorIconStyle.glassOutline => 'Outline',
        MonitorIconStyle.solidPill => 'Solid',
      };

  @override
  Widget build(BuildContext context) {
    final tabPrefs = AutoHideTabController.instance;

    return AnimatedBuilder(
      animation: tabPrefs,
      builder: (context, _) {
        final summary =
            '${_styleName(tabPrefs.exitIconStyle)}, Orb ${(tabPrefs.orbOpacity * 100).round()}%, Tab ${tabPrefs.width.round()}×${tabPrefs.height.round()}';
        return TactilePress(
          onTap: () {
            HapticFeedback.selectionClick();
            Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => const MonitorUiSettingsScreen(),
              ),
            );
          },
          pressedScale: 0.985,
          child: Padding(
            padding: const EdgeInsets.only(top: 10, bottom: 2),
            child: Row(
              children: [
                Icon(Icons.monitor_rounded, size: 19, color: accent),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Monitor UI',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        summary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: muted,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Icon(Icons.chevron_right_rounded, size: 20, color: muted),
              ],
            ),
          ),
        );
      },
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
            onChanged: onChanged,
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
