import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/deck_models.dart';
import 'api_client.dart';
import 'secure_storage.dart';

/// Manages active transport selection with smart auto-reconnect & seamless USB <-> LAN <-> Tailscale handoff:
/// 1. Priority USB (127.0.0.1:port via adb reverse, 350ms fast probe)
/// 2. Priority LAN (paired local IPv4s, 1.5s fast probe)
/// 3. Fallback Tailscale (100.64.0.0/10 CGNAT host from QR/status/SharedPreferences, 2.2s WAN probe)
/// 4. Background USB upgrade watcher while on LAN (auto-switches to USB when cable is plugged in)
/// 5. Automatic reconnect when USB is unplugged (drops back to LAN/Tailscale seamlessly) or while offline.
class ConnectionManager extends ChangeNotifier {
  static const String _prefTailscaleHostKey = 'coredeck_tailscale_host_v1';

  final SecureCredentialStore credentialStore;
  final CoreDeckApiClient apiClient;

  PairedHostCredentials? _credentials;
  String? _tailscaleHost;
  ConnectionStatusSnapshot _status = const ConnectionStatusSnapshot(
    mode: TransportMode.offline,
    message: 'Belum dipasangkan dengan PC.',
  );
  bool _isConnecting = false;
  bool _appInForeground = true;
  bool _usbCheckInFlight = false;
  bool _authRevoked = false;

  WebSocketChannel? _wsChannel;
  StreamSubscription? _wsSub;
  Timer? _pingTimer;
  Timer? _autoMonitorTimer;
  DateTime? _lastPingSentAt;
  final StreamController<Map<String, dynamic>> _wsEventsController =
      StreamController<Map<String, dynamic>>.broadcast();

  PairedHostCredentials? get credentials => _credentials;
  String? get tailscaleHost => _tailscaleHost;
  bool get isUsingTailscale {
    final base = _status.activeBaseUrl;
    if (base == null || _status.mode != TransportMode.lan) return false;
    final host = Uri.tryParse(base)?.host;
    return host != null && isTailscaleIpv4(host);
  }
  ConnectionStatusSnapshot get status => _status;
  bool get isPaired => _credentials != null && _credentials!.isValid;
  bool get isConnecting => _isConnecting;
  Stream<Map<String, dynamic>> get wsEvents => _wsEventsController.stream;

  /// Returns true if [ip] is a valid IPv4 address inside Tailscale's CGNAT block `100.64.0.0/10`
  /// (`100.64.0.0` .. `100.127.255.255`).
  static bool isTailscaleIpv4(String ip) {
    final trimmed = ip.trim();
    final parts = trimmed.split('.');
    if (parts.length != 4) return false;
    final octets = <int>[];
    for (final p in parts) {
      final v = int.tryParse(p);
      if (v == null || v < 0 || v > 255) return false;
      octets.add(v);
    }
    return octets[0] == 100 && octets[1] >= 64 && octets[1] <= 127;
  }

  /// Extracts the first Tailscale `100.64.0.0/10` IPv4 from a candidate IP list (e.g. QR/status `ips`).
  static String? extractTailscaleIpv4(Iterable<String> ips) {
    for (final raw in ips) {
      final clean = raw.trim();
      if (isTailscaleIpv4(clean)) return clean;
    }
    return null;
  }

  /// Separates LAN hosts (probed first) from Tailscale fallback hosts (probed when LAN is unreachable).
  static ({List<String> lanHosts, List<String> tailscaleHosts}) partitionHostCandidates(
    Iterable<String> ips, {
    String? savedTailscaleHost,
  }) {
    final lanHosts = <String>[];
    final tailscaleHosts = <String>[];
    final seen = <String>{};

    for (final raw in ips) {
      final clean = raw.trim();
      if (clean.isEmpty || !seen.add(clean)) continue;
      if (isTailscaleIpv4(clean)) {
        tailscaleHosts.add(clean);
      } else {
        lanHosts.add(clean);
      }
    }

    final saved = savedTailscaleHost?.trim();
    if (saved != null && saved.isNotEmpty && isTailscaleIpv4(saved) && seen.add(saved)) {
      tailscaleHosts.add(saved);
    }
    return (lanHosts: lanHosts, tailscaleHosts: tailscaleHosts);
  }

