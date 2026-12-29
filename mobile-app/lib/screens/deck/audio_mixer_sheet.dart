import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/audio_routing_controller.dart';
import '../../core/deck_service.dart';
import '../../models/deck_feature_models.dart';
import '../../widgets/glass_dialog.dart';

Future<void> showAudioMixerSheet(
  BuildContext context,
  DeckService deckService, {
  AudioRoutingController? audioRoutingController,
}) {
  return showGlassBottomSheet<void>(
    context: context,
    heightFactor: 0.86,
    builder: (_) => _AudioMixerSheetBody(
      deckService: deckService,
      audioRoutingController: audioRoutingController,
    ),
  );
}

class _AudioMixerSheetBody extends StatefulWidget {
  final DeckService deckService;
  final AudioRoutingController? audioRoutingController;

  const _AudioMixerSheetBody({
    required this.deckService,
    this.audioRoutingController,
  });

  @override
  State<_AudioMixerSheetBody> createState() => _AudioMixerSheetBodyState();
}

class _AudioMixerSheetBodyState extends State<_AudioMixerSheetBody> {
  AudioMixerSnapshot? _snapshot;
  bool _loading = true;
  bool _refreshing = false;
  String? _error;
  Timer? _masterDebounce;
  final Map<int, Timer> _appDebounces = {};
  bool _draggingMaster = false;
  final Set<int> _draggingAppPids = {};
  DateTime _lastLocalMutationAt = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    final cached = widget.deckService.getCachedAudioSnapshot();
    if (cached != null) {
      _snapshot = cached;
      _loading = false;
    }
    widget.audioRoutingController?.syncFromServer();
    _load(silent: cached != null);
  }

  @override
  void dispose() {
    _masterDebounce?.cancel();
    for (final t in _appDebounces.values) {
      t.cancel();
    }
    super.dispose();
  }

  /// Anti-snapback merge: preserves local slider values while dragging or within 900ms of mutation.
  AudioMixerSnapshot _mergeServerSnapshot(AudioMixerSnapshot incoming) {
    final cur = _snapshot;
    if (cur == null) return incoming;
    final recentMutation =
        DateTime.now().difference(_lastLocalMutationAt) < const Duration(milliseconds: 900);
    final keepMaster = _draggingMaster || recentMutation;
    final mergedSessions = incoming.sessions.map((s) {
      if (_draggingAppPids.contains(s.pid) || recentMutation) {
        for (final local in cur.sessions) {
          if (local.pid == s.pid) {
            return s.copyWith(volumePercent: local.volumePercent, muted: local.muted);
          }
        }
      }
      return s;
    }).toList();
    return AudioMixerSnapshot(
      masterVolumePercent: keepMaster ? cur.masterVolumePercent : incoming.masterVolumePercent,
      masterMuted: keepMaster ? cur.masterMuted : incoming.masterMuted,
      hasMicrophone: incoming.hasMicrophone,
      micMuted: recentMutation ? cur.micMuted : incoming.micMuted,
      defaultOutputId: incoming.defaultOutputId,
      outputDevices: incoming.outputDevices,
      sessions: mergedSessions,
    );
  }

  Future<void> _load({bool silent = false}) async {
    if (!silent) {
      setState(() {
        if (_snapshot == null) _loading = true;
        _error = null;
      });
    } else if (mounted) {
      setState(() => _refreshing = true);
    }
    try {
      final snap = await widget.deckService.getAudioSnapshot();
      if (!mounted) return;
      final merged = _mergeServerSnapshot(snap);
      widget.deckService.updateCachedAudioSnapshot(merged);
      setState(() {
        _snapshot = merged;
        _loading = false;
        _refreshing = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        if (_snapshot == null) {
          _error = e.toString();
        }
        _loading = false;
        _refreshing = false;
      });
    }
  }

  void _updateMasterVolume(int percent) {
    final snap = _snapshot;
    if (snap == null) return;
    _lastLocalMutationAt = DateTime.now();
    final nextSnap = AudioMixerSnapshot(
      masterVolumePercent: percent,
      masterMuted: snap.masterMuted,
      hasMicrophone: snap.hasMicrophone,
      micMuted: snap.micMuted,
      defaultOutputId: snap.defaultOutputId,
      outputDevices: snap.outputDevices,
      sessions: snap.sessions,
    );
    widget.deckService.updateCachedAudioSnapshot(nextSnap);
    setState(() => _snapshot = nextSnap);
    _masterDebounce?.cancel();
    _masterDebounce = Timer(const Duration(milliseconds: 90), () {
      widget.deckService.setMasterAudio(volumePercent: percent).catchError((_) {});
    });
  }

  Future<void> _toggleMasterMute() async {
    final snap = _snapshot;
    if (snap == null) return;
    _lastLocalMutationAt = DateTime.now();
    final next = !snap.masterMuted;
    final nextSnap = AudioMixerSnapshot(
      masterVolumePercent: snap.masterVolumePercent,
      masterMuted: next,
      hasMicrophone: snap.hasMicrophone,
      micMuted: snap.micMuted,
      defaultOutputId: snap.defaultOutputId,
      outputDevices: snap.outputDevices,
      sessions: snap.sessions,
    );
    widget.deckService.updateCachedAudioSnapshot(nextSnap);
    setState(() => _snapshot = nextSnap);
    await widget.deckService.setMasterAudio(mute: next).catchError((_) {});
  }

  Future<void> _toggleMicMute() async {
    final snap = _snapshot;
    if (snap == null || !snap.hasMicrophone) return;
    _lastLocalMutationAt = DateTime.now();
    try {
      final muted = await widget.deckService.toggleMicMute(toggle: true);
      if (!mounted) return;
      final nextSnap = AudioMixerSnapshot(
        masterVolumePercent: snap.masterVolumePercent,
        masterMuted: snap.masterMuted,
        hasMicrophone: snap.hasMicrophone,
        micMuted: muted,
        defaultOutputId: snap.defaultOutputId,
        outputDevices: snap.outputDevices,
        sessions: snap.sessions,
      );
      widget.deckService.updateCachedAudioSnapshot(nextSnap);
      setState(() => _snapshot = nextSnap);
    } catch (_) {}
  }

  Future<void> _switchOutput(String deviceId) async {
    try {
      await widget.deckService.switchAudioOutput(deviceId);
      await _load(silent: true);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Gagal ganti output: $e')),
      );
    }
  }

  void _updateAppVolume(int pid, int percent) {
    final snap = _snapshot;
    if (snap == null) return;
    _lastLocalMutationAt = DateTime.now();
    final updated = snap.sessions
        .map((s) => s.pid == pid ? s.copyWith(volumePercent: percent) : s)
        .toList();
    final nextSnap = AudioMixerSnapshot(
      masterVolumePercent: snap.masterVolumePercent,
      masterMuted: snap.masterMuted,
      hasMicrophone: snap.hasMicrophone,
      micMuted: snap.micMuted,
      defaultOutputId: snap.defaultOutputId,
      outputDevices: snap.outputDevices,
      sessions: updated,
    );
    widget.deckService.updateCachedAudioSnapshot(nextSnap);
    setState(() => _snapshot = nextSnap);
    _appDebounces[pid]?.cancel();
    _appDebounces[pid] = Timer(const Duration(milliseconds: 90), () {
      widget.deckService.setAppAudio(pid: pid, volumePercent: percent).catchError((_) {});
    });
  }

  Future<void> _toggleAppMute(AudioAppSession session) async {
    final snap = _snapshot;
    if (snap == null) return;
    _lastLocalMutationAt = DateTime.now();
    final next = !session.muted;
    final updated = snap.sessions
        .map((s) => s.pid == session.pid ? s.copyWith(muted: next) : s)
        .toList();
    final nextSnap = AudioMixerSnapshot(
      masterVolumePercent: snap.masterVolumePercent,
      masterMuted: snap.masterMuted,
      hasMicrophone: snap.hasMicrophone,
      micMuted: snap.micMuted,
      defaultOutputId: snap.defaultOutputId,
      outputDevices: snap.outputDevices,
      sessions: updated,
    );
    widget.deckService.updateCachedAudioSnapshot(nextSnap);
    setState(() => _snapshot = nextSnap);
    await widget.deckService.setAppAudio(pid: session.pid, mute: next).catchError((_) {});
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final snap = _snapshot;

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
          child: Row(
            children: [
              const Expanded(
                child: Text(
                  'Audio Mixer & Output',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
                ),
              ),
              IconButton(
                tooltip: 'Refresh',
                onPressed: _refreshing ? null : () => _load(silent: _snapshot != null),
                icon: _refreshing
                    ? SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2, color: accent),
                      )
                    : const Icon(Icons.refresh_rounded, size: 20),
              ),
              IconButton(
                tooltip: 'Tutup',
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
              : _error != null || snap == null
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: Text(
                          _error ?? 'Gagal memuat audio.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: theme.colorScheme.secondary),
                        ),
                      ),
                    )
                  : ListView(
                      padding: const EdgeInsets.all(16),
                      children: [
                        if (widget.audioRoutingController != null) ...[
                          AnimatedBuilder(
                            animation: widget.audioRoutingController!,
                            builder: (ctx, _) {
                              final ctrl = widget.audioRoutingController!;
                              final current = ctrl.mode;
                              return Card(
                                child: Padding(
                                  padding: const EdgeInsets.all(14),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          Icon(
                                            current == AudioRoutingMode.pc
                                                ? Icons.laptop_windows_rounded
                                                : (current == AudioRoutingMode.phone
                                                    ? Icons.smartphone_rounded
                                                    : Icons.devices_rounded),
                                            size: 18,
                                            color: accent,
                                          ),
                                          const SizedBox(width: 8),
                                          const Expanded(
                                            child: Text(
                                              'Audio Routing (PC & HP)',
                                              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                                            ),
                                          ),
                                          if (ctrl.isBusy)
                                            SizedBox(
                                              width: 14,
                                              height: 14,
                                              child: CircularProgressIndicator(strokeWidth: 2, color: accent),
                                            )
                                          else if (ctrl.isStreaming)
                                            Container(
                                              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                              decoration: BoxDecoration(
                                                color: accent.withValues(alpha: 0.14),
                                                borderRadius: BorderRadius.circular(999),
                                                border: Border.all(color: accent.withValues(alpha: 0.4)),
                                              ),
                                              child: Text(
                                                'LIVE 48kHz',
                                                style: TextStyle(
                                                  fontSize: 9.5,
                                                  fontWeight: FontWeight.w700,
                                                  color: accent,
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                      const SizedBox(height: 4),
                                      Text(
                                        ctrl.lastError ?? current.description,
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: ctrl.lastError != null
                                              ? theme.colorScheme.error
                                              : theme.colorScheme.secondary,
                                        ),
                                      ),
                                      const SizedBox(height: 10),
                                      Row(
                                        children: [
                                          for (final mode in AudioRoutingMode.values) ...[
                                            if (mode.index > 0) const SizedBox(width: 6),
                                            Expanded(
                                              child: InkWell(
                                                borderRadius: BorderRadius.circular(9),
                                                onTap: ctrl.isBusy
                                                    ? null
                                                    : () async {
                                                        HapticFeedback.selectionClick();
                                                        await ctrl.setMode(mode);
                                                        await _load(silent: _snapshot != null);
                                                      },
                                                child: AnimatedContainer(
                                                  duration: const Duration(milliseconds: 160),
                                                  padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
                                                  decoration: BoxDecoration(
                                                    color: current == mode
                                                        ? accent.withValues(alpha: 0.16)
                                                        : GlassDialogTokens.cardFill,
                                                    borderRadius: BorderRadius.circular(9),
                                                    border: Border.all(
                                                      color: current == mode
                                                          ? accent
                                                          : GlassDialogTokens.hairline,
                                                      width: current == mode ? 1.3 : 1,
                                                    ),
                                                  ),
                                                  child: Column(
                                                    mainAxisSize: MainAxisSize.min,
                                                    children: [
                                                      Icon(
                                                        mode == AudioRoutingMode.pc
                                                            ? Icons.laptop_windows_rounded
                                                            : (mode == AudioRoutingMode.phone
                                                                ? Icons.smartphone_rounded
                                                                : Icons.devices_rounded),
                                                        size: 16,
                                                        color: current == mode
                                                            ? accent
                                                            : theme.colorScheme.secondary,
                                                      ),
                                                      const SizedBox(height: 3),
                                                      Text(
                                                        mode.shortLabel,
                                                        maxLines: 1,
                                                        overflow: TextOverflow.ellipsis,
                                                        style: TextStyle(
                                                          fontSize: 11.5,
                                                          fontWeight: current == mode
                                                              ? FontWeight.w700
                                                              : FontWeight.w500,
                                                          color: current == mode ? accent : null,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                          const SizedBox(height: 12),
                        ],

                        // Master + Mic Card
                        Card(
                          child: Padding(
                            padding: const EdgeInsets.all(14),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    IconButton(
                                      onPressed: _toggleMasterMute,
                                      icon: Icon(
                                        snap.masterMuted
                                            ? Icons.volume_off_rounded
                                            : Icons.volume_up_rounded,
                                        color: snap.masterMuted ? theme.colorScheme.error : accent,
                                      ),
                                    ),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          const Text(
                                            'Master Volume',
                                            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                                          ),
                                          Text(
                                            snap.masterMuted ? 'Muted' : '${snap.masterVolumePercent}%',
                                            style: TextStyle(fontSize: 12, color: theme.colorScheme.secondary),
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (snap.hasMicrophone)
                                      FilledButton.tonalIcon(
                                        onPressed: _toggleMicMute,
                                        icon: Icon(
                                          snap.micMuted ? Icons.mic_off_rounded : Icons.mic_rounded,
                                          size: 18,
                                          color: snap.micMuted ? theme.colorScheme.error : accent,
                                        ),
                                        label: Text(snap.micMuted ? 'Mic Off' : 'Mic On'),
                                      ),
                                  ],
                                ),
                                Slider(
                                  value: snap.masterVolumePercent.toDouble(),
                                  min: 0,
                                  max: 100,
                                  onChangeStart: (_) => _draggingMaster = true,
                                  onChanged: (v) => _updateMasterVolume(v.round()),
                                  onChangeEnd: (_) => _draggingMaster = false,
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 16),

                        // Output Switcher (Headset / Speaker)
                        Text(
                          'Output Audio',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: theme.colorScheme.secondary,
                          ),
                        ),
                        const SizedBox(height: 8),
                        for (final dev in snap.outputDevices) ...[
                          Card(
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                              side: BorderSide(
                                color: dev.isDefault ? accent : theme.dividerColor,
                                width: dev.isDefault ? 1.4 : 1,
                              ),
                            ),
                            child: ListTile(
                              dense: true,
                              leading: Icon(
                                dev.name.toLowerCase().contains('head') ||
                                        dev.name.toLowerCase().contains('ear')
                                    ? Icons.headphones_rounded
                                    : Icons.speaker_rounded,
                                color: dev.isDefault ? accent : theme.colorScheme.secondary,
                              ),
                              title: Text(
                                dev.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                              ),
                              trailing: dev.isDefault
                                  ? Icon(Icons.check_circle_rounded, color: accent, size: 20)
                                  : null,
                              onTap: dev.isDefault ? null : () => _switchOutput(dev.id),
                            ),
                          ),
                          const SizedBox(height: 8),
                        ],
                        const SizedBox(height: 10),

                        // Per-App Audio Sessions
                        Text(
                          'Per-App Mixer (${snap.sessions.length})',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: theme.colorScheme.secondary,
                          ),
                        ),
                        const SizedBox(height: 8),
                        if (snap.sessions.isEmpty)
                          Card(
                            child: Padding(
                              padding: const EdgeInsets.all(16),
                              child: Text(
                                'Belum ada aplikasi yang sedang memutar audio.',
                                style: TextStyle(fontSize: 13, color: theme.colorScheme.secondary),
                              ),
                            ),
                          )
                        else
                          for (final app in snap.sessions) ...[
                            Card(
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
                                child: Column(
                                  children: [
                                    Row(
                                      children: [
                                        IconButton(
                                          visualDensity: VisualDensity.compact,
                                          onPressed: () => _toggleAppMute(app),
                                            icon: Icon(
                                              app.muted
                                                  ? Icons.volume_off_rounded
                                                  : Icons.volume_up_rounded,
                                              size: 20,
                                              color: app.muted ? theme.colorScheme.error : accent,
                                            ),
                                        ),
                                        Expanded(
                                          child: Text(
                                            app.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 13.5,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ),
                                        Text(
                                          app.muted ? 'Muted' : '${app.volumePercent}%',
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: theme.colorScheme.secondary,
                                          ),
                                        ),
                                      ],
                                    ),
                                    Slider(
                                      value: app.volumePercent.toDouble(),
                                      min: 0,
                                      max: 100,
                                      onChangeStart: (_) => _draggingAppPids.add(app.pid),
                                      onChanged: (v) => _updateAppVolume(app.pid, v.round()),
                                      onChangeEnd: (_) => _draggingAppPids.remove(app.pid),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(height: 8),
                          ],
                      ],
                    ),
        ),
      ],
    );
  }
}
