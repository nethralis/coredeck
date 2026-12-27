import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/apps_service.dart';
import '../../core/connection_manager.dart';
import '../../widgets/tactile_press.dart';

Future<void> showRefrytSheet(BuildContext context, ConnectionManager connectionManager) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Theme.of(context).scaffoldBackgroundColor,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
    ),
    builder: (_) => FractionallySizedBox(
      heightFactor: 0.88,
      child: _RefrytSheetBody(connectionManager: connectionManager),
    ),
  );
}

class _RefrytSheetBody extends StatefulWidget {
  final ConnectionManager connectionManager;
  const _RefrytSheetBody({required this.connectionManager});

  @override
  State<_RefrytSheetBody> createState() => _RefrytSheetBodyState();
}

class _RefrytSheetBodyState extends State<_RefrytSheetBody> {
  late final AppsService _apps = AppsService(widget.connectionManager);
  RefrytSnapshot? _snapshot;
  bool _loading = true;
  String? _error;
  int _tab = 0; // 0 = Queue, 1 = Liked
  StreamSubscription<Map<String, dynamic>>? _wsSub;

  @override
  void initState() {
    super.initState();
    _load();
    _wsSub = widget.connectionManager.wsEvents.listen((event) {
      if (event['type']?.toString() == 'refryt_update' && mounted) {
        _load(silent: true);
      }
    });
  }

  @override
  void dispose() {
    _wsSub?.cancel();
    super.dispose();
  }

