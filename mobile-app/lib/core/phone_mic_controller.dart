import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'connection_manager.dart';
import 'hmac_signer.dart';
import 'native_media_bridge.dart';

/// Streams Android microphone audio (16 kHz mono PCM16) over an authenticated
/// WebSocket (`/ws/mic/ingest`) to the Windows Agent ("Phone-as-Mic").
class PhoneMicController extends ChangeNotifier {
  final ConnectionManager connectionManager;
  final ValueChanged<bool>? onActiveChanged;

  WebSocket? _socket;
  StreamSubscription<dynamic>? _wsSub;
  bool _active = false;
  bool _connecting = false;
  double _level = 0.0;
  String _deviceName = 'Default / VB-Cable';
  bool _vbCableDetected = false;
  String? _error;

  PhoneMicController(this.connectionManager, {this.onActiveChanged}) {
    connectionManager.addListener(_onConnectionChanged);
  }

  bool get isActive => _active;
  bool get isConnecting => _connecting;
  double get level => _level;
  String get deviceName => _deviceName;
  bool get vbCableDetected => _vbCableDetected;
  String? get error => _error;

  void _onConnectionChanged() {
    if (!connectionManager.status.isOnline && (_active || _connecting)) {
      stop();
    }
  }

  Future<bool> toggle() async {
    if (_active || _connecting) {
      await stop();
      return false;
    }
    return start();
  }

  Future<bool> start() async {
    if (_active || _connecting) return true;
    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;
    if (baseUrl == null || creds == null || !connectionManager.status.isOnline) {
      _error = 'PC harus online untuk mengaktifkan Phone-as-Mic.';
      notifyListeners();
      return false;
    }

    _connecting = true;
    _error = null;
    notifyListeners();
    onActiveChanged?.call(true);

    try {
      const path = '/ws/mic/ingest';
      final wsUri = Uri.parse(baseUrl.replaceFirst('http://', 'ws://') + path);
      final headers = HmacSigner.buildAuthHeaders(
        clientId: creds.clientId,
        clientSecretBase64: creds.clientSecretBase64,
        method: 'GET',
        pathAndQuery: path,
      );

      final socket = await WebSocket.connect(wsUri.toString(), headers: headers)
          .timeout(const Duration(seconds: 5));
      socket.pingInterval = const Duration(seconds: 20);
      _socket = socket;

      _wsSub = socket.listen(
        (event) {
          if (event is String) {
            try {
              final map = jsonDecode(event);
              if (map is Map<String, dynamic> && map['type'] == 'mic_ready') {
                _deviceName = (map['deviceName'] ?? _deviceName).toString();
                _vbCableDetected = map['vbCableDetected'] == true;
                notifyListeners();
              }
            } catch (_) {}
          }
        },
        onDone: () {
          if (_active || _connecting) stop();
        },
        onError: (_) {
          if (_active || _connecting) stop();
        },
      );

      NativeMediaBridge.setMicCallbacks(
        onPcmChunk: (bytes) {
          final s = _socket;
          if (_active && s != null && s.readyState == WebSocket.open) {
            try {
              s.add(bytes);
            } catch (_) {}
          }
        },
        onLevel: (lvl) {
          if ((lvl - _level).abs() > 0.04) {
            _level = lvl;
            notifyListeners();
          }
        },
      );

      final started = await NativeMediaBridge.startPhoneMicCapture();
      if (!started) {
        _error = 'Izin mikrofon diperlukan. Beri izin lalu tap lagi.';
        await stop(clearError: false);
        return false;
      }

      _active = true;
      _connecting = false;
      notifyListeners();
      return true;
    } catch (e) {
      _error = 'Gagal memulai Phone-as-Mic: $e';
      await stop(clearError: false);
      return false;
    }
  }

  Future<void> stop({bool clearError = true}) async {
    _active = false;
    _connecting = false;
    _level = 0.0;
    if (clearError) _error = null;

    NativeMediaBridge.setMicCallbacks(onPcmChunk: null, onLevel: null);
    await NativeMediaBridge.stopPhoneMicCapture();

    await _wsSub?.cancel();
    _wsSub = null;
    final s = _socket;
    _socket = null;
    if (s != null) {
      try {
        await s.close();
      } catch (_) {}
    }

    onActiveChanged?.call(false);
    notifyListeners();
  }

  @override
  void dispose() {
    connectionManager.removeListener(_onConnectionChanged);
    stop();
    super.dispose();
  }
}
