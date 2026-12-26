import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/connection_manager.dart';
import '../../core/deck_service.dart';
import '../../models/deck_feature_models.dart';
import 'audio_mixer_sheet.dart';
import '../media/phone_webcam_screen.dart';
import '../media/second_screen_page.dart';
import 'touchpad_screen.dart';
import 'window_manager_sheet.dart';

class DeckScreen extends StatefulWidget {
  final ConnectionManager connectionManager;
  final VoidCallback onScanQr;

  const DeckScreen({
    super.key,
    required this.connectionManager,
    required this.onScanQr,
  });

  @override
  State<DeckScreen> createState() => _DeckScreenState();
}

class _DeckScreenState extends State<DeckScreen> {
  late final DeckService _deckService;
  List<DeckShortcut> _shortcuts = const [];
  PowerTimerStatus _powerStatus = const PowerTimerStatus(
    hasActiveTimer: false,
    remainingSeconds: 0,
  );
  bool _micMuted = false;
  bool _loadedForOnline = false;

  @override
  void initState() {
    super.initState();
    _deckService = DeckService(widget.connectionManager);
    widget.connectionManager.addListener(_onConnectionChanged);
    if (widget.connectionManager.status.isOnline) {
      _refreshDeckData();
    }
  }

  @override
  void dispose() {
    widget.connectionManager.removeListener(_onConnectionChanged);
    super.dispose();
  }

  void _onConnectionChanged() {
    final online = widget.connectionManager.status.isOnline;
    if (online && !_loadedForOnline) {
      _refreshDeckData();
    } else if (!online) {
      _loadedForOnline = false;
    }
  }

