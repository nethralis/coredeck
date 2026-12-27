import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/audio_routing_controller.dart';
import '../../core/deck_service.dart';
import '../../models/deck_feature_models.dart';

Future<void> showAudioMixerSheet(
  BuildContext context,
  DeckService deckService, {
  AudioRoutingController? audioRoutingController,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Theme.of(context).scaffoldBackgroundColor,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
    ),
    builder: (_) => FractionallySizedBox(
      heightFactor: 0.86,
      child: _AudioMixerSheetBody(
        deckService: deckService,
        audioRoutingController: audioRoutingController,
      ),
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
  String? _error;
  Timer? _masterDebounce;
  final Map<int, Timer> _appDebounces = {};

  @override
  void initState() {
    super.initState();
    widget.audioRoutingController?.syncFromServer();
    _load();
  }

  @override
  void dispose() {
    _masterDebounce?.cancel();
    for (final t in _appDebounces.values) {
      t.cancel();
    }
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      if (_snapshot == null) _loading = true;
      _error = null;
    });
    try {
      final snap = await widget.deckService.getAudioSnapshot();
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

  void _updateMasterVolume(int percent) {
    final snap = _snapshot;
    if (snap == null) return;
    setState(() {
      _snapshot = AudioMixerSnapshot(
        masterVolumePercent: percent,
        masterMuted: snap.masterMuted,
        hasMicrophone: snap.hasMicrophone,
        micMuted: snap.micMuted,
        defaultOutputId: snap.defaultOutputId,
        outputDevices: snap.outputDevices,
        sessions: snap.sessions,
      );
    });
    _masterDebounce?.cancel();
    _masterDebounce = Timer(const Duration(milliseconds: 90), () {
      widget.deckService.setMasterAudio(volumePercent: percent).catchError((_) {});
    });
  }

  Future<void> _toggleMasterMute() async {
    final snap = _snapshot;
    if (snap == null) return;
    final next = !snap.masterMuted;
    setState(() {
      _snapshot = AudioMixerSnapshot(
        masterVolumePercent: snap.masterVolumePercent,
        masterMuted: next,
        hasMicrophone: snap.hasMicrophone,
        micMuted: snap.micMuted,
        defaultOutputId: snap.defaultOutputId,
        outputDevices: snap.outputDevices,
        sessions: snap.sessions,
      );
    });
    await widget.deckService.setMasterAudio(mute: next).catchError((_) {});
  }

  Future<void> _toggleMicMute() async {
    final snap = _snapshot;
    if (snap == null || !snap.hasMicrophone) return;
    try {
      final muted = await widget.deckService.toggleMicMute(toggle: true);
      if (!mounted) return;
      setState(() {
        _snapshot = AudioMixerSnapshot(
          masterVolumePercent: snap.masterVolumePercent,
          masterMuted: snap.masterMuted,
          hasMicrophone: snap.hasMicrophone,
          micMuted: muted,
          defaultOutputId: snap.defaultOutputId,
          outputDevices: snap.outputDevices,
          sessions: snap.sessions,
        );
      });
    } catch (_) {}
  }

  Future<void> _switchOutput(String deviceId) async {
    try {
      await widget.deckService.switchAudioOutput(deviceId);
      await _load();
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
    final updated = snap.sessions
        .map((s) => s.pid == pid ? s.copyWith(volumePercent: percent) : s)
        .toList();
    setState(() {
      _snapshot = AudioMixerSnapshot(
        masterVolumePercent: snap.masterVolumePercent,
        masterMuted: snap.masterMuted,
        hasMicrophone: snap.hasMicrophone,
        micMuted: snap.micMuted,
        defaultOutputId: snap.defaultOutputId,
        outputDevices: snap.outputDevices,
        sessions: updated,
      );
    });
    _appDebounces[pid]?.cancel();
    _appDebounces[pid] = Timer(const Duration(milliseconds: 90), () {
      widget.deckService.setAppAudio(pid: pid, volumePercent: percent).catchError((_) {});
    });
  }

  Future<void> _toggleAppMute(AudioAppSession session) async {
    final snap = _snapshot;
    if (snap == null) return;
    final next = !session.muted;
    final updated = snap.sessions
        .map((s) => s.pid == session.pid ? s.copyWith(muted: next) : s)
        .toList();
    setState(() {
      _snapshot = AudioMixerSnapshot(
        masterVolumePercent: snap.masterVolumePercent,
        masterMuted: snap.masterMuted,
        hasMicrophone: snap.hasMicrophone,
        micMuted: snap.micMuted,
        defaultOutputId: snap.defaultOutputId,
        outputDevices: snap.outputDevices,
        sessions: updated,
      );
    });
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
                onPressed: _load,
                icon: const Icon(Icons.refresh_rounded, size: 20),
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
                                                        await _load();
                                                      },
                                                child: AnimatedContainer(
                                                  duration: const Duration(milliseconds: 160),
                                                  padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
                                                  decoration: BoxDecoration(
                                                    color: current == mode
                                                        ? accent.withValues(alpha: 0.16)
                                                        : theme.scaffoldBackgroundColor,
                                                    borderRadius: BorderRadius.circular(9),
                                                    border: Border.all(
                                                      color: current == mode ? accent : theme.dividerColor,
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
                                  onChanged: (v) => _updateMasterVolume(v.round()),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 16),

                        // Output Switcher (Headset <-> Speaker)
                        Text(
                          'OUTPUT AUDIO (HEADSET / SPEAKER)',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.6,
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
                          'PER-APP MIXER (${snap.sessions.length})',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.6,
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
                                      onChanged: (v) => _updateAppVolume(app.pid, v.round()),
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
