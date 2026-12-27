import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/auto_hide_tab_prefs.dart';
import '../core/connection_manager.dart';
import '../core/jarvis_controller.dart';
import '../core/quick_access_prefs.dart';
import '../core/ui_style_prefs.dart';
import '../theme/coredeck_theme.dart';
import '../widgets/automations_settings_card.dart';
import '../widgets/nara_api_keys_card.dart';
import 'nara/nara_chat_sheet.dart';
import 'nara/nara_memory_sheet.dart';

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
    final accent = theme.colorScheme.primary;
    final muted = theme.colorScheme.secondary;
    final creds = widget.connectionManager.credentials;
    final qaCtrl = widget.quickAccessController;
    final activeActions = qaCtrl.actions;
    final jarvis = widget.jarvisController;

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Pengaturan',
          style: TextStyle(fontWeight: FontWeight.w600, fontSize: 17),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
        children: [
          // 1. Visual 5-Theme Preset Selector
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.palette_outlined, size: 18, color: accent),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text(
                          'Tema Tampilan',
                          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                        ),
                      ),
                      Text(
                        CoreDeckTheme.metaFor(_selectedPreset).name,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: accent,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Pilih nuansa warna yang paling nyaman di mata.',
                    style: TextStyle(fontSize: 12, color: muted),
                  ),
                  const SizedBox(height: 12),
                  GridView.builder(
                    itemCount: CoreDeckTheme.presets.length,
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 2,
                      mainAxisSpacing: 10,
                      crossAxisSpacing: 10,
                      childAspectRatio: 1.95,
                    ),
                    itemBuilder: (_, idx) {
                      final meta = CoreDeckTheme.presets[idx];
                      final isSelected = meta.preset == _selectedPreset;
                      return _ThemePresetTile(
                        meta: meta,
                        selected: isSelected,
                        accent: accent,
                        onTap: () => _selectTheme(meta.preset),
                      );
                    },
                  ),
                  const SizedBox(height: 14),
                  Divider(height: 1, color: theme.dividerColor),
                  const SizedBox(height: 12),
                  AnimatedBuilder(
                    animation: UiStyleController.instance,
                    builder: (_, __) {
                      final uiCtrl = UiStyleController.instance;
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              const Expanded(
                                child: Text(
                                  'Gaya Antarmuka (UI Style)',
                                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                                ),
                              ),
                              Text(
                                uiCtrl.isGlass ? 'Dark Glass' : 'Classic',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: accent,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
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
                          const SizedBox(height: 5),
                          Text(
                            uiCtrl.isGlass
                                ? 'Kartu Dark Glass halus dengan animasi spring (bisa balik ke Classic kapan saja).'
                                : 'Tampilan flat klasik v0.15.3 dengan seluruh fitur baru v0.16.0 tetap aktif.',
                            style: TextStyle(fontSize: 11.5, color: muted),
                          ),
                        ],
                      );
                    },
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 14),

          // 2. Redesigned Floating Quick Access Editor
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 34,
                        height: 34,
                        decoration: BoxDecoration(
                          color: accent.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(Icons.widgets_rounded, size: 18, color: accent),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Floating Quick Access',
                              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              'Tombol melayang yang bisa digeser untuk akses cepat di semua tab.',
                              style: TextStyle(fontSize: 12, color: muted),
                            ),
                          ],
                        ),
                      ),
                      Switch(
                        value: qaCtrl.enabled,
                        onChanged: (v) => qaCtrl.setEnabled(v),
                      ),
                    ],
                  ),
                  if (qaCtrl.enabled) ...[
                    const SizedBox(height: 14),
                    Divider(height: 1, color: theme.dividerColor),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Text(
                          'URUTAN AKTIF (${activeActions.length})',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            letterSpacing: 0.6,
                            color: muted,
                          ),
                        ),
                        const Spacer(),
                        Text(
                          'Min. 1 aksi',
                          style: TextStyle(fontSize: 11, color: muted),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Container(
                      decoration: BoxDecoration(
                        color: theme.scaffoldBackgroundColor,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: theme.dividerColor),
                      ),
                      child: Column(
                        children: [
                          for (int i = 0; i < activeActions.length; i++) ...[
                            if (i > 0) Divider(height: 1, color: theme.dividerColor),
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
                      'PILIH AKSI CEPAT',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.6,
                        color: muted,
                      ),
                    ),
                    const SizedBox(height: 8),
                    GridView.builder(
                      itemCount: allQuickAccessActions.length,
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: 2,
                        mainAxisSpacing: 8,
                        crossAxisSpacing: 8,
                        childAspectRatio: 2.85,
                      ),
                      itemBuilder: (_, idx) {
                        final meta = allQuickAccessActions[idx];
                        final selected = activeActions.contains(meta.id);
                        return InkWell(
                          borderRadius: BorderRadius.circular(10),
                          onTap: () {
                            HapticFeedback.selectionClick();
                            qaCtrl.toggleAction(meta.id, !selected);
                          },
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 160),
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            decoration: BoxDecoration(
                              color: selected
                                  ? accent.withValues(alpha: 0.14)
                                  : theme.scaffoldBackgroundColor,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: selected ? accent : theme.dividerColor,
                                width: selected ? 1.3 : 1,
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
                                      fontWeight:
                                          selected ? FontWeight.w700 : FontWeight.w500,
                                      color: selected ? accent : null,
                                    ),
                                  ),
                                ),
                                Icon(
                                  selected
                                      ? Icons.check_circle_rounded
                                      : Icons.add_circle_outline_rounded,
                                  size: 16,
                                  color: selected ? accent : muted.withValues(alpha: 0.65),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                    const SizedBox(height: 10),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton.icon(
                        onPressed: () {
                          qaCtrl.resetPosition();
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text('Posisi Floating Button di-reset ke kanan bawah.'),
                              duration: Duration(milliseconds: 1400),
                            ),
                          );
                        },
                        icon: const Icon(Icons.my_location_rounded, size: 16),
                        label: const Text('Reset Posisi'),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),

          // 3. Nara Assistant Section + Nara Chat Button + NaraApiKeysCard
          if (jarvis != null) ...[
            const SizedBox(height: 14),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 34,
                          height: 34,
                          decoration: BoxDecoration(
                            color: accent.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Icon(Icons.auto_awesome_rounded, size: 18, color: accent),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                'Nara Assistant',
                                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                'Asisten suara & chat pintar (Gemini Flash / Groq) di semua tab & Monitor.',
                                style: TextStyle(fontSize: 12, color: muted),
                              ),
                            ],
                          ),
                        ),
                        Switch(
                          value: jarvis.enabled,
                          onChanged: (v) => jarvis.setEnabled(v),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: FilledButton.tonalIcon(
                            onPressed: () => showNaraChatSheet(context, jarvis),
                            icon: Icon(Icons.forum_outlined, size: 17, color: accent),
                            label: const Text(
                              'Nara Chat',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () => showNaraMemorySheet(
                              context,
                              widget.connectionManager,
                              jarvisController: jarvis,
                            ),
                            icon: Icon(Icons.psychology_alt_outlined, size: 17, color: accent),
                            label: const Text(
                              'Nara Memory',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (jarvis.enabled) ...[
                      const SizedBox(height: 12),
                      Text(
                        'MODE INPUT SUARA',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.6,
                          color: muted,
                        ),
                      ),
                      const SizedBox(height: 6),
                      AnimatedBuilder(
                        animation: jarvis,
                        builder: (_, __) => Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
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
                            const SizedBox(height: 5),
                            Text(
                              jarvis.isHoldToTalk
                                  ? 'Tahan orb seperti voice note, bebas jeda & campur ID/EN, lepas untuk kirim 1 kalimat utuh.'
                                  : 'Tap orb sekali untuk mulai bicara, tap lagi untuk selesai.',
                              style: TextStyle(fontSize: 11.5, color: muted),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        child: SegmentedButton<String>(
                          segments: const [
                            ButtonSegment(value: 'id_ID', label: Text('Indonesia')),
                            ButtonSegment(value: 'en_US', label: Text('English')),
                          ],
                          selected: {jarvis.isEnglish ? 'en_US' : 'id_ID'},
                          onSelectionChanged: (set) => jarvis.setLocale(set.first),
                        ),
                      ),
                      const SizedBox(height: 8),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        title: const Text(
                          'Wake Word "Nara" (Opsional)',
                          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(
                          'Default mati. Hanya aktif saat app terbuka dengan filter ketat & cooldown anti false-trigger.',
                          style: TextStyle(fontSize: 11.5, color: muted),
                        ),
                        value: jarvis.wakeWordEnabled,
                        onChanged: (v) => jarvis.setWakeWordEnabled(v),
                      ),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton.icon(
                          onPressed: () {
                            jarvis.resetPosition();
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('Posisi Nara Orb di-reset ke kiri bawah.'),
                                duration: Duration(milliseconds: 1400),
                              ),
                            );
                          },
                          icon: const Icon(Icons.my_location_rounded, size: 16),
                          label: const Text('Reset Posisi Orb'),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 14),
            _AutoHideTabSettingsCard(accent: accent, muted: muted),
            const SizedBox(height: 14),
            NaraApiKeysCard(connectionManager: widget.connectionManager),
          ],

          const SizedBox(height: 14),
          AutomationsSettingsCard(connectionManager: widget.connectionManager),

          const SizedBox(height: 14),

          // 4. Connection & Security Info
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.verified_user_outlined, size: 18, color: accent),
                      const SizedBox(width: 8),
                      const Text(
                        'Koneksi & Keamanan',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  if (creds == null) ...[
                    Text(
                      'Belum ada PC yang dipasangkan.',
                      style: TextStyle(fontSize: 13, color: muted),
                    ),
                    const SizedBox(height: 8),
                    const _InfoRow(label: 'Versi App', value: 'v0.16.0 (build 29)'),
                  ] else ...[
                    _InfoRow(label: 'Host PC', value: creds.hostName),
                    _InfoRow(
                      label: 'LAN IP',
                      value: creds.lanIps.isEmpty ? 'USB Only' : creds.lanIps.join(', '),
                    ),
                    _InfoRow(label: 'Port', value: '${creds.port}'),
                    _InfoRow(
                      label: 'Client ID',
                      value:
                          '${creds.clientId.substring(0, creds.clientId.length.clamp(0, 12))}...',
                    ),
                    const _InfoRow(label: 'Storage', value: 'Android Keystore (HMAC-SHA256)'),
                    const _InfoRow(label: 'Versi App', value: 'v0.16.0 (build 29)'),
                    _InfoRow(
                      label: 'Versi Agent PC',
                      value: widget.connectionManager.status.agentVersion != null &&
                              widget.connectionManager.status.agentVersion!.isNotEmpty
                          ? 'v${widget.connectionManager.status.agentVersion}'
                          : (widget.connectionManager.status.isOnline ? 'Terhubung' : 'Offline'),
                    ),
                  ],
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: widget.onScanQr,
                          icon: const Icon(Icons.qr_code_scanner_rounded, size: 18),
                          label: Text(creds == null ? 'Pair QR' : 'Pair Ulang'),
                        ),
                      ),
                      if (creds != null) ...[
                        const SizedBox(width: 10),
                        Expanded(
                          child: FilledButton.tonalIcon(
                            onPressed: () => _confirmUnpair(context),
                            icon: const Icon(Icons.link_off_rounded, size: 18),
                            label: const Text('Lepas PC'),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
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
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: theme.scaffoldBackgroundColor,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected ? accent : theme.dividerColor,
            width: selected ? 1.6 : 1,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Row(
              children: [
                // Mini live palette swatch preview
                Container(
                  width: 44,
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
                  selected ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                  size: 17,
                  color: selected ? accent : theme.colorScheme.secondary.withValues(alpha: 0.5),
                ),
              ],
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  meta.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: selected ? accent : null,
                  ),
                ),
                Text(
                  meta.subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 10, color: theme.colorScheme.secondary),
                ),
              ],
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
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: accent.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(meta.icon, size: 15, color: accent),
          ),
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