  Future<void> _refreshDeckData() async {
    _loadedForOnline = true;
    try {
      final results = await Future.wait([
        _deckService.listShortcuts(),
        _deckService.getPowerStatus(),
      ]);
      if (!mounted) return;
      setState(() {
        _shortcuts = results[0] as List<DeckShortcut>;
        _powerStatus = results[1] as PowerTimerStatus;
      });
    } catch (_) {
      // Keep current cached UI if transient error occurs.
    }
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(milliseconds: 1600)),
    );
  }

  Future<void> _handlePowerAction(String action, {bool confirm = false, int delaySeconds = 0}) async {
    if (confirm) {
      final label = switch (action) {
        'sleep' => 'Sleep (Standby S3)',
        'restart' => 'Restart PC',
        'shutdown' => delaySeconds > 0 ? 'Shutdown dalam ${delaySeconds ~/ 60} menit' : 'Shutdown PC',
        _ => action,
      };
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('Konfirmasi $label'),
          content: Text('Yakin mau jalankan $label di PC sekarang?'),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Batal')),
            FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('Lanjut')),
          ],
        ),
      );
      if (ok != true) return;
    }

    try {
      HapticFeedback.mediumImpact();
      final (msg, status) = await _deckService.sendPowerAction(action, delaySeconds: delaySeconds);
      if (!mounted) return;
      setState(() => _powerStatus = status);
      _showSnack(msg);
    } catch (e) {
      _showSnack('Gagal: $e');
    }
  }

  Future<void> _openShutdownTimerDialog() async {
    final chosenMinutes = await showModalBottomSheet<int>(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Timer Shutdown',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final mins in const [5, 15, 30, 60, 120])
                    FilledButton.tonal(
                      onPressed: () => Navigator.of(ctx).pop(mins),
                      child: Text('$mins menit'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );

    if (chosenMinutes != null) {
      await _handlePowerAction('shutdown', confirm: true, delaySeconds: chosenMinutes * 60);
    }
  }

  Future<void> _toggleMicQuick() async {
    try {
      HapticFeedback.selectionClick();
      final muted = await _deckService.toggleMicMute(toggle: true);
      if (!mounted) return;
      setState(() => _micMuted = muted);
      _showSnack(muted ? 'Mikrofon di-mute' : 'Mikrofon aktif');
    } catch (e) {
      _showSnack('Gagal toggle mic: $e');
    }
  }

  Future<void> _runShortcut(DeckShortcut shortcut) async {
    try {
      HapticFeedback.selectionClick();
      await _deckService.runShortcut(shortcut.id);
    } catch (e) {
      _showSnack('Gagal menjalankan ${shortcut.label}: $e');
    }
  }

  Future<void> _openAddShortcutDialog() async {
    final labelCtrl = TextEditingController();
    final payloadCtrl = TextEditingController();
    String actionType = 'hotkey';

    final created = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('Tambah Shortcut'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: labelCtrl,
                decoration: const InputDecoration(labelText: 'Nama Tombol (mis. Mute Meet)'),
              ),
              const SizedBox(height: 10),
              SegmentedButton<String>(
                segments: const [
                  ButtonSegment(value: 'hotkey', label: Text('Hotkey')),
                  ButtonSegment(value: 'url', label: Text('URL')),
                ],
                selected: {actionType},
                onSelectionChanged: (s) => setDialogState(() => actionType = s.first),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: payloadCtrl,
                decoration: InputDecoration(
                  labelText: actionType == 'hotkey' ? 'Kombinasi (mis. CTRL+SHIFT+M)' : 'URL (https://...)',
                ),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Batal')),
            FilledButton(
              onPressed: () async {
                try {
                  await _deckService.createShortcut(
                    label: labelCtrl.text.trim(),
                    icon: actionType == 'url' ? 'link' : 'bolt',
                    actionType: actionType,
                    payload: payloadCtrl.text.trim(),
                  );
                  if (ctx.mounted) Navigator.of(ctx).pop(true);
                } catch (e) {
                  _showSnack('Format tidak valid: $e');
                }
              },
              child: const Text('Simpan'),
            ),
          ],
        ),
      ),
    );

    labelCtrl.dispose();
    payloadCtrl.dispose();
    if (created == true) {
      await _refreshDeckData();
    }
  }

  Future<void> _confirmDeleteShortcut(DeckShortcut shortcut) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Hapus "${shortcut.label}"?'),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Batal')),
          FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('Hapus')),
        ],
      ),
    );
    if (ok == true) {
      await _deckService.deleteShortcut(shortcut.id);
      await _refreshDeckData();
    }
  }

  IconData _resolveShortcutIcon(String name) {
    return switch (name) {
      'play_arrow' => Icons.play_arrow_rounded,
      'skip_previous' => Icons.skip_previous_rounded,
      'skip_next' => Icons.skip_next_rounded,
      'desktop_windows' => Icons.desktop_windows_rounded,
      'screenshot' => Icons.screenshot_monitor_rounded,
      'memory' => Icons.memory_rounded,
      'link' => Icons.open_in_new_rounded,
      _ => Icons.bolt_rounded,
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final status = widget.connectionManager.status;
    final creds = widget.connectionManager.credentials;
    final online = status.isOnline;

    if (!widget.connectionManager.isPaired) {
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.qr_code_scanner_rounded, color: accent, size: 32),
                  const SizedBox(height: 12),
                  const Text(
                    'Hubungkan ke Windows PC',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Scan QR sekali pakai dari CoreDeck Agent di System Tray laptop untuk autentikasi aman (DPAPI + Android Keystore + HMAC-SHA256).',
                    style: TextStyle(fontSize: 13, color: theme.colorScheme.secondary, height: 1.45),
                  ),
                  const SizedBox(height: 16),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: widget.onScanQr,
                      icon: const Icon(Icons.qr_code_2_rounded, size: 18),
                      label: const Text('Scan QR Pairing'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    }

    return RefreshIndicator(
      onRefresh: () async {
        await widget.connectionManager.reconnect();
        if (widget.connectionManager.status.isOnline) {
          await _refreshDeckData();
        }
      },
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        children: [
          // Host Card
          Card(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          status.hostName ?? creds?.hostName ?? 'Windows PC',
                          style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          status.message ?? 'Siap terhubung',
                          style: TextStyle(fontSize: 12, color: theme.colorScheme.secondary),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Refresh',
                    onPressed: widget.connectionManager.isConnecting
                        ? null
                        : () async {
                            await widget.connectionManager.reconnect();
                            if (widget.connectionManager.status.isOnline) {
                              await _refreshDeckData();
                            }
                          },
                    icon: const Icon(Icons.refresh_rounded, size: 20),
                  ),
                ],
              ),
            ),
          ),

          if (_powerStatus.hasActiveTimer) ...[
            const SizedBox(height: 10),
            Card(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: const BorderSide(color: Color(0xFFF59E0B), width: 1.2),
              ),
              child: ListTile(
                dense: true,
                leading: const Icon(Icons.timer_rounded, color: Color(0xFFF59E0B)),
                title: Text(
                  'Timer ${_powerStatus.action ?? "shutdown"} aktif',
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  '~${(_powerStatus.remainingSeconds / 60).ceil()} menit tersisa',
                  style: TextStyle(fontSize: 12, color: theme.colorScheme.secondary),
                ),
                trailing: TextButton(
                  onPressed: online ? () => _handlePowerAction('cancel') : null,
                  child: const Text('Batal'),
                ),
              ),
            ),
          ],

          const SizedBox(height: 16),
          Text(
            'REMOTE POWER',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.7,
              color: theme.colorScheme.secondary,
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              _PowerTile(
                icon: Icons.lock_outline_rounded,
                label: 'Lock',
                enabled: online,
                onTap: () => _handlePowerAction('lock'),
              ),
              const SizedBox(width: 8),
              _PowerTile(
                icon: Icons.bedtime_outlined,
                label: 'Sleep',
                enabled: online,
                onTap: () => _handlePowerAction('sleep', confirm: true),
              ),
              const SizedBox(width: 8),
              _PowerTile(
                icon: Icons.restart_alt_rounded,
                label: 'Restart',
                enabled: online,
                onTap: () => _handlePowerAction('restart', confirm: true),
              ),
              const SizedBox(width: 8),
              _PowerTile(
                icon: Icons.power_settings_new_rounded,
                label: 'Off',
                danger: true,
                enabled: online,
                onTap: () => _handlePowerAction('shutdown', confirm: true),
              ),
              const SizedBox(width: 8),
              _PowerTile(
                icon: Icons.timer_outlined,
                label: 'Timer',
                enabled: online,
                onTap: _openShutdownTimerDialog,
              ),
            ],
          ),

          const SizedBox(height: 16),
          Text(
            'KONTROL CEPAT',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.7,
              color: theme.colorScheme.secondary,
            ),
          ),
          const SizedBox(height: 8),
          GridView.count(
            crossAxisCount: 2,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 10,
            crossAxisSpacing: 10,
            childAspectRatio: 2.35,
            children: [
              _ToolCard(
                icon: Icons.graphic_eq_rounded,
                title: 'Audio Mixer',
                subtitle: 'Per-app & Output',
                accent: accent,
                enabled: online,
                onTap: () => showAudioMixerSheet(context, _deckService),
              ),
              _ToolCard(
                icon: _micMuted ? Icons.mic_off_rounded : Icons.mic_rounded,
                title: _micMuted ? 'Mic Muted' : 'Mute Mic',
                subtitle: '1-tap toggle',
                accent: _micMuted ? const Color(0xFFF87171) : accent,
                enabled: online,
                onTap: _toggleMicQuick,
              ),
              _ToolCard(
                icon: Icons.touch_app_rounded,
                title: 'Touchpad',
                subtitle: 'Kursor & Keyboard',
                accent: accent,
                enabled: online,
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => TouchpadScreen(deckService: _deckService)),
                ),
              ),
              _ToolCard(
                icon: Icons.tab_rounded,
                title: 'Windows',
                subtitle: 'Alt+Tab & Close All',
                accent: accent,
                enabled: online,
                onTap: () => showWindowManagerSheet(context, _deckService),
              ),
              _ToolCard(
                icon: Icons.videocam_outlined,
                title: 'Phone Webcam',
                subtitle: 'OBS Virtual Cam',
                accent: accent,
                enabled: online,
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => PhoneWebcamScreen(connectionManager: widget.connectionManager),
                  ),
                ),
              ),
              _ToolCard(
                icon: Icons.cast_connected_rounded,
                title: '2nd Monitor',
                subtitle: 'Display + Touch',
                accent: accent,
                enabled: online,
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => SecondScreenPage(connectionManager: widget.connectionManager),
                  ),
                ),
              ),
            ],
          ),

          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: Text(
                  'SHORTCUT PAD',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.7,
                    color: theme.colorScheme.secondary,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: online ? _openAddShortcutDialog : null,
                icon: const Icon(Icons.add_rounded, size: 18),
                label: const Text('Tambah'),
              ),
            ],
          ),
          if (_shortcuts.isEmpty)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  online
                      ? 'Belum ada shortcut. Tap Tambah untuk membuat tombol cepat.'
                      : 'Hubungkan ke PC untuk memuat Shortcut Pad.',
                  style: TextStyle(fontSize: 12.5, color: theme.colorScheme.secondary),
                ),
              ),
            )
          else
            GridView.builder(
              itemCount: _shortcuts.length,
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                mainAxisSpacing: 8,
                crossAxisSpacing: 8,
                childAspectRatio: 1.15,
              ),
              itemBuilder: (_, i) {
                final sc = _shortcuts[i];
                return InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: online ? () => _runShortcut(sc) : null,
                  onLongPress: online ? () => _confirmDeleteShortcut(sc) : null,
                  child: Card(
                    child: Padding(
                      padding: const EdgeInsets.all(10),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            _resolveShortcutIcon(sc.icon),
                            color: online ? accent : theme.colorScheme.secondary,
                            size: 22,
                          ),
                          const SizedBox(height: 6),
                          Text(
                            sc.label,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
        ],
      ),
    );
  }
}

class _PowerTile extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool enabled;
  final bool danger;
  final VoidCallback onTap;

  const _PowerTile({
    required this.icon,
    required this.label,
    required this.enabled,
    this.danger = false,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = !enabled
        ? theme.colorScheme.secondary.withValues(alpha: 0.4)
        : (danger ? const Color(0xFFF87171) : theme.colorScheme.primary);

    return Expanded(
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: enabled ? onTap : null,
        child: Card(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
            child: Column(
              children: [
                Icon(icon, size: 20, color: color),
                const SizedBox(height: 4),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: enabled ? null : theme.colorScheme.secondary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ToolCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final Color accent;
  final bool enabled;
  final VoidCallback onTap;

  const _ToolCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.accent,
    required this.enabled,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: enabled ? onTap : null,
      child: Card(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: (enabled ? accent : theme.colorScheme.secondary).withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  icon,
                  size: 19,
                  color: enabled ? accent : theme.colorScheme.secondary,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                    ),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: theme.colorScheme.secondary),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
