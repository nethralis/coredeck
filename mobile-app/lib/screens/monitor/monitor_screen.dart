import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/connection_manager.dart';
import '../../core/monitor_service.dart';
import '../../core/native_media_bridge.dart';
import '../../theme/coredeck_theme.dart';
import '../../widgets/glass_dialog.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/status_badge.dart';
import '../../widgets/tactile_press.dart';
import '../../widgets/usage_monitor_widgets.dart';

class MonitorScreen extends StatefulWidget {
  final ConnectionManager connectionManager;
  final bool isVisible;

  const MonitorScreen({
    super.key,
    required this.connectionManager,
    required this.isVisible,
  });

  @override
  State<MonitorScreen> createState() => _MonitorScreenState();
}

class _MonitorScreenState extends State<MonitorScreen> with WidgetsBindingObserver {
  late final MonitorService _service;
  StreamSubscription<Map<String, dynamic>>? _wsSub;
  Timer? _leaseRenewTimer;

  TelemetrySnapshot? _snapshot;
  MonitorRuntimeStatus? _runtimeStatus;
  bool _includeGpu = false; // Default mati agar kartu grafis gaming tetap hemat daya
  String? _alertBanner;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _service = MonitorService(widget.connectionManager);
    widget.connectionManager.addListener(_syncSubscriptionState);
    _wsSub = widget.connectionManager.wsEvents.listen(_onWsEvent);
    _syncSubscriptionState();
  }

  @override
  void didUpdateWidget(covariant MonitorScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isVisible != widget.isVisible) {
      _syncSubscriptionState();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _stopSubscription();
    } else {
      _syncSubscriptionState();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopSubscription();
    _wsSub?.cancel();
    widget.connectionManager.removeListener(_syncSubscriptionState);
    super.dispose();
  }

  void _syncSubscriptionState() {
    final shouldBeActive = widget.isVisible && widget.connectionManager.status.isOnline;
    if (shouldBeActive) {
      _startSubscription();
    } else {
      _stopSubscription();
    }
  }

  void _startSubscription() {
    _service.sendWsSubscription(active: true, includeGpu: _includeGpu);
    _service.setLease(active: true, includeGpu: _includeGpu).then((st) {
      if (mounted) setState(() => _runtimeStatus = st);
    }).catchError((_) {});
    _service.getSnapshot(includeGpu: _includeGpu).then((snap) {
      if (mounted) setState(() => _snapshot = snap);
    }).catchError((_) {});

    _leaseRenewTimer?.cancel();
    _leaseRenewTimer = Timer.periodic(const Duration(seconds: 7), (_) {
      if (widget.isVisible && widget.connectionManager.status.isOnline) {
        _service.sendWsSubscription(active: true, includeGpu: _includeGpu);
      }
    });
  }

  void _stopSubscription() {
    _leaseRenewTimer?.cancel();
    _leaseRenewTimer = null;
    if (widget.connectionManager.status.isOnline) {
      _service.sendWsSubscription(active: false, includeGpu: false);
    }
  }

  void _onWsEvent(Map<String, dynamic> event) {
    final type = event['type']?.toString();
    if (type == 'monitor_snapshot' && event['data'] is Map<String, dynamic>) {
      final snap = TelemetrySnapshot.fromJson(event['data'] as Map<String, dynamic>);
      if (mounted) setState(() => _snapshot = snap);
    } else if (type == 'watcher_finished') {
      final proc = event['processName']?.toString() ?? 'App';
      final slept = event['autoSleepTriggered'] == true;
      if (mounted) {
        setState(() {
          _alertBanner = slept
              ? 'Finished: "$proc" completed. Putting PC to sleep.'
              : 'Finished: "$proc" completed.';
        });
        _refreshRuntimeStatus();
      }
    } else if (type == 'overheat_alert') {
      final temp = event['cpuTempC'];
      final threshold = event['thresholdC'];
      if (mounted) {
        setState(() {
          _alertBanner = 'Thermal Warning: CPU temperature reached $temp°C (limit $threshold°C).';
        });
      }
    }
  }

  Future<void> _refreshRuntimeStatus() async {
    try {
      final st = await _service.getStatus();
      if (mounted) setState(() => _runtimeStatus = st);
    } catch (_) {}
  }

  Future<void> _toggleGpuPolling(bool next) async {
    setState(() => _includeGpu = next);
    if (widget.isVisible && widget.connectionManager.status.isOnline) {
      _service.sendWsSubscription(active: true, includeGpu: next);
      await _service.setLease(active: true, includeGpu: next).then((st) {
        if (mounted) setState(() => _runtimeStatus = st);
      }).catchError((_) {});
      _service.getSnapshot(includeGpu: next).then((snap) {
        if (mounted) setState(() => _snapshot = snap);
      }).catchError((_) {});
    }
  }

  Future<void> _openLandscapeDashboard() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => _LandscapeDashboardScreen(
          connectionManager: widget.connectionManager,
          initialSnapshot: _snapshot,
          includeGpu: _includeGpu,
        ),
      ),
    );
  }

  Future<void> _openWatcherPicker() async {
    try {
      final procs = await _service.listProcesses();
      if (!mounted) return;
      bool autoSleep = _runtimeStatus?.watcherAutoSleep ?? false;

      final selected = await showGlassBottomSheet<WatchableProcess>(
        context: context,
        heightFactor: 0.78,
        showDragHandle: true,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setSheetState) => Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Select App to Watch',
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                      ),
                    ),
                    IconButton(
                      onPressed: () => Navigator.of(ctx).pop(),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
              ),
              SwitchListTile(
                dense: true,
                title: const Text(
                  'Sleep PC automatically when finished',
                  style: TextStyle(fontSize: 13),
                ),
                value: autoSleep,
                onChanged: (v) {
                  HapticFeedback.selectionClick();
                  setSheetState(() => autoSleep = v);
                },
              ),
              Divider(height: 1, color: Theme.of(ctx).dividerColor),
              Expanded(
                child: ListView.separated(
                  padding: const EdgeInsets.all(12),
                  itemCount: procs.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 6),
                  itemBuilder: (_, i) {
                    final p = procs[i];
                    return Card(
                      child: ListTile(
                        dense: true,
                        title: Text(
                          p.processName,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text('ID ${p.pid} · ${p.memoryMb.toStringAsFixed(0)} MB RAM'),
                        trailing: const Icon(Icons.visibility_outlined, size: 18),
                        onTap: () => Navigator.of(ctx).pop(p),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      );

      if (selected != null) {
        unawaited(NativeMediaBridge.requestNotificationPermission());
        final st = await _service.configureWatcher(
          enabled: true,
          pid: selected.pid,
          processName: selected.processName,
          autoSleep: autoSleep,
        );
        if (mounted) setState(() => _runtimeStatus = st);
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to load app list: $e')),
      );
    }
  }

  Future<void> _stopWatcher() async {
    try {
      final st = await _service.configureWatcher(enabled: false);
      if (mounted) setState(() => _runtimeStatus = st);
    } catch (_) {}
  }

  Future<void> _toggleOverheat(bool enabled, int thresholdC) async {
    try {
      final st = await _service.configureOverheat(enabled: enabled, thresholdC: thresholdC);
      if (mounted) setState(() => _runtimeStatus = st);
    } catch (_) {}
  }

  static Color _cpuColor(TelemetrySnapshot? snap) {
    final temp = snap?.cpuTempC ?? 0;
    if (temp >= 85) return QoveSemanticColors.danger;
    if (temp >= 72) return QoveSemanticColors.moderate;
    return QoveSemanticColors.info;
  }

  static Color _gpuColor(TelemetrySnapshot? snap) {
    if (snap == null || !snap.gpuPolled) return QoveSemanticColors.muted;
    final temp = snap.gpuTempC ?? 0;
    if (temp >= 85) return QoveSemanticColors.danger;
    return QoveSemanticColors.moderate;
  }

  static Color _ramColor(TelemetrySnapshot? snap) {
    final pct = snap?.ramUsedPercent ?? 0;
    if (pct >= 88) return QoveSemanticColors.danger;
    if (pct >= 72) return QoveSemanticColors.moderate;
    return QoveSemanticColors.good;
  }

  static Color _batColor(TelemetrySnapshot? snap) {
    final pct = snap?.batteryPercent ?? 100;
    if (pct <= 20) return QoveSemanticColors.danger;
    if (pct <= 40) return QoveSemanticColors.moderate;
    return QoveSemanticColors.good;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final muted = theme.colorScheme.secondary;
    final online = widget.connectionManager.status.isOnline;
    final snap = _snapshot;
    final st = _runtimeStatus;
    final topPad = MediaQuery.paddingOf(context).top;

    final cpuPct = snap != null ? (snap.cpuLoadPercent / 100.0).clamp(0.0, 1.0) : 0.0;
    final gpuActive = snap != null && snap.gpuPolled && snap.gpuLoadPercent != null;
    final gpuPct = gpuActive ? (snap.gpuLoadPercent! / 100.0).clamp(0.0, 1.0) : 0.0;
    final ramPct = snap != null ? (snap.ramUsedPercent / 100.0).clamp(0.0, 1.0) : 0.0;
    final batPct = snap != null ? (snap.batteryPercent / 100.0).clamp(0.0, 1.0) : 0.0;

    return ListView(
      padding: EdgeInsets.fromLTRB(16, topPad + 12, 16, 124),
      children: [
        if (_alertBanner != null) ...[
          GlassSurface(
            highlightColor: QoveSemanticColors.moderate,
            borderRadius: BorderRadius.circular(18),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                const Icon(
                  Icons.notifications_active_rounded,
                  size: 18,
                  color: QoveSemanticColors.moderate,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _alertBanner!,
                    style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close_rounded, size: 18),
                  onPressed: () => setState(() => _alertBanner = null),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],

        // Top Control Card: Gaming GPU Power-Save Toggle + Landscape Mode
        GlassSurface(
          borderRadius: BorderRadius.circular(20),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Monitor Dedicated GPU (GTX)',
                          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _includeGpu
                              ? 'Active while viewing this tab; sleeps when you switch away'
                              : 'Dedicated GPU (GTX) stays asleep in power-save mode',
                          style: TextStyle(fontSize: 11.5, color: muted),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Switch(
                    value: _includeGpu,
                    onChanged: online
                        ? (v) {
                            HapticFeedback.selectionClick();
                            _toggleGpuPolling(v);
                          }
                        : null,
                  ),
                ],
              ),
              const SizedBox(height: 10),
              TactilePress(
                enabled: online,
                onTap: _openLandscapeDashboard,
                pressedScale: 0.97,
                haptic: TactileHaptic.selection,
                child: SizedBox(
                  width: double.infinity,
                  child: IgnorePointer(
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: online ? accent : muted,
                        backgroundColor: online
                            ? QoveSemanticColors.moderateBg
                            : Colors.transparent,
                        side: BorderSide(
                          color: online
                              ? accent.withValues(alpha: 0.36)
                              : theme.dividerColor.withValues(alpha: 0.72),
                          width: 0.9,
                        ),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11)),
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      ),
                      onPressed: online ? () {} : null,
                      icon: const Icon(Icons.screen_rotation_rounded, size: 17),
                      label: const Text(
                        'Landscape Dashboard',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // 2x2 Usage Monitor Stat Metric Grid (0% idle CPU, locked 120 FPS)
        GridView.count(
          padding: EdgeInsets.zero,
          crossAxisCount: 2,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          mainAxisSpacing: 10,
          crossAxisSpacing: 10,
          childAspectRatio: 1.32,
          children: [
            UsageStatMetricCard(
              label: 'Processor (CPU)',
              valueText: snap != null ? snap.cpuLoadPercent.toStringAsFixed(0) : '--',
              unitText: snap != null ? '%' : '',
              secondaryValue: snap?.cpuTempC != null
                  ? '${snap!.cpuTempC!.toStringAsFixed(0)}°C'
                  : 'Temp unavailable',
              progress: cpuPct,
              semanticColor: _cpuColor(snap),
              barColor: QoveSemanticColors.moderate,
            ),
            UsageStatMetricCard(
              label: 'Graphics (GPU)',
              valueText: gpuActive
                  ? snap.gpuLoadPercent!.toStringAsFixed(0)
                  : (_includeGpu ? '--' : 'Idle'),
              unitText: gpuActive ? '%' : '',
              secondaryValue: (snap != null && snap.gpuPolled)
                  ? '${snap.gpuTempC?.toStringAsFixed(0) ?? "--"}°C · ${snap.vramUsedMb?.toStringAsFixed(0) ?? "--"} MB'
                  : 'Power-save active',
              progress: gpuPct,
              semanticColor: _gpuColor(snap),
              barColor: QoveSemanticColors.moderate,
            ),
            UsageStatMetricCard(
              label: 'Memory (RAM)',
              valueText: snap != null ? snap.ramUsedPercent.toStringAsFixed(0) : '--',
              unitText: snap != null ? '%' : '',
              secondaryValue: snap != null
                  ? '${snap.ramUsedGb.toStringAsFixed(1)} / ${snap.ramTotalGb.toStringAsFixed(1)} GB'
                  : '-- GB',
              progress: ramPct,
              semanticColor: _ramColor(snap),
              barColor: QoveSemanticColors.moderate,
            ),
            UsageStatMetricCard(
              label: 'Battery',
              valueText: snap != null ? '${snap.batteryPercent}' : '--',
              unitText: snap != null ? '%' : '',
              secondaryValue: snap == null
                  ? '--'
                  : (snap.isCharging
                      ? 'Charging'
                      : (snap.isAcPlugged ? 'Plugged in' : 'On battery')),
              progress: batPct,
              semanticColor: _batColor(snap),
              barColor: QoveSemanticColors.moderate,
            ),
          ],
        ),

        const SizedBox(height: 12),

        // Segmented Multi-Metric Resource Breakdown + 2-Column Legend
        SegmentedResourceBreakdownCard(
          title: 'Resource Breakdown',
          trailingSummary: snap != null
              ? '${snap.ramUsedGb.toStringAsFixed(1)} GB RAM'
              : 'Waiting for data',
          entries: [
            UsageSegmentEntry(
              label: 'CPU Load',
              valueText: snap != null ? '${snap.cpuLoadPercent.toStringAsFixed(0)}%' : '--',
              weight: snap != null ? snap.cpuLoadPercent.clamp(6.0, 100.0) : 25.0,
              color: QoveSemanticColors.info,
            ),
            UsageSegmentEntry(
              label: 'RAM Used',
              valueText: snap != null ? '${snap.ramUsedPercent.toStringAsFixed(0)}%' : '--',
              weight: snap != null ? snap.ramUsedPercent.clamp(6.0, 100.0) : 25.0,
              color: QoveSemanticColors.good,
            ),
            UsageSegmentEntry(
              label: 'GPU Load',
              valueText: gpuActive ? '${snap.gpuLoadPercent!.toStringAsFixed(0)}%' : 'Idle',
              weight: gpuActive ? snap.gpuLoadPercent!.clamp(6.0, 100.0) : 10.0,
              color: QoveSemanticColors.moderate,
            ),
            UsageSegmentEntry(
              label: 'Battery',
              valueText: snap != null ? '${snap.batteryPercent}%' : '--',
              weight: snap != null ? snap.batteryPercent.toDouble().clamp(6.0, 100.0) : 25.0,
              color: _batColor(snap),
            ),
          ],
        ),

        const SizedBox(height: 20),
        // Process / Download Watcher
        Text(
          'Process & Download Watcher',
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            letterSpacing: -0.1,
            color: muted,
          ),
        ),
        const SizedBox(height: 8),
        GlassSurface(
          borderRadius: BorderRadius.circular(20),
          padding: const EdgeInsets.all(14),
          child: st?.watcherEnabled == true
              ? Row(
                  children: [
                    Icon(Icons.visibility_rounded, color: accent),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Watching: ${st!.watcherProcessName}',
                            style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                          ),
                          Text(
                            st.watcherAutoSleep
                                ? 'Notify and auto-sleep when finished'
                                : 'Send phone notification when finished',
                            style: TextStyle(fontSize: 12, color: muted),
                          ),
                        ],
                      ),
                    ),
                    TextButton(onPressed: _stopWatcher, child: const Text('Stop')),
                  ],
                )
              : Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Watch a download, render, or heavy task and notify your phone (optionally sleep PC).',
                        style: TextStyle(fontSize: 12.5, color: muted),
                      ),
                    ),
                    const SizedBox(width: 10),
                    OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: online ? accent : muted,
                        backgroundColor: online
                            ? QoveSemanticColors.moderateBg
                            : Colors.transparent,
                        side: BorderSide(
                          color: online ? accent.withValues(alpha: 0.45) : theme.dividerColor,
                        ),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: online ? _openWatcherPicker : null,
                      child: const Text(
                        'Select',
                        style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                      ),
                    ),
                  ],
                ),
        ),

        const SizedBox(height: 16),
        // Overheat Alert
        Text(
          'THERMAL ALERT',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.7,
            color: muted,
          ),
        ),
        const SizedBox(height: 8),
        GlassSurface(
          borderRadius: BorderRadius.circular(20),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'CPU Overheat Warning',
                          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'Limit: ${st?.overheatThresholdC ?? 90}°C · battery saver stays active',
                          style: TextStyle(fontSize: 11.5, color: muted),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Switch(
                    value: st?.overheatEnabled ?? false,
                    onChanged: online
                        ? (v) {
                            HapticFeedback.selectionClick();
                            _toggleOverheat(v, st?.overheatThresholdC ?? 90);
                          }
                        : null,
                  ),
                ],
              ),
              if (st?.overheatEnabled == true)
                Slider(
                  value: (st?.overheatThresholdC ?? 90).toDouble(),
                  min: 75,
                  max: 98,
                  divisions: 23,
                  label: '${st?.overheatThresholdC ?? 90}°C',
                  onChangeStart: (_) => HapticFeedback.selectionClick(),
                  onChanged: (v) {
                    final nextC = v.round();
                    if (nextC != (st?.overheatThresholdC ?? 90)) {
                      HapticFeedback.selectionClick();
                    }
                    _toggleOverheat(true, nextC);
                  },
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _LandscapeDashboardScreen extends StatefulWidget {
  final ConnectionManager connectionManager;
  final TelemetrySnapshot? initialSnapshot;
  final bool includeGpu;

  const _LandscapeDashboardScreen({
    required this.connectionManager,
    required this.initialSnapshot,
    required this.includeGpu,
  });

  @override
  State<_LandscapeDashboardScreen> createState() => _LandscapeDashboardScreenState();
}

class _LandscapeDashboardScreenState extends State<_LandscapeDashboardScreen> {
  TelemetrySnapshot? _snap;
  StreamSubscription<Map<String, dynamic>>? _sub;

  @override
  void initState() {
    super.initState();
    _snap = widget.initialSnapshot;
    NativeMediaBridge.setScreenOrientation('sensor_landscape');
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _sub = widget.connectionManager.wsEvents.listen((event) {
      if (event['type'] == 'monitor_snapshot' && event['data'] is Map<String, dynamic>) {
        if (mounted) {
          setState(() => _snap = TelemetrySnapshot.fromJson(event['data'] as Map<String, dynamic>));
        }
      }
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    NativeMediaBridge.setScreenOrientation('portrait');
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final snap = _snap;
    final gpuActive = snap != null && snap.gpuPolled && snap.gpuLoadPercent != null;

    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            children: [
              Row(
                children: [
                  Text(
                    'Qove · ${widget.connectionManager.status.hostName ?? "PC"}',
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(width: 10),
                  StatusBadge(
                    status: widget.connectionManager.status,
                    isConnecting: widget.connectionManager.isConnecting,
                  ),
                  const Spacer(),
                  TextButton.icon(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_fullscreen_rounded, size: 18),
                    label: const Text('Exit Landscape'),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Expanded(
                child: Row(
                  children: [
                    Expanded(
                      child: UsageStatMetricCard(
                        label: 'Processor',
                        valueText: snap != null ? snap.cpuLoadPercent.toStringAsFixed(0) : '--',
                        unitText: snap != null ? '%' : '',
                        secondaryValue: snap?.cpuTempC != null
                            ? '${snap!.cpuTempC!.toStringAsFixed(0)}°C'
                            : 'Temp unavailable',
                        progress: snap != null ? (snap.cpuLoadPercent / 100.0).clamp(0.0, 1.0) : 0.0,
                        semanticColor: _MonitorScreenState._cpuColor(snap),
                        barColor: QoveSemanticColors.moderate,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: UsageStatMetricCard(
                        label: 'Graphics',
                        valueText: gpuActive
                            ? snap.gpuLoadPercent!.toStringAsFixed(0)
                            : (widget.includeGpu ? '--' : 'Idle'),
                        unitText: gpuActive ? '%' : '',
                        secondaryValue: (snap != null && snap.gpuPolled)
                            ? '${snap.gpuTempC?.toStringAsFixed(0) ?? "--"}°C · ${snap.vramUsedMb?.toStringAsFixed(0) ?? "--"} MB'
                            : 'Power-save mode',
                        progress: gpuActive ? (snap.gpuLoadPercent! / 100.0).clamp(0.0, 1.0) : 0.0,
                        semanticColor: _MonitorScreenState._gpuColor(snap),
                        barColor: QoveSemanticColors.moderate,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: UsageStatMetricCard(
                        label: 'Memory',
                        valueText: snap != null ? snap.ramUsedPercent.toStringAsFixed(0) : '--',
                        unitText: snap != null ? '%' : '',
                        secondaryValue: snap != null
                            ? '${snap.ramUsedGb.toStringAsFixed(1)} / ${snap.ramTotalGb.toStringAsFixed(1)} GB'
                            : '-- GB',
                        progress: snap != null ? (snap.ramUsedPercent / 100.0).clamp(0.0, 1.0) : 0.0,
                        semanticColor: _MonitorScreenState._ramColor(snap),
                        barColor: QoveSemanticColors.moderate,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: UsageStatMetricCard(
                        label: 'Battery',
                        valueText: snap != null ? '${snap.batteryPercent}' : '--',
                        unitText: snap != null ? '%' : '',
                        secondaryValue: snap == null
                            ? '--'
                            : (snap.isCharging
                                ? 'Charging'
                                : (snap.isAcPlugged ? 'Plugged in' : 'On battery')),
                        progress: snap != null ? (snap.batteryPercent / 100.0).clamp(0.0, 1.0) : 0.0,
                        semanticColor: _MonitorScreenState._batColor(snap),
                        barColor: QoveSemanticColors.moderate,
                      ),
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
