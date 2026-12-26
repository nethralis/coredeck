import 'dart:typed_data';

import '../models/deck_models.dart';
import 'api_client.dart';
import 'connection_manager.dart';

class GuardConfigModel {
  final bool enabled;
  final bool alertOnUnlock;
  final bool alertOnUsbArrival;
  final bool alertOnChargerUnplug;
  final bool autoCaptureWebcam;

  const GuardConfigModel({
    required this.enabled,
    required this.alertOnUnlock,
    required this.alertOnUsbArrival,
    required this.alertOnChargerUnplug,
    required this.autoCaptureWebcam,
  });

  factory GuardConfigModel.fromJson(Map<String, dynamic> json) {
    return GuardConfigModel(
      enabled: json['enabled'] == true,
      alertOnUnlock: json['alertOnUnlock'] != false,
      alertOnUsbArrival: json['alertOnUsbArrival'] != false,
      alertOnChargerUnplug: json['alertOnChargerUnplug'] != false,
      autoCaptureWebcam: json['autoCaptureWebcam'] == true,
    );
  }

  GuardConfigModel copyWith({
    bool? enabled,
    bool? alertOnUnlock,
    bool? alertOnUsbArrival,
    bool? alertOnChargerUnplug,
    bool? autoCaptureWebcam,
  }) {
    return GuardConfigModel(
      enabled: enabled ?? this.enabled,
      alertOnUnlock: alertOnUnlock ?? this.alertOnUnlock,
      alertOnUsbArrival: alertOnUsbArrival ?? this.alertOnUsbArrival,
      alertOnChargerUnplug: alertOnChargerUnplug ?? this.alertOnChargerUnplug,
      autoCaptureWebcam: autoCaptureWebcam ?? this.autoCaptureWebcam,
    );
  }

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'alertOnUnlock': alertOnUnlock,
        'alertOnUsbArrival': alertOnUsbArrival,
        'alertOnChargerUnplug': alertOnChargerUnplug,
        'autoCaptureWebcam': autoCaptureWebcam,
      };
}

class GuardAlertModel {
  final String id;
  final String eventType;
  final String title;
  final String detail;
  final String timestampUtc;
  final bool hasSnapshot;

  const GuardAlertModel({
    required this.id,
    required this.eventType,
    required this.title,
    required this.detail,
    required this.timestampUtc,
    required this.hasSnapshot,
  });

  factory GuardAlertModel.fromJson(Map<String, dynamic> json) {
    return GuardAlertModel(
      id: (json['id'] ?? '').toString(),
      eventType: (json['eventType'] ?? '').toString(),
      title: (json['title'] ?? 'Alert').toString(),
      detail: (json['detail'] ?? '').toString(),
      timestampUtc: (json['timestampUtc'] ?? '').toString(),
      hasSnapshot: json['hasSnapshot'] == true,
    );
  }
}

class GuardStatusModel {
  final GuardConfigModel config;
  final bool alarmRinging;
  final bool hasLatestSnapshot;
  final List<GuardAlertModel> alerts;

  const GuardStatusModel({
    required this.config,
    required this.alarmRinging,
    required this.hasLatestSnapshot,
    required this.alerts,
  });

  factory GuardStatusModel.fromJson(Map<String, dynamic> json) {
    final cfgJson = json['config'] is Map<String, dynamic>
        ? json['config'] as Map<String, dynamic>
        : const <String, dynamic>{};
    final alertsRaw = json['alerts'] is List ? json['alerts'] as List : const [];

    return GuardStatusModel(
      config: GuardConfigModel.fromJson(cfgJson),
      alarmRinging: json['alarmRinging'] == true,
      hasLatestSnapshot: json['hasLatestSnapshot'] == true,
      alerts: alertsRaw
          .whereType<Map<String, dynamic>>()
          .map(GuardAlertModel.fromJson)
          .toList(),
    );
  }
}

class GuardService {
  final ConnectionManager connectionManager;

  GuardService(this.connectionManager);

  (String baseUrl, PairedHostCredentials creds) _requireOnline() {
    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;
    if (baseUrl == null || creds == null || !connectionManager.status.isOnline) {
      throw CoreDeckApiException(0, 'PC sedang offline.');
    }
    return (baseUrl, creds);
  }

  Future<GuardStatusModel> getStatus() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/guard/status',
      creds: creds,
    );
    return GuardStatusModel.fromJson(json);
  }

  Future<GuardStatusModel> updateConfig(GuardConfigModel config) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/guard/config',
      creds: creds,
      payload: config.toJson(),
    );
    return GuardStatusModel.fromJson(json);
  }

  Future<void> clearAlerts() async {
    final (baseUrl, creds) = _requireOnline();
    await connectionManager.apiClient.signedDelete(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/guard/alerts',
      creds: creds,
    );
  }

  Future<bool> setAlarm({required bool active}) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/guard/alarm',
      creds: creds,
      payload: {'active': active},
    );
    return json['alarmRinging'] == true;
  }

  Future<void> lockPc() async {
    final (baseUrl, creds) = _requireOnline();
    await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/guard/lock',
      creds: creds,
      payload: const {},
    );
  }

  Future<Uint8List> captureWebcamSnapshot() async {
    final (baseUrl, creds) = _requireOnline();
    return connectionManager.apiClient.signedPostBytesForBinary(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/guard/webcam/capture',
      creds: creds,
    );
  }

  Future<Uint8List> fetchLatestSnapshot() async {
    final (baseUrl, creds) = _requireOnline();
    return connectionManager.apiClient.signedGetBytes(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/guard/webcam/latest',
      creds: creds,
    );
  }
}