  Future<void> _load({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final snap = await _apps.getRefrytSnapshot();
      if (!mounted) return;
      setState(() {
        _snapshot = snap;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _control(String action) async {
    HapticFeedback.selectionClick();
    try {
      await _apps.refrytControl(action);
      Future<void>.delayed(const Duration(milliseconds: 350), () {
        if (mounted) _load(silent: true);
      });
    } catch (_) {}
  }

  Future<void> _jumpQueue(int index) async {
    HapticFeedback.mediumImpact();
    try {
      final msg = await _apps.refrytJumpQueue(index);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(msg), duration: const Duration(milliseconds: 1600)),
      );
      Future<void>.delayed(const Duration(milliseconds: 450), () {
        if (mounted) _load(silent: true);
      });
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Gagal pindah lagu: $e')));
    }
  }

  String _fmtDur(int sec) {
    if (sec <= 0) return '--:--';
    final m = sec ~/ 60;
    final s = sec % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final muted = theme.colorScheme.secondary;
    final snap = _snapshot;
    final now = snap?.nowPlaying;

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
          child: Row(
            children: [
              Icon(Icons.library_music_rounded, size: 20, color: accent),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'Refryt Music',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                ),
              ),
              IconButton(
                tooltip: 'Refresh',
                onPressed: _load,
                icon: const Icon(Icons.refresh_rounded, size: 20),
              ),
              IconButton(
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close_rounded, size: 20),
              ),
            ],
          ),
        ),
        Divider(height: 1, color: theme.dividerColor),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _error != null
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: Text(_error!, textAlign: TextAlign.center, style: TextStyle(color: muted)),
                      ),
                    )
                  : snap == null || !snap.installed
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Text(
                              'Data Refryt belum ditemukan di %APPDATA%\\refryt\\config\\. Buka Refryt di PC dulu.',
                              textAlign: TextAlign.center,
                              style: TextStyle(fontSize: 13, color: muted),
                            ),
                          ),
                        )
                      : Column(
                          children: [
                            // Now Playing Card
                            Padding(
                              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                              child: Card(
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(14),
                                  side: BorderSide(color: accent.withValues(alpha: 0.35)),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.all(14),
                                  child: Column(
                                    children: [
                                      Row(
                                        children: [
                                          ClipRRect(
                                            borderRadius: BorderRadius.circular(10),
                                            child: now?.thumbnailUrl != null && now!.thumbnailUrl!.isNotEmpty
                                                ? Image.network(
                                                    now.thumbnailUrl!,
                                                    width: 58,
                                                    height: 58,
                                                    fit: BoxFit.cover,
                                                    errorBuilder: (_, __, ___) => _coverFallback(accent),
                                                  )
                                                : _coverFallback(accent),
                                          ),
                                          const SizedBox(width: 12),
                                          Expanded(
                                            child: Column(
                                              crossAxisAlignment: CrossAxisAlignment.start,
                                              children: [
                                                Text(
                                                  now?.title ?? 'Tidak ada lagu diputar',
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: const TextStyle(
                                                    fontSize: 14.5,
                                                    fontWeight: FontWeight.w700,
                                                  ),
                                                ),
                                                const SizedBox(height: 3),
                                                Text(
                                                  now?.artist ?? '-',
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: TextStyle(fontSize: 12, color: muted),
                                                ),
                                                const SizedBox(height: 4),
                                                Text(
                                                  'Vol ${snap.volumePercent}% · Repeat: ${snap.repeat} · ${snap.shuffle ? "Shuffle On" : "Normal"}',
                                                  style: TextStyle(fontSize: 11, color: accent),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 12),
                                      Row(
                                        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                                        children: [
                                          IconButton(
                                            tooltip: 'Volume Turun',
                                            onPressed: () => _control('vol_down'),
                                            icon: const Icon(Icons.volume_down_rounded),
                                          ),
                                          IconButton(
                                            tooltip: 'Previous',
                                            onPressed: () => _control('prev'),
                                            icon: const Icon(Icons.skip_previous_rounded, size: 28),
                                          ),
                                          FilledButton(
                                            style: FilledButton.styleFrom(
                                              shape: const CircleBorder(),
                                              padding: const EdgeInsets.all(14),
                                            ),
                                            onPressed: () => _control('play_pause'),
                                            child: const Icon(Icons.play_arrow_rounded, size: 24),
                                          ),
                                          IconButton(
                                            tooltip: 'Next',
                                            onPressed: () => _control('next'),
                                            icon: const Icon(Icons.skip_next_rounded, size: 28),
                                          ),
                                          IconButton(
                                            tooltip: 'Volume Naik',
                                            onPressed: () => _control('vol_up'),
                                            icon: const Icon(Icons.volume_up_rounded),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),

                            // Queue / Liked Segmented Switcher
                            Padding(
                              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: _SegBtn(
                                      label: 'Queue (${snap.queue.length})',
                                      selected: _tab == 0,
                                      accent: accent,
                                      onTap: () => setState(() => _tab = 0),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: _SegBtn(
                                      label: 'Liked (${snap.liked.length})',
                                      selected: _tab == 1,
                                      accent: accent,
                                      onTap: () => setState(() => _tab = 1),
                                    ),
                                  ),
                                ],
                              ),
                            ),

                            Expanded(
                              child: _tab == 0
                                  ? ListView.separated(
                                      padding: const EdgeInsets.fromLTRB(16, 2, 16, 18),
                                      itemCount: snap.queue.length,
                                      separatorBuilder: (_, __) => const SizedBox(height: 6),
                                      itemBuilder: (_, idx) {
                                        final t = snap.queue[idx];
                                        final active = idx == snap.currentIndex;
                                        return Card(
                                          shape: RoundedRectangleBorder(
                                            borderRadius: BorderRadius.circular(11),
                                            side: BorderSide(
                                              color: active ? accent : theme.dividerColor,
                                              width: active ? 1.4 : 1,
                                            ),
                                          ),
                                          child: ListTile(
                                            dense: true,
                                            leading: Icon(
                                              active ? Icons.equalizer_rounded : Icons.music_note_rounded,
                                              size: 19,
                                              color: active ? accent : muted,
                                            ),
                                            title: Text(
                                              t.title,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 13,
                                                fontWeight: active ? FontWeight.w700 : FontWeight.w600,
                                                color: active ? accent : null,
                                              ),
                                            ),
                                            subtitle: Text(
                                              t.artist,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(fontSize: 11.5, color: muted),
                                            ),
                                            trailing: Text(
                                              _fmtDur(t.durationSec),
                                              style: TextStyle(fontSize: 11, color: muted),
                                            ),
                                            onTap: () => _jumpQueue(idx),
                                          ),
                                        );
                                      },
                                    )
                                  : ListView.separated(
                                      padding: const EdgeInsets.fromLTRB(16, 2, 16, 18),
                                      itemCount: snap.liked.length,
                                      separatorBuilder: (_, __) => const SizedBox(height: 6),
                                      itemBuilder: (_, idx) {
                                        final t = snap.liked[idx];
                                        return Card(
                                          child: ListTile(
                                            dense: true,
                                            leading: Icon(Icons.favorite_rounded, size: 17, color: accent),
                                            title: Text(
                                              t.title,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                                            ),
                                            subtitle: Text(
                                              t.artist,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(fontSize: 11.5, color: muted),
                                            ),
                                            trailing: Text(
                                              _fmtDur(t.durationSec),
                                              style: TextStyle(fontSize: 11, color: muted),
                                            ),
                                          ),
                                        );
                                      },
                                    ),
                            ),
                          ],
                        ),
        ),
      ],
    );
  }

  Widget _coverFallback(Color accent) {
    return Container(
      width: 58,
      height: 58,
      color: accent.withValues(alpha: 0.14),
      alignment: Alignment.center,
      child: Icon(Icons.music_note_rounded, color: accent, size: 26),
    );
  }
}

class _SegBtn extends StatelessWidget {
  final String label;
  final bool selected;
  final Color accent;
  final VoidCallback onTap;

  const _SegBtn({
    required this.label,
    required this.selected,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return TactilePress(
      onTap: onTap,
      pressedScale: 0.96,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 9),
        decoration: BoxDecoration(
          color: selected ? accent.withValues(alpha: 0.14) : theme.colorScheme.surface,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: selected ? accent : theme.dividerColor.withValues(alpha: 0.72),
            width: 0.9,
          ),
        ),
        alignment: Alignment.center,
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            color: selected ? accent : theme.colorScheme.secondary,
          ),
        ),
      ),
    );
  }
}
