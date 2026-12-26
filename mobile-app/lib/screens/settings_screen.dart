import 'package:flutter/material.dart';

import '../core/connection_manager.dart';

class SettingsScreen extends StatelessWidget {
  final ConnectionManager connectionManager;
  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeModeChanged;
  final VoidCallback onScanQr;

  const SettingsScreen({
    super.key,
    required this.connectionManager,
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
                  const Text(
                    'Koneksi & Keamanan',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 10),
                  if (creds == null)
                    Text(
                      'Belum ada PC yang dipasangkan.',
                      style: TextStyle(fontSize: 13, color: theme.colorScheme.secondary),
                    )
                  else ...[
                    _InfoRow(label: 'Host PC', value: creds.hostName),
                    _InfoRow(label: 'LAN IP', value: creds.lanIps.isEmpty ? 'USB Only' : creds.lanIps.join(', ')),
                    _InfoRow(label: 'Port', value: '${creds.port}'),
                    _InfoRow(label: 'Client ID', value: '${creds.clientId.substring(0, creds.clientId.length.clamp(0, 12))}...'),
                    const _InfoRow(label: 'Storage', value: 'Android Keystore (HMAC-SHA256)'),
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
