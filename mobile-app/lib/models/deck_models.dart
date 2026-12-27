enum TransportMode {
  usb,
  lan,
  cloud,
  offline,
}

class PairedHostCredentials {
  final String hostName;
  final List<String> lanIps;
  final int port;
  final String clientId;
  final String clientSecretBase64;

  const PairedHostCredentials({
    required this.hostName,
    required this.lanIps,
    required this.port,
    required this.clientId,
    required this.clientSecretBase64,
  });

  Map<String, dynamic> toJson() => {
        'hostName': hostName,
        'lanIps': lanIps,
        'port': port,
        'clientId': clientId,
        'clientSecretBase64': clientSecretBase64,
      };

  factory PairedHostCredentials.fromJson(Map<String, dynamic> json) {
    final rawIps = json['lanIps'];
    final ips = rawIps is List
        ? rawIps.map((e) => e.toString()).where((s) => s.isNotEmpty).toList()
        : <String>[];

    return PairedHostCredentials(
      hostName: (json['hostName'] ?? 'Windows PC').toString(),
      lanIps: ips,
      port: (json['port'] is int) ? json['port'] as int : int.tryParse('${json['port']}') ?? 51820,
      clientId: (json['clientId'] ?? '').toString(),
      clientSecretBase64: (json['clientSecretBase64'] ?? '').toString(),
    );
  }

  bool get isValid => clientId.isNotEmpty && clientSecretBase64.isNotEmpty;
}

class QrPairingPayload {
  final int version;
  final String host;
  final List<String> ips;
  final int port;
  final String pairCode;
  final int expiresAtUnix;

  const QrPairingPayload({
    required this.version,
    required this.host,
    required this.ips,
    required this.port,
    required this.pairCode,
    required this.expiresAtUnix,
  });

  static QrPairingPayload? tryParse(Map<String, dynamic> json) {
    if (json['app']?.toString() != 'coredeck') return null;
    final pairCode = json['pairCode']?.toString() ?? '';
    if (pairCode.isEmpty) return null;

    final rawIps = json['ips'];
    final ips = rawIps is List
        ? rawIps.map((e) => e.toString()).where((s) => s.isNotEmpty).toList()
        : <String>[];

    return QrPairingPayload(
      version: (json['v'] is int) ? json['v'] as int : 1,
      host: (json['host'] ?? 'Windows PC').toString(),
      ips: ips,
      port: (json['port'] is int) ? json['port'] as int : 51820,
      pairCode: pairCode,
      expiresAtUnix: (json['exp'] is int) ? json['exp'] as int : 0,
    );
  }

  bool get isExpired {
    if (expiresAtUnix <= 0) return false;
    final nowSec = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
    return nowSec > expiresAtUnix;
  }
}

class ConnectionStatusSnapshot {
  final TransportMode mode;
  final String? activeBaseUrl;
  final String? hostName;
  final String? agentVersion;
  final String? message;
  final int? latencyMs;

  const ConnectionStatusSnapshot({
    required this.mode,
    this.activeBaseUrl,
    this.hostName,
    this.agentVersion,
    this.message,
    this.latencyMs,
  });

  ConnectionStatusSnapshot copyWith({
    TransportMode? mode,
    String? activeBaseUrl,
    String? hostName,
    String? agentVersion,
    String? message,
    int? latencyMs,
    bool clearLatency = false,
  }) {
    return ConnectionStatusSnapshot(
      mode: mode ?? this.mode,
      activeBaseUrl: activeBaseUrl ?? this.activeBaseUrl,
      hostName: hostName ?? this.hostName,
      agentVersion: agentVersion ?? this.agentVersion,
      message: message ?? this.message,
      latencyMs: clearLatency ? null : (latencyMs ?? this.latencyMs),
    );
  }

  bool get isOnline => mode != TransportMode.offline;

  String get badgeLabel => switch (mode) {
        TransportMode.usb => 'ONLINE • USB',
        TransportMode.lan => 'ONLINE • LAN',
        TransportMode.cloud => 'ONLINE • CLOUD',
        TransportMode.offline => 'OFFLINE',
      };

  String get compactModeLabel => switch (mode) {
        TransportMode.usb => 'USB',
        TransportMode.lan => 'LAN',
        TransportMode.cloud => 'CLOUD',
        TransportMode.offline => 'OFFLINE',
      };
}
