import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/audio_routing_controller.dart';
import '../../core/deck_service.dart';
import '../../models/deck_feature_models.dart';
import '../../theme/coredeck_theme.dart';
import '../../widgets/glass_dialog.dart';
import '../../widgets/tactile_press.dart';

const Color _kMixerSurface = Color(0xFF262523);
const Color _kMixerElevated = Color(0xFF2E2D2B);
const Color _kMixerTrack = Color(0xFF3A3835);
const Color _kMixerText = Color(0xFFEDE6DA);
const Color _kMixerMuted = Color(0xFF8F887E);
const Color _kMixerTerracotta = QoveSemanticColors.danger; // #D16969
const Cubic _kMixerEaseOut = Cubic(0.23, 1.0, 0.32, 1.0);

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
  int? _lastMasterHapticBucket;
  final Set<int> _draggingAppPids = {};
  final Map<int, int> _lastAppHapticBuckets = {};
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
        SnackBar(content: Text('Failed to switch output: $e')),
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
                tooltip: 'Close',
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
                          _error ?? 'Failed to load audio.',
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
                                              'Audio Routing (PC & Phone)',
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
                                              child: TactilePress(
                                                enabled: !ctrl.isBusy,
                                                pressedScale: 0.96,
                                                haptic: TactileHaptic.selection,
                                                onTap: ctrl.isBusy
                                                    ? null
                                                    : () async {
                                                        await ctrl.setMode(mode);
                                                        await _load(silent: _snapshot != null);
                                                      },
                                                child: AnimatedContainer(
                                                  duration: const Duration(milliseconds: 160),
                                                  curve: _kMixerEaseOut,
                                                  padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
                                                  decoration: BoxDecoration(
                                                    color: current == mode
                                                        ? Color.alphaBlend(
                                                            accent.withValues(alpha: 0.11),
                                                            _kMixerSurface,
                                                          )
                                                        : _kMixerElevated,
                                                    borderRadius: BorderRadius.circular(10),
                                                    border: Border.all(
                                                      color: current == mode
                                                          ? accent
                                                          : GlassDialogTokens.hairline,
                                                      width: current == mode ? 1.25 : 1.0,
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
                                                            : _kMixerMuted,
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
                                                          color: current == mode
                                                              ? accent
                                                              : _kMixerText,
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
                                    _AudioPadToggle(
                                      tooltip: snap.masterMuted
                                          ? 'Unmute Speaker'
                                          : 'Mute Speaker',
                                      icon: snap.masterMuted
                                          ? Icons.volume_off_rounded
                                          : Icons.volume_up_rounded,
                                      isOffOrMuted: snap.masterMuted,
                                      accent: accent,
                                      width: 38,
                                      height: 38,
                                      iconSize: 19,
                                      onTap: _toggleMasterMute,
                                    ),
                                    const SizedBox(width: 11),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          const Text(
                                            'Master Volume',
                                            style: TextStyle(
                                              fontSize: 14,
                                              fontWeight: FontWeight.w600,
                                              color: _kMixerText,
                                            ),
                                          ),
                                          const SizedBox(height: 1),
                                          Text(
                                            snap.masterMuted
                                                ? 'Muted'
                                                : '${snap.masterVolumePercent}%',
                                            style: TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.w500,
                                              color: snap.masterMuted
                                                  ? _kMixerTerracotta
                                                  : _kMixerMuted,
                                              fontFeatures: const [
                                                FontFeature.tabularFigures(),
                                              ],
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (snap.hasMicrophone) ...[
                                      const SizedBox(width: 8),
                                      _AudioPadToggle(
                                        key: const ValueKey('audio_mixer_mic_toggle'),
                                        tooltip: snap.micMuted
                                            ? 'Unmute PC Mic'
                                            : 'Mute PC Mic',
                                        icon: snap.micMuted
                                            ? Icons.mic_off_rounded
                                            : Icons.mic_rounded,
                                        label: snap.micMuted ? 'Mic Off' : 'Mic On',
                                        isOffOrMuted: snap.micMuted,
                                        accent: accent,
                                        height: 38,
                                        iconSize: 16,
                                        padding: const EdgeInsets.symmetric(horizontal: 12),
                                        onTap: _toggleMicMute,
                                      ),
                                    ],
                                  ],
                                ),
                                const SizedBox(height: 6),
                                SliderTheme(
                                  data: SliderTheme.of(context).copyWith(
                                    activeTrackColor: snap.masterMuted
                                        ? const Color(0xFF4A4743)
                                        : accent,
                                    inactiveTrackColor: _kMixerTrack,
                                    thumbColor: snap.masterMuted ? _kMixerMuted : accent,
                                    overlayColor: accent.withValues(alpha: 0.14),
                                  ),
                                  child: Slider(
                                    value: snap.masterVolumePercent.toDouble(),
                                    min: 0,
                                    max: 100,
                                    onChangeStart: (v) {
                                      _draggingMaster = true;
                                      _lastMasterHapticBucket = v.round() ~/ 5;
                                      HapticFeedback.selectionClick();
                                    },
                                    onChanged: (v) {
                                      final pct = v.round();
                                      final bucket = pct ~/ 5;
                                      if (bucket != _lastMasterHapticBucket) {
                                        _lastMasterHapticBucket = bucket;
                                        HapticFeedback.selectionClick();
                                      }
                                      _updateMasterVolume(pct);
                                    },
                                    onChangeEnd: (_) => _draggingMaster = false,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 16),

                        // Output Switcher (Headset / Speaker)
                        Text(
                          'Audio Output',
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
                              onTap: dev.isDefault
                                  ? null
                                  : () {
                                      HapticFeedback.selectionClick();
                                      _switchOutput(dev.id);
                                    },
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
                                'No apps are currently playing audio.',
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
                                        _AudioPadToggle(
                                          tooltip: app.muted ? 'Unmute ${app.name}' : 'Mute ${app.name}',
                                          icon: app.muted
                                              ? Icons.volume_off_rounded
                                              : Icons.volume_up_rounded,
                                          isOffOrMuted: app.muted,
                                          accent: accent,
                                          width: 32,
                                          height: 32,
                                          iconSize: 16,
                                          borderRadius: 9,
                                          onTap: () => _toggleAppMute(app),
                                        ),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Text(
                                            app.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 13.5,
                                              fontWeight: FontWeight.w600,
                                              color: _kMixerText,
                                            ),
                                          ),
                                        ),
                                        Text(
                                          app.muted ? 'Muted' : '${app.volumePercent}%',
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                            color: app.muted
                                                ? _kMixerTerracotta
                                                : _kMixerMuted,
                                            fontFeatures: const [
                                              FontFeature.tabularFigures(),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                    SliderTheme(
                                      data: SliderTheme.of(context).copyWith(
                                        activeTrackColor: app.muted
                                            ? const Color(0xFF4A4743)
                                            : accent,
                                        inactiveTrackColor: _kMixerTrack,
                                        thumbColor: app.muted ? _kMixerMuted : accent,
                                        overlayColor: accent.withValues(alpha: 0.14),
                                      ),
                                      child: Slider(
                                        value: app.volumePercent.toDouble(),
                                        min: 0,
                                        max: 100,
                                        onChangeStart: (v) {
                                          _draggingAppPids.add(app.pid);
                                          _lastAppHapticBuckets[app.pid] = v.round() ~/ 5;
                                          HapticFeedback.selectionClick();
                                        },
                                        onChanged: (v) {
                                          final pct = v.round();
                                          final bucket = pct ~/ 5;
                                          if (_lastAppHapticBuckets[app.pid] != bucket) {
                                            _lastAppHapticBuckets[app.pid] = bucket;
                                            HapticFeedback.selectionClick();
                                          }
                                          _updateAppVolume(app.pid, pct);
                                        },
                                        onChangeEnd: (_) => _draggingAppPids.remove(app.pid),
                                      ),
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

/// Unified Warm Charcoal Matte toggle pad matching the Audio Routing
/// (`Laptop` / `Phone` / `Both`) pad visual language:
/// - Active / On: warm charcoal fill + subtle Champagne Amber tint (~11%),
///   `#D9A773` border, sharp `#D9A773` icon & text.
/// - Off / Muted: warm charcoal fill + soft Terracotta `#D16969` tint & border,
///   crisp `mic_off` / `volume_off` icon & text.
class _AudioPadToggle extends StatelessWidget {
  final String tooltip;
  final IconData icon;
  final String? label;
  final bool isOffOrMuted;
  final Color accent;
  final double? width;
  final double height;
  final double iconSize;
  final double borderRadius;
  final EdgeInsetsGeometry? padding;
  final VoidCallback onTap;

  const _AudioPadToggle({
    super.key,
    required this.tooltip,
    required this.icon,
    this.label,
    required this.isOffOrMuted,
    required this.accent,
    this.width,
    this.height = 38,
    this.iconSize = 18,
    this.borderRadius = 10,
    this.padding,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final Color stateColor = isOffOrMuted ? _kMixerTerracotta : accent;
    final Color fill = Color.alphaBlend(
      stateColor.withValues(alpha: isOffOrMuted ? 0.12 : 0.11),
      _kMixerSurface,
    );
    final Color border = isOffOrMuted
        ? _kMixerTerracotta.withValues(alpha: 0.85)
        : accent;

    return Tooltip(
      message: tooltip,
      child: TactilePress(
        pressedScale: 0.96,
        haptic: TactileHaptic.selection,
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: _kMixerEaseOut,
          width: width,
          height: height,
          padding: padding,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: fill,
            borderRadius: BorderRadius.circular(borderRadius),
            border: Border.all(
              color: border,
              width: 1.25,
            ),
          ),
          child: label == null
              ? Icon(icon, size: iconSize, color: stateColor)
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(icon, size: iconSize, color: stateColor),
                    const SizedBox(width: 6),
                    Text(
                      label!,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: stateColor,
                        letterSpacing: -0.1,
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}
