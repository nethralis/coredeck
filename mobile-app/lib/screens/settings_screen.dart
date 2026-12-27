import 'package:flutter/material.dart';

import '../core/connection_manager.dart';
import '../core/jarvis_controller.dart';
import '../core/quick_access_prefs.dart';

class SettingsScreen extends StatelessWidget {
  final ConnectionManager connectionManager;
  final QuickAccessController quickAccessController;
  final JarvisController? jarvisController;
  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeModeChanged;
  final VoidCallback onScanQr;

  const SettingsScreen({
    super.key,
    required this.connectionManager,
    required this.quickAccessController,
    this.jarvisController,
    required this.themeMode,
    required this.onThemeModeChanged,
    required this.onScanQr,
  });

  Future<void> _confirmUnpair(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Lepas Perangkat?'),
        content: const Text(
          'Token di Android Keystore akan dihapus dan device ini akan dicabut dari PC jika sedang terhubung.',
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
      await connectionManager.unpairAndRevoke();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final creds = connectionManager.credentials;
    final activeActions = quickAccessController.actions;

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Pengaturan',
          style: TextStyle(fontWeight: FontWeight.w600, fontSize: 17),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Tampilan',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 12),
                  SegmentedButton<ThemeMode>(
                    segments: const [
                      ButtonSegment(value: ThemeMode.dark, label: Text('Dark')),
                      ButtonSegment(value: ThemeMode.light, label: Text('Light')),
                      ButtonSegment(value: ThemeMode.system, label: Text('Sistem')),
                    ],
                    selected: {themeMode},
                    onSelectionChanged: (set) => onThemeModeChanged(set.first),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 14),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Floating Quick Access',
                              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                            ),
                            SizedBox(height: 2),
                            Text(
                              'Tombol melayang yang bisa digeser untuk akses cepat di semua tab.',
                              style: TextStyle(fontSize: 12, color: Color(0xFF94A3B8)),
                            ),
                          ],
                        ),
                      ),
                      Switch(
                        value: quickAccessController.enabled,
                        onChanged: (v) => quickAccessController.setEnabled(v),
                      ),
                    ],
                  ),
                  if (quickAccessController.enabled) ...[
                    const SizedBox(height: 12),
                    Text(
                      'PILIH AKSI CEPAT (MIN. 1)',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.6,
                        color: theme.colorScheme.secondary,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final meta in allQuickAccessActions)
                          FilterChip(
                            avatar: Icon(meta.icon, size: 16),
                            label: Text(meta.shortLabel, style: const TextStyle(fontSize: 12)),
                            selected: activeActions.contains(meta.id),
                            onSelected: (selected) =>
                                quickAccessController.toggleAction(meta.id, selected),
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton.icon(
                        onPressed: () {
                          quickAccessController.resetPosition();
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
          if (jarvisController != null) ...[
            const SizedBox(height: 14),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Nara Voice Assistant',
                                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                              ),
                              SizedBox(height: 2),
                              Text(
                                'Floating Siri-style Orb (Edge Neural TTS + Ollama qwen2.5:3b) di semua tab & 2nd Monitor.',
                                style: TextStyle(fontSize: 12, color: Color(0xFF94A3B8)),
                              ),
                            ],
                          ),
                        ),
                        Switch(
                          value: jarvisController!.enabled,
                          onChanged: (v) => jarvisController!.setEnabled(v),
                        ),
                      ],
                    ),
                    if (jarvisController!.enabled) ...[
                      const SizedBox(height: 12),
                      SegmentedButton<String>(
                        segments: const [
                          ButtonSegment(value: 'id_ID', label: Text('Indonesia')),
                          ButtonSegment(value: 'en_US', label: Text('English')),
                        ],
                        selected: {jarvisController!.isEnglish ? 'en_US' : 'id_ID'},
                        onSelectionChanged: (set) => jarvisController!.setLocale(set.first),
                      ),
                      const SizedBox(height: 8),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        title: const Text(
                          'Wake Word "Nara" (Foreground)',
                          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                        ),
                        subtitle: const Text(
                          'Hanya aktif saat app terbuka di layar, mati otomatis saat minimize.',
                          style: TextStyle(fontSize: 11.5, color: Color(0xFF94A3B8)),
                        ),
                        value: jarvisController!.wakeWordEnabled,
                        onChanged: (v) => jarvisController!.setWakeWordEnabled(v),
                      ),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton.icon(
                          onPressed: () {
                            jarvisController!.resetPosition();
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
          ],
          const SizedBox(height: 14),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Koneksi & Keamanan',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 10),
                  if (creds == null) ...[
                    Text(
                      'Belum ada PC yang dipasangkan.',
                      style: TextStyle(fontSize: 13, color: theme.colorScheme.secondary),
                    ),
                    const SizedBox(height: 8),
                    const _InfoRow(label: 'Versi App', value: 'v0.10.0 (build 15)'),
                  ] else ...[
                    _InfoRow(label: 'Host PC', value: creds.hostName),
                    _InfoRow(label: 'LAN IP', value: creds.lanIps.isEmpty ? 'USB Only' : creds.lanIps.join(', ')),
                    _InfoRow(label: 'Port', value: '${creds.port}'),
                    _InfoRow(label: 'Client ID', value: '${creds.clientId.substring(0, creds.clientId.length.clamp(0, 12))}...'),
                    const _InfoRow(label: 'Storage', value: 'Android Keystore (HMAC-SHA256)'),
                    const _InfoRow(label: 'Versi App', value: 'v0.10.0 (build 15)'),
                    _InfoRow(
                      label: 'Versi Agent PC',
                      value: connectionManager.status.agentVersion != null &&
                              connectionManager.status.agentVersion!.isNotEmpty
                          ? 'v${connectionManager.status.agentVersion}'
                          : (connectionManager.status.isOnline ? 'Terhubung' : 'Offline'),
                    ),
                  ],
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: onScanQr,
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
