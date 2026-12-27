import '../models/deck_models.dart';
import 'api_client.dart';
import 'connection_manager.dart';

class TelemetrySnapshot {
  final double cpuLoadPercent;
  final double? cpuTempC;
  final bool gpuPolled;
  final String? gpuName;
  final double? gpuLoadPercent;
  final double? gpuTempC;
  final double? vramUsedMb;
  final double? vramTotalMb;
  final double ramUsedGb;
  final double ramTotalGb;
  final double ramUsedPercent;
  final int batteryPercent;
  final bool isAcPlugged;
  final bool isCharging;

  const TelemetrySnapshot({
    required this.cpuLoadPercent,
    this.cpuTempC,
    required this.gpuPolled,
    this.gpuName,
    this.gpuLoadPercent,
    this.gpuTempC,
    this.vramUsedMb,
    this.vramTotalMb,
    required this.ramUsedGb,
    required this.ramTotalGb,
    required this.ramUsedPercent,
    required this.batteryPercent,
    required this.isAcPlugged,
    required this.isCharging,
  });

  static double? _toDouble(dynamic v) {
    if (v == null) return null;
    if (v is num) return v.toDouble();
    return double.tryParse(v.toString());
  }

  factory TelemetrySnapshot.fromJson(Map<String, dynamic> json) {
    dynamic pick(String camel, String pascal) => json.containsKey(camel) ? json[camel] : json[pascal];
    final battRaw = pick('batteryPercent', 'BatteryPercent');
    return TelemetrySnapshot(
      cpuLoadPercent: _toDouble(pick('cpuLoadPercent', 'CpuLoadPercent')) ?? 0,
      cpuTempC: _toDouble(pick('cpuTempC', 'CpuTempC')),
      gpuPolled: pick('gpuPolled', 'GpuPolled') == true,
      gpuName: pick('gpuName', 'GpuName')?.toString(),
      gpuLoadPercent: _toDouble(pick('gpuLoadPercent', 'GpuLoadPercent')),
      gpuTempC: _toDouble(pick('gpuTempC', 'GpuTempC')),
      vramUsedMb: _toDouble(pick('vramUsedMb', 'VramUsedMb')),
      vramTotalMb: _toDouble(pick('vramTotalMb', 'VramTotalMb')),
      ramUsedGb: _toDouble(pick('ramUsedGb', 'RamUsedGb')) ?? 0,
      ramTotalGb: _toDouble(pick('ramTotalGb', 'RamTotalGb')) ?? 0,
      ramUsedPercent: _toDouble(pick('ramUsedPercent', 'RamUsedPercent')) ?? 0,
      batteryPercent: (battRaw is int) ? battRaw : int.tryParse('$battRaw') ?? 0,
      isAcPlugged: pick('isAcPlugged', 'IsAcPlugged') == true,
      isCharging: pick('isCharging', 'IsCharging') == true,
    );
  }
}

class WatchableProcess {
  final int pid;
  final String processName;
  final double memoryMb;

  const WatchableProcess({
    required this.pid,
    required this.processName,
    required this.memoryMb,
  });

  factory WatchableProcess.fromJson(Map<String, dynamic> json) {
    return WatchableProcess(
      pid: (json['pid'] is int) ? json['pid'] as int : int.tryParse('${json['pid']}') ?? 0,
      processName: (json['processName'] ?? '').toString(),
      memoryMb: (json['memoryMb'] is num)
          ? (json['memoryMb'] as num).toDouble()
          : double.tryParse('${json['memoryMb']}') ?? 0,
    );
  }
}

class MonitorRuntimeStatus {
  final bool isPaused;
  final bool includeGpu;
  final bool watcherEnabled;
  final int? watcherPid;
  final String? watcherProcessName;
  final bool watcherAutoSleep;
  final bool overheatEnabled;
  final int overheatThresholdC;

  const MonitorRuntimeStatus({
    required this.isPaused,
    required this.includeGpu,
    required this.watcherEnabled,
    this.watcherPid,
    this.watcherProcessName,
    required this.watcherAutoSleep,
    required this.overheatEnabled,
    required this.overheatThresholdC,
  });

  factory MonitorRuntimeStatus.fromJson(Map<String, dynamic> json) {
    final watcher = json['watcher'] is Map<String, dynamic>
        ? json['watcher'] as Map<String, dynamic>
        : const <String, dynamic>{};
    final overheat = json['overheat'] is Map<String, dynamic>
        ? json['overheat'] as Map<String, dynamic>
        : const <String, dynamic>{};

    return MonitorRuntimeStatus(
      isPaused: json['isPaused'] == true,
      includeGpu: json['includeGpu'] == true,
      watcherEnabled: watcher['enabled'] == true,
      watcherPid: watcher['targetPid'] is int ? watcher['targetPid'] as int : null,
      watcherProcessName: watcher['targetProcessName']?.toString(),
      watcherAutoSleep: watcher['autoSleepOnFinish'] == true,
      overheatEnabled: overheat['enabled'] == true,
      overheatThresholdC: (overheat['thresholdC'] is int)
          ? overheat['thresholdC'] as int
          : 90,
    );
  }
}

class MonitorService {
  final ConnectionManager connectionManager;

  MonitorService(this.connectionManager);

  (String baseUrl, PairedHostCredentials creds) _requireOnline() {
    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;
    if (baseUrl == null || creds == null || !connectionManager.status.isOnline) {
      throw CoreDeckApiException(0, 'PC sedang offline.');
    }
    return (baseUrl, creds);
  }

  void sendWsSubscription({required bool active, bool includeGpu = false}) {
    connectionManager.sendWsEvent({
      'type': 'monitor_subscribe',
      'active': active,
      'includeGpu': includeGpu,
    });
  }

  Future<MonitorRuntimeStatus> setLease({required bool active, bool includeGpu = false}) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/monitor/lease',
      creds: creds,
      payload: {'active': active, 'includeGpu': includeGpu},
    );
    return MonitorRuntimeStatus.fromJson(json);
  }

  Future<MonitorRuntimeStatus> getStatus() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/monitor/status',
      creds: creds,
    );
    return MonitorRuntimeStatus.fromJson(json);
  }

  Future<TelemetrySnapshot> getSnapshot({bool includeGpu = false}) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/monitor/snapshot?includeGpu=$includeGpu',
      creds: creds,
    );
    return TelemetrySnapshot.fromJson(json);
  }

  Future<List<WatchableProcess>> listProcesses() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/monitor/processes',
      creds: creds,
    );
    final raw = json['processes'] is List ? json['processes'] as List : const [];
    return raw.whereType<Map<String, dynamic>>().map(WatchableProcess.fromJson).toList();
  }

  Future<MonitorRuntimeStatus> configureWatcher({
    required bool enabled,
    int? pid,
    String? processName,
    bool autoSleep = false,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/monitor/watcher',
      creds: creds,
      payload: {
        'enabled': enabled,
        if (pid != null) 'pid': pid,
        if (processName != null) 'processName': processName,
        'autoSleep': autoSleep,
      },
    );
    return MonitorRuntimeStatus.fromJson(json);
  }

  Future<MonitorRuntimeStatus> configureOverheat({
    required bool enabled,
    int thresholdC = 90,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/monitor/overheat',
      creds: creds,
      payload: {'enabled': enabled, 'thresholdC': thresholdC},
    );
    return MonitorRuntimeStatus.fromJson(json);
  }
}
