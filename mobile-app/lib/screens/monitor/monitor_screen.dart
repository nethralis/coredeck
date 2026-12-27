import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/connection_manager.dart';
import '../../core/monitor_service.dart';
import '../../core/native_media_bridge.dart';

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
  bool _includeGpu = false; // Default OFF so GTX 1650 Ti stays in D3cold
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
    // Fetch an immediate HTTP snapshot so telemetry populates instantly without waiting for the first WS tick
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
      final proc = event['processName']?.toString() ?? 'Process';
      final slept = event['autoSleepTriggered'] == true;
      if (mounted) {
        setState(() {
          _alertBanner = slept
              ? 'Watcher: "$proc" selesai — Auto-Sleep S3 diaktifkan.'
              : 'Watcher: "$proc" sudah selesai.';
        });
        _refreshRuntimeStatus();
      }
    } else if (type == 'overheat_alert') {
      final temp = event['cpuTempC'];
      final threshold = event['thresholdC'];
      if (mounted) {
        setState(() {
          _alertBanner = 'Overheat Alert: CPU mencapai $temp°C (batas $threshold°C)!';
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

      final selected = await showModalBottomSheet<WatchableProcess>(
        context: context,
        isScrollControlled: true,
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
        ),
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setSheetState) => FractionallySizedBox(
            heightFactor: 0.78,
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'Pilih Proses untuk Dipantau',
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
                  title: const Text('Auto-Sleep (S3) saat proses selesai', style: TextStyle(fontSize: 13)),
                  value: autoSleep,
                  onChanged: (v) => setSheetState(() => autoSleep = v),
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
                          title: Text(p.processName, style: const TextStyle(fontWeight: FontWeight.w600)),
                          subtitle: Text('PID ${p.pid} · ${p.memoryMb.toStringAsFixed(0)} MB RAM'),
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
        ),
      );

      if (selected != null) {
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
        SnackBar(content: Text('Gagal memuat daftar proses: $e')),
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

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final online = widget.connectionManager.status.isOnline;
    final snap = _snapshot;
    final st = _runtimeStatus;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        if (_alertBanner != null) ...[
          Card(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: const BorderSide(color: Color(0xFFF59E0B), width: 1.3),
            ),
            child: ListTile(
              dense: true,
              leading: const Icon(Icons.notifications_active_rounded, color: Color(0xFFF59E0B)),
              title: Text(_alertBanner!, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
              trailing: IconButton(
                icon: const Icon(Icons.close_rounded, size: 18),
                onPressed: () => setState(() => _alertBanner = null),
              ),
            ),
          ),
          const SizedBox(height: 12),
        ],

        // Top Control Bar: dGPU Safe Toggle + Landscape Mode
        Card(
          child: Padding(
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
                            'Pantau dGPU (GTX 1650 Ti)',
                            style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                          ),
                          Text(
                            _includeGpu
                                ? 'Aktif saat tab dibuka (otomatis close saat keluar)'
                                : 'OFF (dGPU tetap tidur D3cold)',
                            style: TextStyle(fontSize: 11.5, color: theme.colorScheme.secondary),
                          ),
                        ],
                      ),
                    ),
                    Transform.scale(
                      scale: 0.86,
                      alignment: Alignment.centerRight,
                      child: Switch(
                        value: _includeGpu,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        activeThumbColor: accent,
                        activeTrackColor: accent.withValues(alpha: 0.28),
                        inactiveThumbColor: theme.colorScheme.secondary,
                        inactiveTrackColor: theme.scaffoldBackgroundColor,
                        trackOutlineColor: WidgetStateProperty.resolveWith((states) {
                          if (states.contains(WidgetState.selected)) {
                            return accent.withValues(alpha: 0.6);
                          }
                          return theme.dividerColor;
                        }),
                        onChanged: online ? _toggleGpuPolling : null,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: online ? accent : theme.colorScheme.secondary,
                      backgroundColor: online ? accent.withValues(alpha: 0.08) : Colors.transparent,
                      side: BorderSide(
                        color: online ? accent.withValues(alpha: 0.4) : theme.dividerColor,
                      ),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    ),
                    onPressed: online ? _openLandscapeDashboard : null,
                    icon: const Icon(Icons.screen_rotation_rounded, size: 17),
                    label: const Text(
                      'Landscape Dashboard',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 14),

        // Telemetry 2x2 Grid
        GridView.count(
          crossAxisCount: 2,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          mainAxisSpacing: 10,
          crossAxisSpacing: 10,
          childAspectRatio: 1.45,
          children: [
            _MetricCard(
              label: 'CPU',
              primaryValue: snap != null ? '${snap.cpuLoadPercent.toStringAsFixed(0)}%' : '--',
              secondaryValue: snap?.cpuTempC != null ? '${snap!.cpuTempC!.toStringAsFixed(0)}°C' : 'Temp N/A',
              accent: accent,
              icon: Icons.memory_rounded,
            ),
            _MetricCard(
              label: 'GPU',
              primaryValue: (snap != null && snap.gpuPolled && snap.gpuLoadPercent != null)
                  ? '${snap.gpuLoadPercent!.toStringAsFixed(0)}%'
                  : (_includeGpu ? '--' : 'D3cold'),
              secondaryValue: (snap != null && snap.gpuPolled)
                  ? '${snap.gpuTempC?.toStringAsFixed(0) ?? "--"}°C · ${snap.vramUsedMb?.toStringAsFixed(0) ?? "--"} MB'
                  : 'Sleep Safe',
              accent: accent,
              icon: Icons.developer_board_rounded,
            ),
            _MetricCard(
              label: 'RAM',
              primaryValue: snap != null ? '${snap.ramUsedPercent.toStringAsFixed(0)}%' : '--',
              secondaryValue: snap != null
                  ? '${snap.ramUsedGb.toStringAsFixed(1)} / ${snap.ramTotalGb.toStringAsFixed(1)} GB'
                  : '-- GB',
              accent: accent,
              icon: Icons.storage_rounded,
            ),
            _MetricCard(
              label: 'BATERAI',
              primaryValue: snap != null ? '${snap.batteryPercent}%' : '--',
              secondaryValue: snap == null
                  ? '--'
                  : (snap.isCharging
                      ? 'Charging (AC)'
                      : (snap.isAcPlugged ? 'Plugged (AC)' : 'On Battery')),
              accent: accent,
              icon: snap?.isAcPlugged == true ? Icons.battery_charging_full_rounded : Icons.battery_std_rounded,
            ),
          ],
        ),

        const SizedBox(height: 18),
        // Process / Download Watcher
        Text(
          'PROCESS / DOWNLOAD WATCHER',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.7,
            color: theme.colorScheme.secondary,
          ),
        ),
        const SizedBox(height: 8),
        Card(
          child: Padding(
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
                              'Memantau: ${st!.watcherProcessName}',
                              style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                            ),
                            Text(
                              st.watcherAutoSleep ? 'Notif + Auto-Sleep S3 saat selesai' : 'Kirim notif saat selesai',
                              style: TextStyle(fontSize: 12, color: theme.colorScheme.secondary),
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
                          'Pantau proses render, build, atau download berat lalu beri notif (+ opsional auto-sleep).',
                          style: TextStyle(fontSize: 12.5, color: theme.colorScheme.secondary),
                        ),
                      ),
                      const SizedBox(width: 10),
                      OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: online ? accent : theme.colorScheme.secondary,
                          backgroundColor: online
                              ? accent.withValues(alpha: 0.14)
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
                          'Pilih',
                          style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                        ),
                      ),
                    ],
                  ),
          ),
        ),

        const SizedBox(height: 16),
        // Overheat Alert
        Text(
          'OVERHEAT ALERT (BACKGROUND OPSIONAL)',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.7,
            color: theme.colorScheme.secondary,
          ),
        ),
        const SizedBox(height: 8),
        Card(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: Column(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('Peringatan Suhu CPU', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                          Text(
                            'Batas: ${st?.overheatThresholdC ?? 90}°C (tanpa bangunkan dGPU)',
                            style: TextStyle(fontSize: 11.5, color: theme.colorScheme.secondary),
                          ),
                        ],
                      ),
                    ),
                    Transform.scale(
                      scale: 0.86,
                      alignment: Alignment.centerRight,
                      child: Switch(
                        value: st?.overheatEnabled ?? false,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        activeThumbColor: accent,
                        activeTrackColor: accent.withValues(alpha: 0.28),
                        inactiveThumbColor: theme.colorScheme.secondary,
                        inactiveTrackColor: theme.scaffoldBackgroundColor,
                        trackOutlineColor: WidgetStateProperty.resolveWith((states) {
                          if (states.contains(WidgetState.selected)) {
                            return accent.withValues(alpha: 0.6);
                          }
                          return theme.dividerColor;
                        }),
                        onChanged: online ? (v) => _toggleOverheat(v, st?.overheatThresholdC ?? 90) : null,
                      ),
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
                    onChanged: (v) => _toggleOverheat(true, v.round()),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _MetricCard extends StatelessWidget {
  final String label;
  final String primaryValue;
  final String secondaryValue;
  final Color accent;
  final IconData icon;

  const _MetricCard({
    required this.label,
    required this.primaryValue,
    required this.secondaryValue,
    required this.accent,
    required this.icon,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Row(
              children: [
                Icon(icon, size: 16, color: accent),
                const SizedBox(width: 6),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.6,
                    color: theme.colorScheme.secondary,
                  ),
                ),
              ],
            ),
            Text(
              primaryValue,
              style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w700, letterSpacing: -0.5),
            ),
            Text(
              secondaryValue,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, color: theme.colorScheme.secondary),
            ),
          ],
        ),
      ),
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
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final snap = _snap;

    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            children: [
              Row(
                children: [
                  Text(
                    'CoreDeck · ${widget.connectionManager.status.hostName ?? "PC"}',
                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                  ),
                  const Spacer(),
                  TextButton.icon(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_fullscreen_rounded, size: 18),
                    label: const Text('Keluar Landscape'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Expanded(
                child: Row(
                  children: [
                    Expanded(
                      child: _MetricCard(
                        label: 'CPU',
                        primaryValue: snap != null ? '${snap.cpuLoadPercent.toStringAsFixed(0)}%' : '--',
                        secondaryValue: snap?.cpuTempC != null ? '${snap!.cpuTempC!.toStringAsFixed(0)}°C' : 'Temp N/A',
                        accent: accent,
                        icon: Icons.memory_rounded,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: _MetricCard(
                        label: 'GPU',
                        primaryValue: (snap != null && snap.gpuPolled && snap.gpuLoadPercent != null)
                            ? '${snap.gpuLoadPercent!.toStringAsFixed(0)}%'
                            : (widget.includeGpu ? '--' : 'D3cold'),
                        secondaryValue: (snap != null && snap.gpuPolled)
                            ? '${snap.gpuTempC?.toStringAsFixed(0) ?? "--"}°C · ${snap.vramUsedMb?.toStringAsFixed(0) ?? "--"} MB'
                            : 'Sleep Safe',
                        accent: accent,
                        icon: Icons.developer_board_rounded,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: _MetricCard(
                        label: 'RAM',
                        primaryValue: snap != null ? '${snap.ramUsedPercent.toStringAsFixed(0)}%' : '--',
                        secondaryValue: snap != null
                            ? '${snap.ramUsedGb.toStringAsFixed(1)} / ${snap.ramTotalGb.toStringAsFixed(1)} GB'
                            : '-- GB',
                        accent: accent,
                        icon: Icons.storage_rounded,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: _MetricCard(
                        label: 'BATTERY',
                        primaryValue: snap != null ? '${snap.batteryPercent}%' : '--',
                        secondaryValue: snap?.isAcPlugged == true ? 'AC Plugged' : 'Battery',
                        accent: accent,
                        icon: Icons.battery_charging_full_rounded,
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