  ConnectionManager({
    SecureCredentialStore? credentialStore,
    CoreDeckApiClient? apiClient,
  })  : credentialStore = credentialStore ?? SecureCredentialStore(),
        apiClient = apiClient ?? CoreDeckApiClient();

  Future<void> initialize() async {
    _credentials = await credentialStore.loadCredentials();
    await _loadTailscaleHost();
    if (_tailscaleHost == null && _credentials != null) {
      final detected = extractTailscaleIpv4(_credentials!.lanIps);
      if (detected != null) {
        await setTailscaleHost(detected);
      }
    }
    notifyListeners();
    _startAutoMonitorLoop();
    if (isPaired) {
      await reconnect();
    }
  }

  Future<void> _loadTailscaleHost() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_prefTailscaleHostKey)?.trim();
      if (saved != null && isTailscaleIpv4(saved)) {
        _tailscaleHost = saved;
      }
    } catch (_) {}
  }

  Future<void> setTailscaleHost(String? host) async {
    final clean = host?.trim();
    final next = (clean != null && isTailscaleIpv4(clean)) ? clean : null;
    if (_tailscaleHost == next) return;
    _tailscaleHost = next;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      if (next == null) {
        await prefs.remove(_prefTailscaleHostKey);
      } else {
        await prefs.setString(_prefTailscaleHostKey, next);
      }
    } catch (_) {}
  }

  void _captureTailscaleFromIps(dynamic rawIps) {
    if (rawIps is! List) return;
    final found = extractTailscaleIpv4(rawIps.map((e) => e.toString()));
    if (found != null && found != _tailscaleHost) {
      unawaited(setTailscaleHost(found));
    }
  }

  void setAppForeground(bool inForeground) {
    if (_appInForeground == inForeground) return;
    _appInForeground = inForeground;
    if (inForeground && isPaired && !_authRevoked && !_status.isOnline && !_isConnecting) {
      reconnect(silent: true);
    }
  }

  Future<void> pairWithQr(QrPairingPayload qr, {String deviceName = 'Android Phone'}) async {
    _isConnecting = true;
    _authRevoked = false;
    notifyListeners();
    try {
      final creds = await apiClient.claimPairing(qr: qr, deviceName: deviceName);
      await credentialStore.saveCredentials(creds);
      _credentials = creds;
      final detectedTs = extractTailscaleIpv4([...creds.lanIps, ...qr.ips]);
      if (detectedTs != null) {
        await setTailscaleHost(detectedTs);
      }
      _isConnecting = false;
      notifyListeners();
      await reconnect();
    } catch (e) {
      _isConnecting = false;
      notifyListeners();
      rethrow;
    }
  }

  Future<void> reconnect({bool silent = false}) async {
    if (_isConnecting) return;
    final creds = _credentials;
    if (creds == null || !creds.isValid) {
      _closeSocket();
      _status = const ConnectionStatusSnapshot(
        mode: TransportMode.offline,
        message: 'Scan QR di Windows Agent untuk mulai.',
      );
      notifyListeners();
      return;
    }

    _authRevoked = false;
    _closeSocket();
    _isConnecting = !silent;
    notifyListeners();

    // 1. Priority USB bridge (adb reverse tcp:51820 tcp:51820) — 350ms fast probe
    final usbUrl = 'http://127.0.0.1:${creds.port}';
    final usbHealth = await apiClient.probeHealth(
      usbUrl,
      timeout: const Duration(milliseconds: 350),
    );
    if (usbHealth != null) {
      _captureTailscaleFromIps(usbHealth['ips']);
      await _establishSignedSession(
        baseUrl: usbUrl,
        mode: TransportMode.usb,
        creds: creds,
        hostName: usbHealth['host']?.toString() ?? creds.hostName,
        agentVersion: usbHealth['version']?.toString(),
      );
      return;
    }

    final partitioned = partitionHostCandidates(
      creds.lanIps,
      savedTailscaleHost: _tailscaleHost,
    );

    // 2. Priority Wi-Fi/Ethernet LAN — 1.5s fast probe
    for (final ip in partitioned.lanHosts) {
      final lanUrl = 'http://$ip:${creds.port}';
      final lanHealth = await apiClient.probeHealth(
        lanUrl,
        timeout: const Duration(milliseconds: 1500),
      );
      if (lanHealth != null) {
        _captureTailscaleFromIps(lanHealth['ips']);
        await _establishSignedSession(
          baseUrl: lanUrl,
          mode: TransportMode.lan,
          creds: creds,
          hostName: lanHealth['host']?.toString() ?? creds.hostName,
          agentVersion: lanHealth['version']?.toString(),
        );
        return;
      }
    }

    // 3. Automatic Tailscale fallback (100.64.0.0/10) when LAN is unreachable — 2.2s WAN probe
    for (final tsIp in partitioned.tailscaleHosts) {
      final tsUrl = 'http://$tsIp:${creds.port}';
      final tsHealth = await apiClient.probeHealth(
        tsUrl,
        timeout: const Duration(milliseconds: 2200),
      );
      if (tsHealth != null) {
        _captureTailscaleFromIps(tsHealth['ips']);
        await setTailscaleHost(tsIp);
        await _establishSignedSession(
          baseUrl: tsUrl,
          mode: TransportMode.lan,
          creds: creds,
          hostName: tsHealth['host']?.toString() ?? creds.hostName,
          agentVersion: tsHealth['version']?.toString(),
        );
        return;
      }
    }

    // 4. Offline (auto-monitor will keep probing gently while app is in foreground)
    _isConnecting = false;
    _status = ConnectionStatusSnapshot(
      mode: TransportMode.offline,
      hostName: creds.hostName,
      message: _tailscaleHost != null
          ? 'Mencari PC via USB / LAN / Tailscale...'
          : 'Mencari PC via USB / LAN...',
    );
    notifyListeners();
  }

  void _startAutoMonitorLoop() {
    _autoMonitorTimer?.cancel();
    _autoMonitorTimer = Timer.periodic(const Duration(seconds: 4), (_) {
      _runAutoMonitorTick();
    });
  }

  Future<void> _runAutoMonitorTick() async {
    if (!_appInForeground || !isPaired || _isConnecting || _authRevoked || _usbCheckInFlight) {
      return;
    }

    final creds = _credentials;
    if (creds == null) return;

    // Case A: Offline -> automatically try USB then LAN
    if (!_status.isOnline) {
      await reconnect(silent: true);
      return;
    }

    // Case B: Currently on LAN -> probe USB silently to auto-upgrade when cable is plugged in
    if (_status.mode == TransportMode.lan) {
      _usbCheckInFlight = true;
      try {
        final usbUrl = 'http://127.0.0.1:${creds.port}';
        final usbHealth = await apiClient.probeHealth(
          usbUrl,
          timeout: const Duration(milliseconds: 300),
        );
        if (usbHealth != null && _status.mode == TransportMode.lan && !_isConnecting) {
          await _establishSignedSession(
            baseUrl: usbUrl,
            mode: TransportMode.usb,
            creds: creds,
            hostName: usbHealth['host']?.toString() ?? creds.hostName,
            agentVersion: usbHealth['version']?.toString(),
          );
        }
      } finally {
        _usbCheckInFlight = false;
      }
    }
  }

  Future<void> _establishSignedSession({
    required String baseUrl,
    required TransportMode mode,
    required PairedHostCredentials creds,
    required String hostName,
    String? agentVersion,
  }) async {
    try {
      await apiClient.signedGet(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/auth/verify',
        creds: creds,
      );

      final channel = await apiClient.connectControlSocket(
        baseUrl: baseUrl,
        creds: creds,
      );

      // Swap socket seamlessly
      _closeSocket();
      _wsChannel = channel;
      _wsSub = channel.stream.listen(
        (raw) {
          try {
            final decoded = jsonDecode(raw.toString());
            if (decoded is Map<String, dynamic>) {
              if (decoded['type'] == 'hello') {
                _captureTailscaleFromIps(decoded['ips']);
                final helloVer = decoded['version']?.toString();
                if (helloVer != null && helloVer.isNotEmpty && _status.agentVersion != helloVer) {
                  _status = _status.copyWith(agentVersion: helloVer);
                  notifyListeners();
                }
              } else if (decoded['type'] == 'pong' && _lastPingSentAt != null) {
                final rtt = DateTime.now()
                    .difference(_lastPingSentAt!)
                    .inMilliseconds
                    .clamp(1, 9999);
                _lastPingSentAt = null;
                if (_status.isOnline && _status.latencyMs != rtt) {
                  _status = _status.copyWith(latencyMs: rtt);
                  notifyListeners();
                }
              }
              _wsEventsController.add(decoded);
            }
          } catch (_) {}
        },
        onError: (_) => _handleSocketDropped(hostName),
        onDone: () => _handleSocketDropped(hostName),
      );

      void sendHeartbeatPing() {
        try {
          _lastPingSentAt = DateTime.now();
          _wsChannel?.sink.add(jsonEncode({'type': 'ping'}));
        } catch (_) {}
      }

      _isConnecting = false;
      _status = ConnectionStatusSnapshot(
        mode: mode,
        activeBaseUrl: baseUrl,
        hostName: hostName,
        agentVersion: agentVersion,
        message: 'Terhubung aman (HMAC-SHA256)',
      );
      notifyListeners();

      // Immediate ping so latency badge appears right away, then every 5s
      sendHeartbeatPing();
      _pingTimer = Timer.periodic(const Duration(seconds: 5), (_) => sendHeartbeatPing());
    } on CoreDeckApiException catch (e) {
      _isConnecting = false;
      if (e.statusCode == 401) {
        _authRevoked = true;
      }
      _status = ConnectionStatusSnapshot(
        mode: TransportMode.offline,
        hostName: hostName,
        message: e.statusCode == 401
            ? 'Autentikasi ditolak/dicabut oleh PC. Silakan Pair ulang.'
            : 'Gagal verifikasi koneksi (${e.statusCode}).',
      );
      notifyListeners();
    } catch (_) {
      _isConnecting = false;
      _status = ConnectionStatusSnapshot(
        mode: TransportMode.offline,
        hostName: hostName,
        message: 'Koneksi terputus. Menyambung ulang otomatis...',
      );
      notifyListeners();
    }
  }

  void _handleSocketDropped(String hostName) {
    final prevMode = _status.mode;
    _closeSocket();
    _status = ConnectionStatusSnapshot(
      mode: TransportMode.offline,
      hostName: hostName,
      message: prevMode == TransportMode.usb
          ? 'USB terlepas, beralih ke LAN...'
          : 'Koneksi terputus, menyambung ulang...',
    );
    notifyListeners();

    // Immediately trigger seamless failover (e.g., USB unplugged -> instant LAN handoff)
    if (_appInForeground && isPaired && !_authRevoked) {
      Future<void>.delayed(const Duration(milliseconds: 250), () {
        if (!_status.isOnline && !_isConnecting && _appInForeground) {
          reconnect(silent: true);
        }
      });
    }
  }

  void sendWsEvent(Map<String, dynamic> event) {
    final ch = _wsChannel;
    if (ch == null) return;
    ch.sink.add(jsonEncode(event));
  }

  Future<void> unpairAndRevoke() async {
    final creds = _credentials;
    final baseUrl = _status.activeBaseUrl;
    if (creds != null && baseUrl != null) {
      try {
        await apiClient.signedDelete(
          baseUrl: baseUrl,
          pathAndQuery: '/api/v1/clients/${creds.clientId}',
          creds: creds,
        );
      } catch (_) {}
    }

    _closeSocket();
    await credentialStore.clearCredentials();
    await setTailscaleHost(null);
    _credentials = null;
    _authRevoked = false;
    _status = const ConnectionStatusSnapshot(
      mode: TransportMode.offline,
      message: 'Perangkat dilepas. Scan QR untuk pairing baru.',
    );
    notifyListeners();
  }

  void _closeSocket() {
    _pingTimer?.cancel();
    _pingTimer = null;
    _lastPingSentAt = null;
    _wsSub?.cancel();
    _wsSub = null;
    try {
      _wsChannel?.sink.close();
    } catch (_) {}
    _wsChannel = null;
  }

  @override
  void dispose() {
    _autoMonitorTimer?.cancel();
    _autoMonitorTimer = null;
    _closeSocket();
    _wsEventsController.close();
    apiClient.dispose();
    super.dispose();
  }
}
