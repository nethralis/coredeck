import 'package:flutter_test/flutter_test.dart';

import 'package:coredeck_mobile/core/monitor_service.dart';

void main() {
  test('TelemetrySnapshot parses dGPU-safe and full telemetry cleanly', () {
    final safeSnap = TelemetrySnapshot.fromJson({
      'cpuLoadPercent': 18.5,
      'cpuTempC': 52.0,
      'gpuPolled': false,
      'ramUsedGb': 6.4,
      'ramTotalGb': 16.0,
      'ramUsedPercent': 40.0,
      'batteryPercent': 85,
      'isAcPlugged': true,
      'isCharging': false,
    });

    expect(safeSnap.cpuLoadPercent, 18.5);
    expect(safeSnap.cpuTempC, 52.0);
    expect(safeSnap.gpuPolled, isFalse);
    expect(safeSnap.gpuLoadPercent, isNull);
    expect(safeSnap.ramTotalGb, 16.0);
    expect(safeSnap.batteryPercent, 85);
    expect(safeSnap.isAcPlugged, isTrue);
  });

  test('MonitorRuntimeStatus parses paused, watcher, and overheat config', () {
    final st = MonitorRuntimeStatus.fromJson({
      'isPaused': true,
      'includeGpu': false,
      'watcher': {
        'enabled': true,
        'targetPid': 4321,
        'targetProcessName': 'blender',
        'autoSleepOnFinish': true,
      },
      'overheat': {
        'enabled': true,
        'thresholdC': 88,
      },
    });

    expect(st.isPaused, isTrue);
    expect(st.watcherEnabled, isTrue);
    expect(st.watcherProcessName, 'blender');
    expect(st.watcherAutoSleep, isTrue);
    expect(st.overheatEnabled, isTrue);
    expect(st.overheatThresholdC, 88);
  });
}
