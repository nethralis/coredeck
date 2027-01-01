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

/// Interactive Refryt Companion bottom-sheet content using Warm Charcoal Matte
/// tokens (`GlassDialogTokens`) for 120fps scrolling lists.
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
  final DateTime Function()? clock;

  static const Duration settleCooldown = Duration(milliseconds: 900);
  static const Duration tickerInterval = Duration(milliseconds: 250);
  static const double seekResyncThresholdSec = 1.5;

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
    this.clock,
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

  // Smooth 250ms local progress interpolation + anti-teleport optimistic lock
  // (strictly active ONLY while playing; 0% CPU when idle/paused)
  Timer? _progressTicker;
  Timer? _seekPostSettleTimer;
  double _displayPosSec = 0;
  double _localAnchorPosSec = 0;
  late DateTime _localAnchorAt;
  bool _draggingSeek = false;
  double _seekDraftSec = 0;
  int _lastSeekHapticBucket = -1;
  DateTime? _seekLockedUntil;
  int _seekSeq = 0;
  String _lastTrackKey = '';
  bool _lastIsPlaying = false;

  // Per-app volume slider anti-teleport optimistic lock + monotonic sequence
  bool _draggingVolume = false;
  double _volumeDraft = 50;
  int _lastVolumeHapticBucket = -1;
  bool _mutedDraft = false;
  DateTime? _volumeLockedUntil;
  int _volumeSeq = 0;
  Timer? _volumeDebounce;
  Timer? _volumePostSettleTimer;

  int _loadSeq = 0;
  StreamSubscription<Map<String, dynamic>>? _wsSub;

  DateTime _now() => widget.clock?.call() ?? DateTime.now();

  bool get _isVolumeLocked =>
      _draggingVolume ||
      (_volumeLockedUntil != null && _now().isBefore(_volumeLockedUntil!));

  bool get _isSeekLocked =>
      _draggingSeek ||
      (_seekLockedUntil != null && _now().isBefore(_seekLockedUntil!));

  static String _trackKeyOf(RefrytSnapshot snap) {
    final np = snap.nowPlaying;
    if (np == null) return 'idx:${snap.currentIndex}';
    if (np.videoId.isNotEmpty) return 'vid:${np.videoId}';
    return 'ta:${np.title}|${np.artist}|${snap.currentIndex}';
  }

  double _computeLocalPositionSec(RefrytSnapshot snap, DateTime now) {
    final dur = snap.resolvedDurationSec;
    double pos = _localAnchorPosSec;
    if (snap.isRunning && snap.isPlaying) {
      final elapsed = now.difference(_localAnchorAt).inMilliseconds / 1000.0;
      if (elapsed > 0 && elapsed < 86400) {
        pos += elapsed;
      }
    }
    if (pos < 0) pos = 0;
    return dur > 0 ? pos.clamp(0.0, dur) : pos;
  }

  @override
  void initState() {
    super.initState();
    _localAnchorAt = _now();
    if (widget.initialSnapshot != null) {
      _snapshot = widget.initialSnapshot;
      _loading = false;
      _syncDerivedFromSnapshot(widget.initialSnapshot!, forceInit: true);
    } else {
      _load();
    }

    final stream = widget.wsEvents ?? widget.connectionManager?.wsEvents;
    _wsSub = stream?.listen((event) {
      if (event['type']?.toString() != 'refryt_update' || !mounted) return;
      // Never trigger HTTP refresh mid-drag on Volume or Seek!
      if (_draggingVolume || _draggingSeek) return;
      _load(silent: true);
    });
  }

  @override
  void dispose() {
    _progressTicker?.cancel();
    _seekPostSettleTimer?.cancel();
    _volumeDebounce?.cancel();
    _volumePostSettleTimer?.cancel();
    _wsSub?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _syncDerivedFromSnapshot(RefrytSnapshot snap, {bool forceInit = false}) {
    final now = _now();
    final trackKey = _trackKeyOf(snap);
    final trackChanged = forceInit || trackKey != _lastTrackKey;
    final playStateFlipped = !forceInit && _lastIsPlaying != snap.isPlaying;
    final smtcPos = snap.effectivePositionSec(now);

    if (trackChanged) {
      _lastTrackKey = trackKey;
      if (!_draggingSeek) {
        _seekLockedUntil = null;
        _localAnchorPosSec = smtcPos;
        _localAnchorAt = now;
        _displayPosSec = smtcPos;
      }
    } else if (!_isSeekLocked) {
      final localPos = _computeLocalPositionSec(snap, now);
      final drift = (smtcPos - localPos).abs();
      // Only resync from SMTC snapshot outside settle window when drift > 1.5s
      // (or when playback transitions playing <-> paused).
      if (drift > RefrytSheetContent.seekResyncThresholdSec || playStateFlipped) {
        _localAnchorPosSec = smtcPos;
        _localAnchorAt = now;
        _displayPosSec = smtcPos;
      } else {
        _displayPosSec = localPos;
      }
    }
    _lastIsPlaying = snap.isPlaying;

    if (forceInit || !_isVolumeLocked) {
      _volumeDraft = snap.volumePercent.toDouble().clamp(0.0, 100.0);
      _mutedDraft = snap.muted;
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
    _progressTicker ??= Timer.periodic(RefrytSheetContent.tickerInterval, (_) {
      if (!mounted) return;
      final cur = _snapshot;
      if (cur == null || !cur.isRunning || !cur.isPlaying) {
        _progressTicker?.cancel();
        _progressTicker = null;
        return;
      }
      if (_draggingSeek) return;
      final nextPos = _computeLocalPositionSec(cur, _now());
      if ((nextPos - _displayPosSec).abs() >= 0.05) {
        setState(() {
          _displayPosSec = nextPos;
        });
      }
    });
  }

  Future<void> _load({bool silent = false}) async {
    final fetcher = widget.onFetchSnapshot ?? _apps?.getRefrytSnapshot;
    if (fetcher == null) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    final reqSeq = ++_loadSeq;
    if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final snap = await fetcher();
      if (!mounted || reqSeq != _loadSeq) return;
      setState(() {
        _snapshot = snap;
        _loading = false;
        _error = null;
        _syncDerivedFromSnapshot(snap);
      });
    } catch (e) {
      if (!mounted || reqSeq != _loadSeq) return;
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
      _snack('Failed: $e');
    }
  }

  Future<void> _commitSeek(double targetSec) async {
    HapticFeedback.selectionClick();
    final seq = ++_seekSeq;
    final now = _now();
    _seekPostSettleTimer?.cancel();
    setState(() {
      _draggingSeek = false;
      _seekDraftSec = targetSec;
      _localAnchorPosSec = targetSec;
      _localAnchorAt = now;
      _displayPosSec = targetSec;
      _seekLockedUntil = now.add(RefrytSheetContent.settleCooldown);
    });
    try {
      final handler = widget.onSeek ??
          (_apps != null ? (pos) => _apps!.refrytSeek(positionSec: pos) : null);
      if (handler == null) return;
      final res = await handler(targetSec);
      if (!mounted || seq != _seekSeq) return;
      if (res.positionSec != null) {
        final settledAt = _now();
        setState(() {
          _localAnchorPosSec = res.positionSec!;
          _localAnchorAt = settledAt;
          _displayPosSec = res.positionSec!;
          _seekLockedUntil = settledAt.add(RefrytSheetContent.settleCooldown);
        });
      }
      if (!res.ok && res.message.isNotEmpty) {
        _snack(res.message);
      }
      // Schedule a single post-settle resync strictly AFTER settleCooldown so SMTC never snaps back.
      _seekPostSettleTimer = Timer(
        RefrytSheetContent.settleCooldown + const Duration(milliseconds: 60),
        () {
          if (mounted && seq == _seekSeq && !_draggingSeek) {
            _load(silent: true);
          }
        },
      );
    } catch (e) {
      if (!mounted || seq != _seekSeq) return;
      _snack('Seek failed: $e');
    }
  }

  Future<void> _applyVolume({
    int? volumePercent,
    bool? mute,
    bool toggleMute = false,
    int? seq,
    bool isFinalCommit = true,
  }) async {
    final callSeq = seq ?? ++_volumeSeq;
    if (toggleMute) {
      setState(() {
        _mutedDraft = !_mutedDraft;
        _volumeLockedUntil = _now().add(RefrytSheetContent.settleCooldown);
      });
    } else if (volumePercent != null || mute != null) {
      _volumeLockedUntil = _now().add(RefrytSheetContent.settleCooldown);
    }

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
      if (!mounted || callSeq != _volumeSeq) return;
      if (!res.ok && res.message.isNotEmpty) {
        _snack(res.message);
      } else if (res.ok && isFinalCommit) {
        setState(() {
          if (res.volumePercent != null) {
            _volumeDraft = res.volumePercent!.toDouble().clamp(0.0, 100.0);
          }
          if (res.muted != null) {
            _mutedDraft = res.muted!;
          }
          _volumeLockedUntil = _now().add(RefrytSheetContent.settleCooldown);
        });
      }

      // Zero mid-drag _load calls! Only schedule a single post-settle refresh on final commit.
      if (isFinalCommit) {
        _volumePostSettleTimer?.cancel();
        _volumePostSettleTimer = Timer(
          RefrytSheetContent.settleCooldown + const Duration(milliseconds: 60),
          () {
            if (mounted && callSeq == _volumeSeq && !_draggingVolume) {
              _load(silent: true);
            }
          },
        );
      }
    } catch (e) {
      if (!mounted || callSeq != _volumeSeq) return;
      _snack('Volume update failed: $e');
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
      _snack('Track switch failed: $e');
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
      _snack('Playback failed: $e');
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
      _snack('Failed: $e');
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
                                  'Refryt not detected on PC.',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    color: GlassDialogTokens.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                const Text(
                                  'Install or open Refryt on your PC to view Queue, Liked, and media controls.',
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
            tooltip: 'Close sheet',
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
        : (isPlaying ? const Color(0xFF8FB573) : accent);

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
              foregroundColor: const Color(0xFFD16969),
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
              'Close Refryt',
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
              'Open Refryt',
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
                      'Refryt is not running',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: GlassDialogTokens.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      lastTrack != null
                          ? 'Last played: ${lastTrack.title} · ${lastTrack.artist}'
                          : 'Open Refryt or pick a track below.',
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
    final activePos = _draggingSeek ? _seekDraftSec : _displayPosSec;
    final sliderMax = dur > 0 ? dur : 1.0;
    final sliderVal = activePos.clamp(0.0, sliderMax);
    final volVal = _volumeDraft.clamp(0.0, 100.0);
    final isMuted = _mutedDraft;

    final repeatIcon = snap.repeat == 'one' ? Icons.repeat_one_rounded : Icons.repeat_rounded;
    final repeatActive = snap.repeat == 'one' || snap.repeat == 'all';

    return Container(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      decoration: BoxDecoration(
        color: GlassDialogTokens.cardFill,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: GlassDialogTokens.hairline, width: 0.9),
      ),
      child: Column(
        children: [
          _buildStatusAndLifecycleRow(accent, snap),
          const SizedBox(height: 12),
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
                      now?.title ?? 'No active track',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                        color: GlassDialogTokens.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      now?.artist ?? '-',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, color: muted),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),

          // Live 250ms Interpolated Progress Bar + Anti-Teleport Drag-to-Seek
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: _draggingSeek ? 4.0 : 3.0,
              thumbShape: RoundSliderThumbShape(enabledThumbRadius: _draggingSeek ? 7.0 : 5.5),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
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
                  ? (v) {
                      _seekSeq++;
                      _seekPostSettleTimer?.cancel();
                      _lastSeekHapticBucket = ((v / sliderMax) * 20).floor();
                      HapticFeedback.selectionClick();
                      setState(() {
                        _draggingSeek = true;
                        _seekDraftSec = v;
                        _seekLockedUntil = _now().add(RefrytSheetContent.settleCooldown);
                      });
                    }
                  : null,
              onChanged: dur > 0
                  ? (v) {
                      final bucket = ((v / sliderMax) * 20).floor();
                      if (bucket != _lastSeekHapticBucket) {
                        _lastSeekHapticBucket = bucket;
                        HapticFeedback.selectionClick();
                      }
                      setState(() {
                        _draggingSeek = true;
                        _seekDraftSec = v;
                        _seekLockedUntil = _now().add(RefrytSheetContent.settleCooldown);
                      });
                    }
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
                    color: _draggingSeek ? GlassDialogTokens.textPrimary : muted,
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
          const SizedBox(height: 8),

          // Transport Controls strictly scoped to refryt.exe
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              IconButton(
                key: const ValueKey('refryt_shuffle_btn'),
                tooltip: snap.shuffle ? 'Shuffle on' : 'Shuffle off',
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
              TactilePress(
                key: const ValueKey('refryt_play_pause_btn'),
                onTap: () => _control('play_pause'),
                pressedScale: 0.96,
                haptic: TactileHaptic.none,
                child: Semantics(
                  button: true,
                  label: snap.isPlaying ? 'Pause Refryt' : 'Play Refryt',
                  child: Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: accent,
                      shape: BoxShape.circle,
                    ),
                    alignment: Alignment.center,
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 160),
                      switchInCurve: const Cubic(0.23, 1.0, 0.32, 1.0),
                      switchOutCurve: Curves.easeOut,
                      child: Icon(
                        snap.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                        key: ValueKey<bool>(snap.isPlaying),
                        size: 24,
                        color: Theme.of(context).colorScheme.onPrimary,
                      ),
                    ),
                  ),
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

          // Per-App Volume Slider + Mute specifically for refryt.exe (Anti-Teleport)
          Row(
            children: [
              IconButton(
                key: const ValueKey('refryt_mute_btn'),
                tooltip: isMuted ? 'Unmute Refryt' : 'Mute Refryt',
                visualDensity: VisualDensity.compact,
                onPressed: snap.perAppVolumeAvailable
                    ? () {
                        HapticFeedback.selectionClick();
                        _applyVolume(toggleMute: true, isFinalCommit: true);
                      }
                    : null,
                icon: Icon(
                  isMuted || volVal <= 0
                      ? Icons.volume_off_rounded
                      : (volVal < 50 ? Icons.volume_down_rounded : Icons.volume_up_rounded),
                  size: 19,
                  color: isMuted ? const Color(0xFFD16969) : (snap.perAppVolumeAvailable ? GlassDialogTokens.textPrimary : muted),
                ),
              ),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: _draggingVolume ? 3.6 : 2.6,
                    thumbShape: RoundSliderThumbShape(enabledThumbRadius: _draggingVolume ? 6.8 : 5.5),
                    overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                    activeTrackColor: isMuted ? muted : accent,
                    inactiveTrackColor: Colors.white.withValues(alpha: 0.12),
                    thumbColor: isMuted ? muted : accent,
                  ),
                  child: Slider(
                    key: const ValueKey('refryt_volume_slider'),
                    value: volVal,
                    min: 0,
                    max: 100,
                    onChangeStart: snap.perAppVolumeAvailable
                        ? (v) {
                            _volumeSeq++;
                            _volumeDebounce?.cancel();
                            _volumePostSettleTimer?.cancel();
                            _lastVolumeHapticBucket = v.round() ~/ 5;
                            HapticFeedback.selectionClick();
                            setState(() {
                              _draggingVolume = true;
                              _volumeDraft = v;
                              _volumeLockedUntil = _now().add(RefrytSheetContent.settleCooldown);
                            });
                          }
                        : null,
                    onChanged: snap.perAppVolumeAvailable
                        ? (v) {
                            final bucket = v.round() ~/ 5;
                            if (bucket != _lastVolumeHapticBucket) {
                              _lastVolumeHapticBucket = bucket;
                              HapticFeedback.selectionClick();
                            }
                            final seq = ++_volumeSeq;
                            setState(() {
                              _draggingVolume = true;
                              _volumeDraft = v;
                              _mutedDraft = false;
                              _volumeLockedUntil = _now().add(RefrytSheetContent.settleCooldown);
                            });
                            _volumeDebounce?.cancel();
                            _volumeDebounce = Timer(const Duration(milliseconds: 90), () {
                              _applyVolume(
                                volumePercent: v.round(),
                                mute: false,
                                seq: seq,
                                isFinalCommit: false,
                              );
                            });
                          }
                        : null,
                    onChangeEnd: snap.perAppVolumeAvailable
                        ? (v) {
                            _volumeDebounce?.cancel();
                            final seq = ++_volumeSeq;
                            setState(() {
                              _draggingVolume = false;
                              _volumeDraft = v;
                              _mutedDraft = false;
                              _volumeLockedUntil = _now().add(RefrytSheetContent.settleCooldown);
                            });
                            _applyVolume(
                              volumePercent: v.round(),
                              mute: false,
                              seq: seq,
                              isFinalCommit: true,
                            );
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
                    color: _draggingVolume
                        ? accent
                        : (snap.perAppVolumeAvailable ? GlassDialogTokens.textPrimary : muted),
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
          hintText: 'Search title or artist...',
          prefixIcon: const Icon(Icons.search_rounded, size: 18, color: GlassDialogTokens.textMuted),
          suffixIcon: _searchQuery.isNotEmpty
              ? IconButton(
                  tooltip: 'Clear search',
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
                ? 'No tracks match "$_searchQuery".'
                : switch (_tab) {
                    1 => 'No liked tracks yet.',
                    2 => 'No playback history in plays.jsonl.',
                    _ => 'Refryt queue is empty.',
                  },
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12.5, color: muted),
          ),
        ),
      );
    }

    // Solid matte track list for smooth 120fps scrolling.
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
