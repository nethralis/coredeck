import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/deck_models.dart';
import 'api_client.dart';
import 'secure_storage.dart';

/// Manages active transport selection:
/// 1. Fast USB probe (127.0.0.1:port, 400ms via adb reverse)
/// 2. Fast LAN probe (paired IPv4s, 1.5s)
/// 3. Cloud Broadcast fallback hook (Phase 2+)
/// 4. Offline
class ConnectionManager extends ChangeNotifier {
  final SecureCredentialStore credentialStore;
  final CoreDeckApiClient apiClient;

  PairedHostCredentials? _credentials;
  ConnectionStatusSnapshot _status = const ConnectionStatusSnapshot(
    mode: TransportMode.offline,
    message: 'Belum dipasangkan dengan PC.',
  );
  bool _isConnecting = false;
  WebSocketChannel? _wsChannel;
  StreamSubscription? _wsSub;
  Timer? _pingTimer;
  DateTime? _lastPingSentAt;
  final StreamController<Map<String, dynamic>> _wsEventsController =
      StreamController<Map<String, dynamic>>.broadcast();

  PairedHostCredentials? get credentials => _credentials;
  ConnectionStatusSnapshot get status => _status;
  bool get isPaired => _credentials != null && _credentials!.isValid;
  bool get isConnecting => _isConnecting;
  Stream<Map<String, dynamic>> get wsEvents => _wsEventsController.stream;

  ConnectionManager({
    SecureCredentialStore? credentialStore,
    CoreDeckApiClient? apiClient,
  })  : credentialStore = credentialStore ?? SecureCredentialStore(),
        apiClient = apiClient ?? CoreDeckApiClient();

  Future<void> initialize() async {
    _credentials = await credentialStore.loadCredentials();
    notifyListeners();
    if (isPaired) {
      await reconnect();
    }
  }

  Future<void> pairWithQr(QrPairingPayload qr, {String deviceName = 'Android Phone'}) async {
    _isConnecting = true;
    notifyListeners();
    try {
      final creds = await apiClient.claimPairing(qr: qr, deviceName: deviceName);
      await credentialStore.saveCredentials(creds);
      _credentials = creds;
      _isConnecting = false;
      notifyListeners();
      await reconnect();
    } catch (e) {
      _isConnecting = false;
      notifyListeners();
      rethrow;
    }
  }

  Future<void> reconnect() async {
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

    _closeSocket();
    _isConnecting = true;
    notifyListeners();

    // 1. Priority USB bridge (adb reverse tcp:51820 tcp:51820) — 400ms fast probe
    final usbUrl = 'http://127.0.0.1:${creds.port}';
    final usbHealth = await apiClient.probeHealth(
      usbUrl,
      timeout: const Duration(milliseconds: 400),
    );
    if (usbHealth != null) {
      await _establishSignedSession(
        baseUrl: usbUrl,
        mode: TransportMode.usb,
        creds: creds,
        hostName: usbHealth['host']?.toString() ?? creds.hostName,
      );
      return;
    }

    // 2. Priority Wi-Fi/Ethernet LAN — 1.5s fast probe
    for (final ip in creds.lanIps) {
      final lanUrl = 'http://$ip:${creds.port}';
      final lanHealth = await apiClient.probeHealth(
        lanUrl,
        timeout: const Duration(milliseconds: 1500),
      );
      if (lanHealth != null) {
        await _establishSignedSession(
          baseUrl: lanUrl,
          mode: TransportMode.lan,
          creds: creds,
          hostName: lanHealth['host']?.toString() ?? creds.hostName,
        );
        return;
      }
    }

    // 3. Offline (Cloud Realtime Broadcast fallback will plug in here in Phase 2+)
    _isConnecting = false;
    _status = ConnectionStatusSnapshot(
      mode: TransportMode.offline,
      hostName: creds.hostName,
      message: 'PC tidak terjangkau via USB maupun LAN.',
    );
    notifyListeners();
  }

  Future<void> _establishSignedSession({
    required String baseUrl,
    required TransportMode mode,
    required PairedHostCredentials creds,
    required String hostName,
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
      _wsChannel = channel;
      _wsSub = channel.stream.listen(
        (raw) {
          try {
            final decoded = jsonDecode(raw.toString());
            if (decoded is Map<String, dynamic>) {
              if (decoded['type'] == 'pong' && _lastPingSentAt != null) {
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
        onError: (_) => _markSocketDropped(hostName),
        onDone: () => _markSocketDropped(hostName),
      );

      void sendHeartbeatPing() {
        try {
          _lastPingSentAt = DateTime.now();
          _wsChannel?.sink.add(jsonEncode({'type': 'ping'}));
        } catch (_) {}
      }

      // Immediate ping so latency badge appears right away, then every 5s
      sendHeartbeatPing();
      _pingTimer = Timer.periodic(const Duration(seconds: 5), (_) => sendHeartbeatPing());

      _isConnecting = false;
      _status = ConnectionStatusSnapshot(
        mode: mode,
        activeBaseUrl: baseUrl,
        hostName: hostName,
        message: 'Terhubung aman (HMAC-SHA256)',
      );
      notifyListeners();
    } on CoreDeckApiException catch (e) {
      _isConnecting = false;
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
        message: 'Gagal membuka WebSocket kontrol.',
      );
      notifyListeners();
    }
  }

  void _markSocketDropped(String hostName) {
    _closeSocket();
    _status = ConnectionStatusSnapshot(
      mode: TransportMode.offline,
      hostName: hostName,
      message: 'Koneksi WebSocket terputus. Tap Refresh untuk menyambung ulang.',
    );
    notifyListeners();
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
      } catch (_) {
        // Still clear local Keystore even if PC is currently offline.
      }
    }

    _closeSocket();
    await credentialStore.clearCredentials();
    _credentials = null;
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
    _closeSocket();
    _wsEventsController.close();
    apiClient.dispose();
    super.dispose();
  }
}
