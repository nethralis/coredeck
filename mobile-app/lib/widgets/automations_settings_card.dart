import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/connection_manager.dart';
import '../core/deck_service.dart';
import '../core/native_media_bridge.dart';

/// Settings -> Automations section with ON/OFF toggles + 1-sentence plain Indonesian descriptions
/// for all PC automations, plus quick actions for Duplicate Tabs & Smart Read Later.
class AutomationsSettingsCard extends StatefulWidget {
  final ConnectionManager connectionManager;

  const AutomationsSettingsCard({super.key, required this.connectionManager});

  @override
  State<AutomationsSettingsCard> createState() => _AutomationsSettingsCardState();
}

class _AutomationsSettingsCardState extends State<AutomationsSettingsCard> {
  AutomationsConfigModel? _config;
  bool _loading = false;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    widget.connectionManager.addListener(_onConnChanged);
    if (widget.connectionManager.status.isOnline) {
      _load();
    }
  }

  @override
  void dispose() {
    widget.connectionManager.removeListener(_onConnChanged);
    super.dispose();
  }

  void _onConnChanged() {
    if (widget.connectionManager.status.isOnline && _config == null && !_loading) {
      _load();
    } else if (mounted) {
      setState(() {});
    }
  }

  Future<void> _load() async {
    if (!widget.connectionManager.status.isOnline) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final cfg = await DeckService(widget.connectionManager).getAutomationsConfig();
      if (!mounted) return;
      setState(() {
        _config = cfg;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Gagal memuat Automations dari PC.';
        _loading = false;
      });
    }
  }

  Future<void> _toggle(String key, bool value) async {
    if (!widget.connectionManager.status.isOnline || _saving) return;
    HapticFeedback.selectionClick();
    setState(() => _saving = true);
    try {
      final updated = await DeckService(widget.connectionManager).updateAutomationsConfig({key: value});
      if (!mounted) return;
      setState(() {
        _config = updated;
        _saving = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Gagal menyimpan automation: $e')),
      );
    }
  }

  Future<void> _runCloseDuplicateTabs() async {
    try {
      final res = await DeckService(widget.connectionManager).closeDuplicateTabs();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(res.message)));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Gagal: $e')));
    }
  }

  void _openReadLaterSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (_) => _ReadLaterSheet(connectionManager: widget.connectionManager),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final online = widget.connectionManager.status.isOnline;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: theme.cardColor,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: theme.dividerColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.auto_fix_high_rounded, size: 18, color: accent),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'Automations PC',
                  style: TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
                ),
              ),
              if (online)
                IconButton(
                  tooltip: 'Muat ulang',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  onPressed: _loading ? null : _load,
                ),
            ],
          ),
          if (!online)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                'Hubungkan HP ke laptop (USB atau LAN) untuk mengatur Automations.',
                style: TextStyle(fontSize: 12, color: theme.colorScheme.secondary),
              ),
            )
          else if (_loading && _config == null)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 16),
              child: Center(child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))),
            )
          else if (_error != null && _config == null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(_error!, style: TextStyle(fontSize: 12, color: theme.colorScheme.error)),
            )
          else if (_config != null) ...[
            const SizedBox(height: 6),
            _AutoTile(
              icon: Icons.graphic_eq_rounded,
              title: 'Auto-Ducking Musik',
              subtitle: 'Turunkan volume musik ke ~18% (tidak mute) saat Discord, Zoom, atau Meet aktif.',
              value: _config!.autoDucking,
              onChanged: (v) => _toggle('autoDucking', v),
            ),
            _AutoTile(
              icon: Icons.sync_alt_rounded,
              title: 'Handoff PC & HP',
              subtitle: 'Kirim dan buka link atau teks cepat dua arah antara HP dan Helium PC.',
              value: _config!.handoffEnabled,
              onChanged: (v) => _toggle('handoffEnabled', v),
            ),
            _AutoTile(
              icon: Icons.report_problem_outlined,
              title: 'Deteksi App Hang',
              subtitle: 'Munculkan konfirmasi di HP saat ada aplikasi PC macet sebelum ditutup paksa.',
              value: _config!.autoKillHang,
              onChanged: (v) => _toggle('autoKillHang', v),
            ),
            _AutoTile(
              icon: Icons.tab_unselected_rounded,
              title: 'Auto-Close Tab Duplikat',
              subtitle: 'Deteksi dan tutup jendela/tab browser yang judulnya kembar dengan aman.',
              value: _config!.autoCloseDuplicateTabs,
              onChanged: (v) => _toggle('autoCloseDuplicateTabs', v),
              trailingAction: TextButton(
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: _runCloseDuplicateTabs,
                child: const Text('Cek', style: TextStyle(fontSize: 11.5)),
              ),
            ),
            _AutoTile(
              icon: Icons.monitor_rounded,
              title: 'Auto-Focus Monitor 2',
              subtitle: 'Otomatis fokuskan jendela di Monitor 2 saat berpindah ke layar kedua.',
              value: _config!.autoFocusMonitor2,
              onChanged: (v) => _toggle('autoFocusMonitor2', v),
            ),
            _AutoTile(
              icon: Icons.bookmark_border_rounded,
              title: 'Smart Tab Read Later',
              subtitle: 'Simpan link penting ke daftar baca nanti yang tersinkron di PC.',
              value: _config!.smartReadLater,
              onChanged: (v) => _toggle('smartReadLater', v),
              trailingAction: TextButton(
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: _openReadLaterSheet,
                child: const Text('Daftar', style: TextStyle(fontSize: 11.5)),
              ),
            ),
            _AutoTile(
              icon: Icons.restore_rounded,
              title: 'Close All Undo (Restore All)',
              subtitle: 'Simpan daftar aplikasi terakhir saat Close All agar bisa dibuka ulang 1-tap.',
              value: _config!.closeAllUndo,
              onChanged: (v) => _toggle('closeAllUndo', v),
            ),
            Divider(height: 18, color: theme.dividerColor),
            _AutoTile(
              icon: Icons.folder_special_outlined,
              title: 'Auto-Sort Subfolder Files',
              subtitle: 'Kelompokkan otomatis kiriman ke Screenshots/YYYY-MM, Images, Documents, dan Archives.',
              value: _config!.autoSortFiles,
              onChanged: (v) => _toggle('autoSortFiles', v),
            ),
            _AutoTile(
              icon: Icons.cleaning_services_outlined,
              title: 'Auto-Clean Temp > 7 Hari',
              subtitle: 'Bersihkan otomatis file temp & tangkapan layar sementara yang lewat 7 hari.',
              value: _config!.autoCleanTemp,
              onChanged: (v) => _toggle('autoCleanTemp', v),
            ),
            _AutoTile(
              icon: Icons.content_cut_rounded,
              title: 'Auto-Clip Win+Shift+S ke Drop',
              subtitle: 'Simpan otomatis hasil screenshot Snipping Tool ke folder Files/Drop.',
              value: _config!.autoClipScreenshots,
              onChanged: (v) => _toggle('autoClipScreenshots', v),
            ),
            _AutoTile(
              icon: Icons.mouse_outlined,
              title: 'Menu Klik Kanan Send to CoreDeck',
              subtitle: 'Tambahkan pintasan Send to CoreDeck di menu klik kanan Windows Explorer.',
              value: _config!.contextMenuSendTo,
              onChanged: (v) => _toggle('contextMenuSendTo', v),
            ),
          ],
        ],
      ),
    );
  }
}