class _AutoHideTabSettingsCard extends StatelessWidget {
  final Color accent;
  final Color muted;

  const _AutoHideTabSettingsCard({
    required this.accent,
    required this.muted,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tabPrefs = AutoHideTabController.instance;

    return AnimatedBuilder(
      animation: tabPrefs,
      builder: (context, _) {
        final h = tabPrefs.height;
        final w = tabPrefs.width;
        final op = tabPrefs.opacity;

        return Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: accent.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Icon(Icons.tune_rounded, size: 18, color: accent),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Ukuran Tab Auto-Hide',
                            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'Atur ukuran & transparansi tab tepi Toolbar Monitor dan Nara Orb saat idle.',
                            style: TextStyle(fontSize: 12, color: muted),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),

                // Live Mini Preview right above sliders
                Container(
                  height: 92,
                  width: double.infinity,
                  decoration: BoxDecoration(
                    color: const Color(0xFF0A0B0E),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: theme.dividerColor),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Stack(
                    children: [
                      Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              'Live Preview',
                              style: TextStyle(
                                color: Colors.white.withValues(alpha: 0.72),
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '${w.round()}×${h.round()} px · ${(op * 100).round()}%',
                              style: const TextStyle(
                                color: Color(0xFF94A3B8),
                                fontSize: 10.5,
                                fontFamily: 'monospace',
                              ),
                            ),
                          ],
                        ),
                      ),
                      // Left edge preview tab (Toolbar Monitor)
                      Positioned(
                        left: 0,
                        top: (92 - h) / 2,
                        child: Opacity(
                          opacity: op,
                          child: Container(
                            width: w,
                            height: h,
                            decoration: BoxDecoration(
                              color: const Color(0xE614161B),
                              borderRadius: BorderRadius.horizontal(right: Radius.circular(w)),
                              border: Border(
                                top: BorderSide(color: accent.withValues(alpha: 0.78), width: 1),
                                bottom: BorderSide(color: accent.withValues(alpha: 0.78), width: 1),
                                right: BorderSide(color: accent.withValues(alpha: 0.78), width: 1),
                              ),
                            ),
                            child: Center(
                              child: Container(
                                width: (w * 0.24).clamp(2.2, 4.0),
                                height: (h * 0.44).clamp(14.0, 32.0),
                                decoration: BoxDecoration(
                                  color: accent,
                                  borderRadius: BorderRadius.circular(999),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      // Right edge preview tab (Nara Orb)
                      Positioned(
                        right: 0,
                        top: (92 - h) / 2,
                        child: Opacity(
                          opacity: op,
                          child: Container(
                            width: w,
                            height: h,
                            decoration: BoxDecoration(
                              color: const Color(0xE614161B),
                              borderRadius: BorderRadius.horizontal(left: Radius.circular(w)),
                              border: Border(
                                top: BorderSide(color: accent.withValues(alpha: 0.78), width: 1),
                                bottom: BorderSide(color: accent.withValues(alpha: 0.78), width: 1),
                                left: BorderSide(color: accent.withValues(alpha: 0.78), width: 1),
                              ),
                            ),
                            child: Center(
                              child: Container(
                                width: (w * 0.24).clamp(2.2, 4.0),
                                height: (h * 0.44).clamp(14.0, 32.0),
                                decoration: BoxDecoration(
                                  color: accent,
                                  borderRadius: BorderRadius.circular(999),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 12),
                _TabSliderRow(
                  label: 'Tinggi Tab',
                  valueLabel: '${h.round()} px',
                  value: h,
                  min: AutoHideTabController.minHeight,
                  max: AutoHideTabController.maxHeight,
                  divisions: 36,
                  accent: accent,
                  muted: muted,
                  onChanged: (v) => tabPrefs.setHeight(v),
                ),
                _TabSliderRow(
                  label: 'Lebar Tab',
                  valueLabel: '${w.round()} px',
                  value: w,
                  min: AutoHideTabController.minWidth,
                  max: AutoHideTabController.maxWidth,
                  divisions: 8,
                  accent: accent,
                  muted: muted,
                  onChanged: (v) => tabPrefs.setWidth(v),
                ),
                _TabSliderRow(
                  label: 'Transparansi',
                  valueLabel: '${(op * 100).round()}%',
                  value: op,
                  min: AutoHideTabController.minOpacity,
                  max: AutoHideTabController.maxOpacity,
                  divisions: 15,
                  accent: accent,
                  muted: muted,
                  onChanged: (v) => tabPrefs.setOpacity(v),
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    onPressed: () {
                      HapticFeedback.selectionClick();
                      tabPrefs.resetDefaults();
                    },
                    icon: const Icon(Icons.restore_rounded, size: 16),
                    label: const Text('Reset Default'),
                  ),
                ),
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
            Text(label, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
            Text(
              valueLabel,
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: accent),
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
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: TextStyle(fontSize: 12, color: theme.colorScheme.secondary)),
          Flexible(
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}
