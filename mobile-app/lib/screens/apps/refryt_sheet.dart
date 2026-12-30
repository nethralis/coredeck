import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/apps_service.dart';
import '../../core/connection_manager.dart';
import '../../widgets/glass_dialog.dart';
import '../../widgets/tactile_press.dart';

Future<void> showRefrytSheet(BuildContext context, ConnectionManager connectionManager) {
  return showGlassBottomSheet<void>(
    context: context,
    heightFactor: 0.90,
    builder: (_) => RefrytSheetContent(connectionManager: connectionManager),
  );
}

/// Interactive Refryt Companion bottom-sheet content using dark frosted glass
/// tokens (`GlassDialogTokens`) with zero `BackdropFilter` inside scrolling lists.
class RefrytSheetContent extends StatefulWidget {
  final ConnectionManager? connectionManager;
  final AppsService? appsService;
  final RefrytSnapshot? initialSnapshot;
  final Stream<Map<String, dynamic>>? wsEvents;
  final Future<RefrytSnapshot> Function()? onFetchSnapshot;
  final Future<({bool ok, String message})> Function(String action)? onControl;
  final Future<({bool ok, String message, double? positionSec, bool fallbackUsed})> Function(
    double positionSec,
  )? onSeek;
  final Future<({bool ok, String message, int? volumePercent, bool? muted})> Function({
    int? volumePercent,
    bool? mute,
    bool toggleMute,
  })? onSetVolume;
  final Future<String> Function(int index)? onJumpQueue;
  final Future<({bool ok, String message})> Function(RefrytTrack track)? onPlayTrack;
  final Future<({bool ok, String message, bool isRunning})> Function()? onLaunch;
  final Future<({bool ok, String message, bool isRunning})> Function()? onClose;

  const RefrytSheetContent({
    super.key,
    this.connectionManager,
    this.appsService,
    this.initialSnapshot,
    this.wsEvents,
    this.onFetchSnapshot,
    this.onControl,
    this.onSeek,
    this.onSetVolume,
    this.onJumpQueue,
    this.onPlayTrack,
    this.onLaunch,
    this.onClose,
  });

  static String formatDuration(num seconds) {
    final total = seconds.isFinite && seconds > 0 ? seconds.floor() : 0;
    if (total <= 0) return '0:00';
    final h = total ~/ 3600;
    final m = (total % 3600) ~/ 60;
    final s = total % 60;
    if (h > 0) {
      return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    }
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  static List<({int originalIndex, RefrytTrack track})> filterTracks(
    List<RefrytTrack> source,
    String rawQuery,
  ) {
    final q = rawQuery.trim().toLowerCase();
    final out = <({int originalIndex, RefrytTrack track})>[];
    for (int i = 0; i < source.length; i++) {
      final t = source[i];
      if (q.isEmpty ||
          t.title.toLowerCase().contains(q) ||
          t.artist.toLowerCase().contains(q) ||
          (t.album?.toLowerCase().contains(q) ?? false)) {
        out.add((originalIndex: i, track: t));
      }
    }
    return out;
  }

  @override
  State<RefrytSheetContent> createState() => _RefrytSheetContentState();
}

class _RefrytSheetContentState extends State<RefrytSheetContent> {
  AppsService? get _apps =>
      widget.appsService ??
      (widget.connectionManager != null ? AppsService(widget.connectionManager!) : null);

  final TextEditingController _searchCtrl = TextEditingController();
  RefrytSnapshot? _snapshot;
  bool _loading = true;
  bool _busyLifecycle = false;
  String? _error;
  int _tab = 0; // 0 = Queue, 1 = Liked, 2 = Recent
  String _searchQuery = '';

  // Smooth live progress ticker (strictly active ONLY while playing, 0% CPU when idle/paused)
  Timer? _progressTicker;
  double _displayPosSec = 0;
  bool _isSeeking = false;
  double _seekDraftSec = 0;