class _AutoTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;
  final Widget? trailingAction;

  const _AutoTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
    this.trailingAction,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Icon(icon, size: 17, color: value ? theme.colorScheme.primary : theme.colorScheme.secondary),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        title,
                        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                      ),
                    ),
                    if (trailingAction != null) ...[
                      const SizedBox(width: 4),
                      trailingAction!,
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: TextStyle(fontSize: 11.5, color: theme.colorScheme.secondary, height: 1.3),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          Transform.scale(
            scale: 0.84,
            child: Switch(value: value, onChanged: onChanged),
          ),
        ],
      ),
    );
  }
}

class _ReadLaterSheet extends StatefulWidget {
  final ConnectionManager connectionManager;

  const _ReadLaterSheet({required this.connectionManager});

  @override
  State<_ReadLaterSheet> createState() => _ReadLaterSheetState();
}

class _ReadLaterSheetState extends State<_ReadLaterSheet> {
  List<ReadLaterEntry> _items = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final list = await DeckService(widget.connectionManager).listReadLater();
      if (!mounted) return;
      setState(() {
        _items = list;
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final deck = DeckService(widget.connectionManager);
    return FractionallySizedBox(
      heightFactor: 0.72,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 8, 8),
            child: Row(
              children: [
                Icon(Icons.bookmark_rounded, size: 19, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Smart Tab Read Later (${_items.length})',
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close_rounded, size: 20),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: theme.dividerColor),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _items.isEmpty
                    ? Center(
                        child: Text(
                          'Belum ada link tersimpan di Read Later.',
                          style: TextStyle(fontSize: 13, color: theme.colorScheme.secondary),
                        ),
                      )
                    : ListView.separated(
                        padding: const EdgeInsets.all(14),
                        itemCount: _items.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 8),
                        itemBuilder: (_, i) {
                          final item = _items[i];
                          return Container(
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: theme.cardColor,
                              borderRadius: BorderRadius.circular(11),
                              border: Border.all(color: theme.dividerColor),
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        item.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        item.url,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(fontSize: 11.5, color: theme.colorScheme.secondary),
                                      ),
                                    ],
                                  ),
                                ),
                                IconButton(
                                  tooltip: 'Buka di Helium PC',
                                  icon: Icon(Icons.laptop_windows_rounded, size: 18, color: theme.colorScheme.primary),
                                  onPressed: () async {
                                    await deck.openUrlOnPc(item.url);
                                    if (!context.mounted) return;
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      const SnackBar(content: Text('Link dibuka di Helium PC.')),
                                    );
                                  },
                                ),
                                IconButton(
                                  tooltip: 'Buka di HP',
                                  icon: const Icon(Icons.open_in_browser_rounded, size: 18),
                                  onPressed: () => NativeMediaBridge.openExternalUrl(item.url),
                                ),
                                IconButton(
                                  tooltip: 'Hapus',
                                  icon: const Icon(Icons.delete_outline_rounded, size: 18),
                                  onPressed: () async {
                                    await deck.removeReadLater(item.id);
                                    await _load();
                                  },
                                ),
                              ],
                            ),
                          );
                        },
                      ),
          ),
        ],
      ),
    );
  }
}