  // Per-app volume slider drag state
  bool _isDraggingVolume = false;
  double _volumeDraft = 50;
  Timer? _volumeDebounce;

  StreamSubscription<Map<String, dynamic>>? _wsSub;

  @override
  void initState() {
    super.initState();
    if (widget.initialSnapshot != null) {
      _snapshot = widget.initialSnapshot;
      _loading = false;
      _syncDerivedFromSnapshot(widget.initialSnapshot!);
    } else {
      _load();
    }

    final stream = widget.wsEvents ?? widget.connectionManager?.wsEvents;
    _wsSub = stream?.listen((event) {
      if (event['type']?.toString() == 'refryt_update' && mounted) {
        _load(silent: true);
      }
    });
  }

  @override
  void dispose() {
    _progressTicker?.cancel();
    _volumeDebounce?.cancel();
    _wsSub?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _syncDerivedFromSnapshot(RefrytSnapshot snap) {
    final pos = snap.effectivePositionSec(DateTime.now());
    if (!_isSeeking) {
      _displayPosSec = pos;
    }
    if (!_isDraggingVolume) {
      _volumeDraft = snap.volumePercent.toDouble().clamp(0, 100);
    }
    _syncProgressTicker(snap);
  }

  void _syncProgressTicker(RefrytSnapshot snap) {
    final shouldTick = snap.isRunning && snap.isPlaying && snap.resolvedDurationSec > 0;
    if (!shouldTick) {
      _progressTicker?.cancel();
      _progressTicker = null;
      return;
    }
    _progressTicker ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final cur = _snapshot;
      if (cur == null || !cur.isRunning || !cur.isPlaying) {
        _progressTicker?.cancel();
        _progressTicker = null;
        return;
      }
      if (_isSeeking) return;
      setState(() {
        _displayPosSec = cur.effectivePositionSec(DateTime.now());
      });
    });
  }

  Future<void> _load({bool silent = false}) async {
    final fetcher = widget.onFetchSnapshot ?? _apps?.getRefrytSnapshot;
    if (fetcher == null) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final snap = await fetcher();
      if (!mounted) return;
      setState(() {
        _snapshot = snap;
        _loading = false;
        _error = null;
        _syncDerivedFromSnapshot(snap);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  void _snack(String msg) {
    if (!mounted || msg.trim().isEmpty) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(milliseconds: 1600)),
    );
  }

  Future<void> _control(String action) async {
    HapticFeedback.selectionClick();
    try {
      final handler = widget.onControl ??
          (_apps != null ? (a) => _apps!.refrytControl(a) : null);
      if (handler == null) return;
      final res = await handler(action);
      if (!res.ok && res.message.isNotEmpty) {
        _snack(res.message);
      }
      Future<void>.delayed(const Duration(milliseconds: 280), () {
        if (mounted) _load(silent: true);
      });
    } catch (e) {
      _snack('Gagal: $e');
    }
  }

  Future<void> _commitSeek(double targetSec) async {
    HapticFeedback.selectionClick();
    setState(() {
      _isSeeking = false;
      _displayPosSec = targetSec;
    });
    try {
      final handler = widget.onSeek ??
          (_apps != null ? (pos) => _apps!.refrytSeek(positionSec: pos) : null);
      if (handler == null) return;
      final res = await handler(targetSec);
      if (res.positionSec != null && mounted) {
        setState(() => _displayPosSec = res.positionSec!);
      }
      if (!res.ok && res.message.isNotEmpty) {
        _snack(res.message);
      }
      Future<void>.delayed(const Duration(milliseconds: 260), () {
        if (mounted) _load(silent: true);
      });
    } catch (e) {
      _snack('Gagal seek: $e');
    }
  }

  Future<void> _applyVolume({int? volumePercent, bool? mute, bool toggleMute = false}) async {
    try {
      final handler = widget.onSetVolume ??
          (_apps != null
              ? ({int? volumePercent, bool? mute, bool toggleMute = false}) =>
                  _apps!.refrytSetVolume(
                    volumePercent: volumePercent,
                    mute: mute,
                    toggleMute: toggleMute,
                  )
              : null);
      if (handler == null) return;
      final res = await handler(
        volumePercent: volumePercent,
        mute: mute,
        toggleMute: toggleMute,
      );
      if (!res.ok && res.message.isNotEmpty) {
        _snack(res.message);
      }
      Future<void>.delayed(const Duration(milliseconds: 220), () {
        if (mounted) _load(silent: true);
      });
    } catch (e) {
      _snack('Gagal ubah volume: $e');
    }
  }

  Future<void> _jumpQueue(int originalIndex) async {
    HapticFeedback.mediumImpact();
    try {
      final handler = widget.onJumpQueue ??
          (_apps != null ? (i) => _apps!.refrytJumpQueue(i) : null);
      if (handler == null) return;
      final msg = await handler(originalIndex);
      _snack(msg);
      Future<void>.delayed(const Duration(milliseconds: 380), () {
        if (mounted) _load(silent: true);
      });
    } catch (e) {
      _snack('Gagal pindah lagu: $e');
    }
  }

  Future<void> _playTrack(RefrytTrack track) async {
    HapticFeedback.mediumImpact();
    try {
      final handler = widget.onPlayTrack ??
          (_apps != null
              ? (t) => _apps!.refrytPlayTrack(
                    videoId: t.videoId,
                    title: t.title,
                    artist: t.artist,
                  )
              : null);
      if (handler == null) return;
      final res = await handler(track);
      _snack(res.message);
      Future<void>.delayed(const Duration(milliseconds: 450), () {
        if (mounted) _load(silent: true);
      });
    } catch (e) {
      _snack('Gagal memutar lagu: $e');
    }
  }

  Future<void> _toggleLifecycle(bool currentlyRunning) async {
    if (_busyLifecycle) return;
    HapticFeedback.mediumImpact();
    setState(() => _busyLifecycle = true);
    try {
      final res = currentlyRunning
          ? await (widget.onClose ?? _apps?.refrytClose)?.call()
          : await (widget.onLaunch ?? _apps?.refrytLaunch)?.call();
      if (res != null) {
        _snack(res.message);
      }
      await Future<void>.delayed(const Duration(milliseconds: 350));
      if (mounted) {
        await _load(silent: true);
      }
    } catch (e) {
      _snack('Gagal: $e');
    } finally {
      if (mounted) setState(() => _busyLifecycle = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final muted = GlassDialogTokens.textMuted;
    final snap = _snapshot;

    return Column(
      children: [
        _buildHeader(theme, accent, snap),
        const Divider(height: 1, color: GlassDialogTokens.hairline),
        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _error != null
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          _error!,
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontSize: 13, color: GlassDialogTokens.textMuted),
                        ),
                      ),
                    )
                  : snap == null || !snap.installed
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Text(
                                  'Refryt belum terdeteksi di PC.',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    color: GlassDialogTokens.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                const Text(
                                  'Instal atau buka Refryt di PC untuk menampilkan Queue, Liked, dan kontrol media.',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(fontSize: 12.5, color: GlassDialogTokens.textMuted),
                                ),
                              ],
                            ),
                          ),
                        )
                      : Column(
                          children: [
                            Padding(
                              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                              child: snap.isRunning
                                  ? _buildRunningPlayerCard(accent, muted, snap)
                                  : _buildStoppedCard(accent, muted, snap),
                            ),
                            _buildTabs(accent, snap),
                            _buildSearchBar(accent),
                            Expanded(child: _buildTrackList(theme, accent, muted, snap)),
                          ],
                        ),
        ),
      ],
    );
  }

  Widget _buildHeader(ThemeData theme, Color accent, RefrytSnapshot? snap) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 10, 10),
      child: Row(
        children: [
          Icon(Icons.library_music_rounded, size: 19, color: accent),
          const SizedBox(width: 8),
          const Expanded(
            child: Text(
              'Refryt',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: GlassDialogTokens.textPrimary,
              ),
            ),
          ),
          IconButton(
            tooltip: 'Refresh',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 36, height: 36),
            onPressed: _load,
            icon: const Icon(Icons.refresh_rounded, size: 19),
          ),
          IconButton(
            tooltip: 'Tutup sheet',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 36, height: 36),
            onPressed: () => Navigator.of(context).pop(),
            icon: const Icon(Icons.close_rounded, size: 19),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusAndLifecycleRow(Color accent, RefrytSnapshot snap) {
    final isRunning = snap.isRunning;
    final isPlaying = snap.isPlaying;
    final statusLabel = !isRunning ? 'Stopped' : (isPlaying ? 'Playing' : 'Paused');
    final statusColor = !isRunning
        ? GlassDialogTokens.textMuted
        : (isPlaying ? const Color(0xFF34D399) : accent);

    return Row(
      children: [
        Container(
          key: const ValueKey('refryt_status_pill'),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: statusColor.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: statusColor.withValues(alpha: 0.35), width: 0.8),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(shape: BoxShape.circle, color: statusColor),
              ),
              const SizedBox(width: 5),
              Text(
                statusLabel,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: statusColor,
                ),
              ),
            ],
          ),
        ),
        const Spacer(),
        if (isRunning)
          OutlinedButton.icon(
            key: const ValueKey('refryt_lifecycle_btn'),
            onPressed: _busyLifecycle ? null : () => _toggleLifecycle(true),
            style: OutlinedButton.styleFrom(
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              visualDensity: VisualDensity.compact,
              minimumSize: const Size(0, 30),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              foregroundColor: const Color(0xFFF87171),
              side: const BorderSide(color: Color.fromRGBO(248, 113, 113, 0.38)),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
            ),
            icon: _busyLifecycle
                ? const SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(strokeWidth: 1.8),
                  )
                : const Icon(Icons.power_settings_new_rounded, size: 14),
            label: const Text(
              'Tutup Refryt',
              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600),
            ),
          )
        else
          FilledButton.icon(
            key: const ValueKey('refryt_lifecycle_btn'),
            onPressed: _busyLifecycle ? null : () => _toggleLifecycle(false),
            style: FilledButton.styleFrom(
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              visualDensity: VisualDensity.compact,
              minimumSize: const Size(0, 32),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
            ),
            icon: _busyLifecycle
                ? const SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(strokeWidth: 1.8),
                  )
                : const Icon(Icons.play_arrow_rounded, size: 15),
            label: const Text(
              'Buka Refryt',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
      ],
    );
  }

  Widget _buildStoppedCard(Color accent, Color muted, RefrytSnapshot snap) {
    final lastTrack = (snap.currentIndex >= 0 && snap.currentIndex < snap.queue.length)
        ? snap.queue[snap.currentIndex]
        : (snap.recent.isNotEmpty ? snap.recent.first : null);

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: GlassDialogTokens.cardFill,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: GlassDialogTokens.hairline, width: 0.9),
      ),
      child: Column(
        children: [
          _buildStatusAndLifecycleRow(accent, snap),
          const SizedBox(height: 10),
          Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: _coverImage(lastTrack?.thumbnailUrl, accent),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Refryt sedang tidak berjalan',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: GlassDialogTokens.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      lastTrack != null
                          ? 'Terakhir: ${lastTrack.title} — ${lastTrack.artist}'
                          : 'Buka Refryt atau pilih lagu dari daftar di bawah.',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: muted),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildRunningPlayerCard(Color accent, Color muted, RefrytSnapshot snap) {
    final now = snap.nowPlaying;
    final dur = snap.resolvedDurationSec;
    final activePos = _isSeeking ? _seekDraftSec : _displayPosSec;
    final sliderMax = dur > 0 ? dur : 1.0;
    final sliderVal = activePos.clamp(0.0, sliderMax);
    final volVal = (_isDraggingVolume ? _volumeDraft : snap.volumePercent.toDouble()).clamp(0.0, 100.0);

    final repeatIcon = snap.repeat == 'one' ? Icons.repeat_one_rounded : Icons.repeat_rounded;
    final repeatActive = snap.repeat == 'one' || snap.repeat == 'all';

    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      decoration: BoxDecoration(
        color: GlassDialogTokens.cardFill,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: GlassDialogTokens.hairline, width: 0.9),
      ),
      child: Column(
        children: [
          _buildStatusAndLifecycleRow(accent, snap),
          const SizedBox(height: 10),
          Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: _coverImage(now?.thumbnailUrl, accent),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      now?.title ?? 'Tidak ada lagu aktif',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                        color: GlassDialogTokens.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      now?.artist ?? '—',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, color: muted),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),

          // Live Progress Bar + Drag-to-Seek
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3.0,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 13),
              activeTrackColor: accent,
              inactiveTrackColor: Colors.white.withValues(alpha: 0.14),
              thumbColor: accent,
            ),
            child: Slider(
              key: const ValueKey('refryt_seek_slider'),
              value: sliderVal,
              min: 0,
              max: sliderMax,
              onChangeStart: dur > 0
                  ? (v) => setState(() {
                        _isSeeking = true;
                        _seekDraftSec = v;
                      })
                  : null,
              onChanged: dur > 0
                  ? (v) => setState(() {
                        _isSeeking = true;
                        _seekDraftSec = v;
                      })
                  : null,
              onChangeEnd: dur > 0 ? _commitSeek : null,
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  RefrytSheetContent.formatDuration(sliderVal),
                  key: const ValueKey('refryt_pos_text'),
                  style: TextStyle(
                    fontSize: 11,
                    color: muted,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                Text(
                  dur > 0 ? RefrytSheetContent.formatDuration(dur) : '--:--',
                  key: const ValueKey('refryt_dur_text'),
                  style: TextStyle(
                    fontSize: 11,
                    color: muted,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),

          // Transport Controls strictly scoped to refryt.exe
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              IconButton(
                key: const ValueKey('refryt_shuffle_btn'),
                tooltip: snap.shuffle ? 'Shuffle aktif' : 'Shuffle mati',
                onPressed: () => _control('shuffle'),
                icon: Icon(
                  Icons.shuffle_rounded,
                  size: 20,
                  color: snap.shuffle ? accent : muted,
                ),
              ),
              IconButton(
                key: const ValueKey('refryt_prev_btn'),
                tooltip: 'Previous',
                onPressed: () => _control('prev'),
                icon: const Icon(Icons.skip_previous_rounded, size: 28),
              ),
              FilledButton(
                key: const ValueKey('refryt_play_pause_btn'),
                style: FilledButton.styleFrom(
                  shape: const CircleBorder(),
                  padding: const EdgeInsets.all(13),
                  minimumSize: const Size(48, 48),
                ),
                onPressed: () => _control('play_pause'),
                child: Icon(
                  snap.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                  size: 24,
                ),
              ),
              IconButton(
                key: const ValueKey('refryt_next_btn'),
                tooltip: 'Next',
                onPressed: () => _control('next'),
                icon: const Icon(Icons.skip_next_rounded, size: 28),
              ),
              IconButton(
                key: const ValueKey('refryt_repeat_btn'),
                tooltip: 'Repeat: ${snap.repeat}',
                onPressed: () => _control('repeat'),
                icon: Icon(
                  repeatIcon,
                  size: 20,
                  color: repeatActive ? accent : muted,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),

          // Per-App Volume Slider + Mute specifically for refryt.exe
          Row(
            children: [
              IconButton(
                key: const ValueKey('refryt_mute_btn'),
                tooltip: snap.muted ? 'Unmute Refryt' : 'Mute Refryt',
                visualDensity: VisualDensity.compact,
                onPressed: snap.perAppVolumeAvailable
                    ? () {
                        HapticFeedback.selectionClick();
                        _applyVolume(toggleMute: true);
                      }
                    : null,
                icon: Icon(
                  snap.muted || volVal <= 0
                      ? Icons.volume_off_rounded
                      : (volVal < 50 ? Icons.volume_down_rounded : Icons.volume_up_rounded),
                  size: 19,
                  color: snap.muted ? const Color(0xFFF87171) : (snap.perAppVolumeAvailable ? GlassDialogTokens.textPrimary : muted),
                ),
              ),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 2.6,
                    thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5.5),
                    overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                    activeTrackColor: snap.muted ? muted : accent,
                    inactiveTrackColor: Colors.white.withValues(alpha: 0.12),
                    thumbColor: snap.muted ? muted : accent,
                  ),
                  child: Slider(
                    key: const ValueKey('refryt_volume_slider'),
                    value: volVal,
                    min: 0,
                    max: 100,
                    onChangeStart: snap.perAppVolumeAvailable
                        ? (v) => setState(() {
                              _isDraggingVolume = true;
                              _volumeDraft = v;
                            })
                        : null,
                    onChanged: snap.perAppVolumeAvailable
                        ? (v) {
                            setState(() {
                              _isDraggingVolume = true;
                              _volumeDraft = v;
                            });
                            _volumeDebounce?.cancel();
                            _volumeDebounce = Timer(const Duration(milliseconds: 90), () {
                              _applyVolume(volumePercent: v.round(), mute: false);
                            });
                          }
                        : null,
                    onChangeEnd: snap.perAppVolumeAvailable
                        ? (v) {
                            _volumeDebounce?.cancel();
                            setState(() {
                              _isDraggingVolume = false;
                              _volumeDraft = v;
                            });
                            _applyVolume(volumePercent: v.round(), mute: false);
                          }
                        : null,
                  ),
                ),
              ),
              SizedBox(
                width: 38,
                child: Text(
                  '${volVal.round()}%',
                  key: const ValueKey('refryt_volume_text'),
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: snap.perAppVolumeAvailable ? GlassDialogTokens.textPrimary : muted,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildTabs(Color accent, RefrytSnapshot snap) {
    final qCount = snap.totalQueueCount > 0 ? snap.totalQueueCount : snap.queue.length;
    final lCount = snap.totalLikedCount > 0 ? snap.totalLikedCount : snap.liked.length;
    final rCount = snap.totalRecentCount > 0 ? snap.totalRecentCount : snap.recent.length;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Row(
        children: [
          Expanded(
            child: _SegBtn(
              key: const ValueKey('refryt_tab_queue'),
              label: 'Queue ($qCount)',
              selected: _tab == 0,
              accent: accent,
              onTap: () => setState(() => _tab = 0),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: _SegBtn(
              key: const ValueKey('refryt_tab_liked'),
              label: 'Liked ($lCount)',
              selected: _tab == 1,
              accent: accent,
              onTap: () => setState(() => _tab = 1),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: _SegBtn(
              key: const ValueKey('refryt_tab_recent'),
              label: 'Recent ($rCount)',
              selected: _tab == 2,
              accent: accent,
              onTap: () => setState(() => _tab = 2),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchBar(Color accent) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: TextField(
        key: const ValueKey('refryt_search_field'),
        controller: _searchCtrl,
        onChanged: (v) => setState(() => _searchQuery = v),
        style: const TextStyle(fontSize: 13, color: GlassDialogTokens.textPrimary),
        decoration: InputDecoration(
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          hintText: 'Cari judul atau artis...',
          prefixIcon: const Icon(Icons.search_rounded, size: 18, color: GlassDialogTokens.textMuted),
          suffixIcon: _searchQuery.isNotEmpty
              ? IconButton(
                  tooltip: 'Hapus pencarian',
                  onPressed: () {
                    _searchCtrl.clear();
                    setState(() => _searchQuery = '');
                  },
                  icon: const Icon(Icons.close_rounded, size: 16, color: GlassDialogTokens.textMuted),
                )
              : null,
        ),
      ),
    );
  }

  Widget _buildTrackList(ThemeData theme, Color accent, Color muted, RefrytSnapshot snap) {
    final List<RefrytTrack> source = switch (_tab) {
      1 => snap.liked,
      2 => snap.recent,
      _ => snap.queue,
    };

    final filtered = RefrytSheetContent.filterTracks(source, _searchQuery);
    if (filtered.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            _searchQuery.trim().isNotEmpty
                ? 'Tidak ada lagu yang cocok dengan "$_searchQuery".'
                : switch (_tab) {
                    1 => 'Belum ada lagu di daftar Liked.',
                    2 => 'Belum ada riwayat putar di plays.jsonl.',
                    _ => 'Queue Refryt sedang kosong.',
                  },
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12.5, color: muted),
          ),
        ),
      );
    }

    // Zero BackdropFilter inside scrolling track list for smooth 120fps scrolling.
    return ListView.separated(
      key: ValueKey('refryt_track_list_$_tab'),
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 20),
      itemCount: filtered.length,
      separatorBuilder: (_, __) => const SizedBox(height: 6),
      itemBuilder: (_, i) {
        final entry = filtered[i];
        final t = entry.track;
        final isQueueTab = _tab == 0;
        final isActive = isQueueTab && snap.isRunning && entry.originalIndex == snap.currentIndex;

        final leadingIcon = isQueueTab
            ? (isActive ? Icons.equalizer_rounded : Icons.music_note_rounded)
            : (_tab == 1 ? Icons.favorite_rounded : Icons.history_rounded);

        return Material(
          color: isActive ? accent.withValues(alpha: 0.12) : GlassDialogTokens.cardFill,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(
              color: isActive ? accent.withValues(alpha: 0.65) : GlassDialogTokens.hairline,
              width: isActive ? 1.1 : 0.85,
            ),
          ),
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => isQueueTab ? _jumpQueue(entry.originalIndex) : _playTrack(t),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  Icon(
                    leadingIcon,
                    size: 18,
                    color: (isActive || _tab == 1) ? accent : muted,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          t.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: isActive ? FontWeight.w600 : FontWeight.w500,
                            color: isActive ? accent : GlassDialogTokens.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          t.artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, color: muted),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    t.durationSec > 0 ? RefrytSheetContent.formatDuration(t.durationSec) : '--:--',
                    style: TextStyle(
                      fontSize: 11,
                      color: muted,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _coverImage(String? url, Color accent) {
    if (url != null && url.isNotEmpty) {
      return Image.network(
        url,
        width: 56,
        height: 56,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) => _coverFallback(accent),
      );
    }
    return _coverFallback(accent);
  }

  Widget _coverFallback(Color accent) {
    return Container(
      width: 56,
      height: 56,
      color: accent.withValues(alpha: 0.14),
      alignment: Alignment.center,
      child: Icon(Icons.music_note_rounded, color: accent, size: 24),
    );
  }
}

class _SegBtn extends StatelessWidget {
  final String label;
  final bool selected;
  final Color accent;
  final VoidCallback onTap;

  const _SegBtn({
    super.key,
    required this.label,
    required this.selected,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return TactilePress(
      onTap: onTap,
      pressedScale: 0.97,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
        decoration: BoxDecoration(
          color: selected ? accent.withValues(alpha: 0.16) : GlassDialogTokens.fieldFill,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: selected ? accent.withValues(alpha: 0.72) : GlassDialogTokens.hairline,
            width: 0.9,
          ),
        ),
        alignment: Alignment.center,
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: selected ? accent : GlassDialogTokens.textMuted,
          ),
        ),
      ),
    );
  }
}
