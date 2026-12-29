import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'connection_manager.dart';
import 'hmac_signer.dart';
import 'native_media_bridge.dart';

/// Streams Android microphone audio (48 kHz mono PCM16) over an authenticated
/// WebSocket (`/ws/mic/ingest?sampleRate=48000`) to the Windows Agent ("Phone-as-Mic"),
/// with live PC speaker loopback toggle synced across WS and REST.
class PhoneMicController extends ChangeNotifier {
  static const int phoneMicSampleRate = 48000;
  static const String loopbackFeedbackWarning =
      'Jauhkan mic HP dari speaker laptop agar tidak feedback/gema.';

  static String buildMicIngestPath(int sampleRate) {
    final safeRate = sampleRate >= 8000 ? sampleRate : phoneMicSampleRate;
    return '/ws/mic/ingest?sampleRate=$safeRate';
  }

  final ConnectionManager connectionManager;
  final ValueChanged<bool>? onActiveChanged;

  WebSocket? _socket;
  StreamSubscription<dynamic>? _wsSub;
  bool _active = false;
  bool _connecting = false;
  double _level = 0.0;
  double _diagnosticLevel = 0.0;
  double _diagnosticDb = -60.0;
  String _deviceName = 'Default / VB-Cable';
  bool _vbCableDetected = false;
  bool _cableInputDetected = false;
  bool _cableOutputDetected = false;
  bool _autoSwitchedDefaultMic = false;
  String? _activeDefaultCaptureDevice;
  String? _previousDefaultCaptureDevice;
  String? _statusMessage;
  bool _loopbackEnabled = false;
  bool _loopbackBusy = false;
  bool _lastOnline = false;
  String? _error;

  PhoneMicController(this.connectionManager, {this.onActiveChanged}) {
    _lastOnline = connectionManager.status.isOnline;
    connectionManager.addListener(_onConnectionChanged);
    if (_lastOnline) {
      unawaited(refreshStatus());
    }
  }

  bool get isActive => _active;
  bool get isConnecting => _connecting;
  double get level => _level;
  double get diagnosticLevel => _diagnosticLevel;
  double get diagnosticDb => _diagnosticDb;
  String get deviceName => _deviceName;
  bool get vbCableDetected => _vbCableDetected;
  bool get cableInputDetected => _cableInputDetected;
  bool get cableOutputDetected => _cableOutputDetected;
  bool get autoSwitchedDefaultMic => _autoSwitchedDefaultMic;
  String? get activeDefaultCaptureDevice => _activeDefaultCaptureDevice;
  String? get previousDefaultCaptureDevice => _previousDefaultCaptureDevice;
  String? get statusMessage => _statusMessage;
  bool get loopbackEnabled => _loopbackEnabled;
  bool get isLoopbackBusy => _loopbackBusy;
  String? get error => _error;

  @visibleForTesting
  void setLoopbackStateForTesting(bool enabled) {
    if (_loopbackEnabled == enabled) return;
    _loopbackEnabled = enabled;
    notifyListeners();
  }

  void _onConnectionChanged() {
    final online = connectionManager.status.isOnline;
    if (!online && (_active || _connecting)) {
      stop();
    } else if (online && !_lastOnline) {
      unawaited(refreshStatus());
    }
    _lastOnline = online;
  }

  Future<void> refreshStatus() async {
    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;
    if (baseUrl == null || creds == null || !connectionManager.status.isOnline) {
      return;
    }
    try {
      final json = await connectionManager.apiClient.signedGet(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/media/mic/status',
        creds: creds,
      );
      bool changed = false;
      if (json.containsKey('loopbackEnabled')) {
        final next = json['loopbackEnabled'] == true;
        if (next != _loopbackEnabled) {
          _loopbackEnabled = next;
          changed = true;
        }
      }
      if (json.containsKey('vbCableDetected')) {
        final next = json['vbCableDetected'] == true;
        if (next != _vbCableDetected) {
          _vbCableDetected = next;
          changed = true;
        }
      }
      if (json.containsKey('cableInputDetected')) {
        final next = json['cableInputDetected'] == true;
        if (next != _cableInputDetected) {
          _cableInputDetected = next;
          changed = true;
        }
      }
      if (json.containsKey('cableOutputDetected')) {
        final next = json['cableOutputDetected'] == true;
        if (next != _cableOutputDetected) {
          _cableOutputDetected = next;
          changed = true;
        }
      }
      if (json.containsKey('autoSwitchedDefaultMic')) {
        final next = json['autoSwitchedDefaultMic'] == true;
        if (next != _autoSwitchedDefaultMic) {
          _autoSwitchedDefaultMic = next;
          changed = true;
        }
      }
      if (json.containsKey('activeDefaultCaptureDevice')) {
        final next = json['activeDefaultCaptureDevice']?.toString().trim();
        if (next != _activeDefaultCaptureDevice) {
          _activeDefaultCaptureDevice = (next != null && next.isNotEmpty) ? next : null;
          changed = true;
        }
      }
      if (json.containsKey('previousDefaultCaptureDevice')) {
        final next = json['previousDefaultCaptureDevice']?.toString().trim();
        if (next != _previousDefaultCaptureDevice) {
          _previousDefaultCaptureDevice = (next != null && next.isNotEmpty) ? next : null;
          changed = true;
        }
      }
      if (json.containsKey('statusMessage')) {
        final next = json['statusMessage']?.toString().trim();
        if (next != _statusMessage) {
          _statusMessage = (next != null && next.isNotEmpty) ? next : null;
          changed = true;
        }
      }
      final rawDevice = (json['selectedDeviceName'] ?? json['deviceName'] ?? '').toString().trim();
      if (rawDevice.isNotEmpty && rawDevice != _deviceName) {
        _deviceName = rawDevice;
        changed = true;
      }
      if (changed) notifyListeners();
    } catch (_) {}
  }

  /// Polls `/api/v1/media/mic/diagnostic` on demand while Settings Live Mic Diagnostic is open
  /// (0% idle CPU when Settings is closed).
  Future<void> pollLiveDiagnostic() async {
    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;
    if (baseUrl == null || creds == null || !connectionManager.status.isOnline) {
      return;
    }
    try {
      final json = await connectionManager.apiClient.signedGet(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/media/mic/diagnostic',
        creds: creds,
      );
      if (json.containsKey('vbCableDetected')) {
        _vbCableDetected = json['vbCableDetected'] == true;
      }
      if (json.containsKey('cableInputDetected')) {
        _cableInputDetected = json['cableInputDetected'] == true;
      }
      if (json.containsKey('cableOutputDetected')) {
        _cableOutputDetected = json['cableOutputDetected'] == true;
      }
      if (json.containsKey('autoSwitchedDefaultMic')) {
        _autoSwitchedDefaultMic = json['autoSwitchedDefaultMic'] == true;
      }
      if (json.containsKey('loopbackEnabled')) {
        _loopbackEnabled = json['loopbackEnabled'] == true;
      }
      final cap = json['activeDefaultCaptureDevice']?.toString().trim();
      _activeDefaultCaptureDevice = (cap != null && cap.isNotEmpty) ? cap : null;
      final prevCap = json['previousDefaultCaptureDevice']?.toString().trim();
      _previousDefaultCaptureDevice = (prevCap != null && prevCap.isNotEmpty) ? prevCap : null;
      final msg = json['statusMessage']?.toString().trim();
      if (msg != null && msg.isNotEmpty) _statusMessage = msg;
      final rawLvl = json['liveLevel'];
      final rawDb = json['liveDb'];
      _diagnosticLevel = rawLvl is num ? rawLvl.toDouble().clamp(0.0, 1.0) : 0.0;
      _diagnosticDb = rawDb is num ? rawDb.toDouble().clamp(-60.0, 0.0) : -60.0;
      notifyListeners();
    } catch (_) {}
  }

  Future<bool> setLoopback(bool enabled) async {
    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;
    final prev = _loopbackEnabled;

    if (!connectionManager.status.isOnline || baseUrl == null || creds == null) {
      _error = 'PC harus online untuk mengubah loopback mikrofon.';
      notifyListeners();
      return false;
    }

    _loopbackEnabled = enabled;
    _loopbackBusy = true;
    _error = null;
    notifyListeners();

    bool wsSent = false;
    final s = _socket;
    if (_active && s != null && s.readyState == WebSocket.open) {
      try {
        s.add(jsonEncode({'type': 'set_loopback', 'enabled': enabled}));
        wsSent = true;
      } catch (_) {}
    }

    bool restOk = false;
    try {
      final json = await connectionManager.apiClient.signedPost(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/media/mic/loopback',
        creds: creds,
        payload: {'enabled': enabled},
      );
      if (json.containsKey('loopbackEnabled')) {
        _loopbackEnabled = json['loopbackEnabled'] == true;
      }
      if (json.containsKey('vbCableDetected')) {
        _vbCableDetected = json['vbCableDetected'] == true;
      }
      restOk = json['ok'] != false;
    } catch (_) {
      restOk = false;
    }

    _loopbackBusy = false;
    if (!wsSent && !restOk) {
      _loopbackEnabled = prev;
      _error = 'Gagal mengubah loopback mikrofon.';
      notifyListeners();
      return false;
    }

    notifyListeners();
    return true;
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

      final started = await NativeMediaBridge.startPhoneMicCapture(
        sampleRate: phoneMicSampleRate,
      );
      if (!started) {
        _error = 'Izin mikrofon diperlukan. Beri izin lalu tap lagi.';
        await stop(clearError: false);
        return false;
      }

      // Query the actual AudioRecord rate (48kHz or safe 16kHz hardware fallback)
      // BEFORE opening /ws/mic/ingest so Windows PhoneMicService matches it 1:1.
      final actualRate = await NativeMediaBridge.getPhoneMicSampleRate(
        fallback: phoneMicSampleRate,
      );
      final path = buildMicIngestPath(actualRate);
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
              if (map is Map<String, dynamic>) {
                final type = (map['type'] ?? '').toString();
                if (type == 'mic_ready' ||
                    type == 'mic_status' ||
                    type == 'loopback_updated') {
                  if (map['deviceName'] != null) {
                    final name = map['deviceName'].toString().trim();
                    if (name.isNotEmpty) _deviceName = name;
                  }
                  if (map.containsKey('vbCableDetected')) {
                    _vbCableDetected = map['vbCableDetected'] == true;
                  }
                  if (map.containsKey('cableInputDetected')) {
                    _cableInputDetected = map['cableInputDetected'] == true;
                  }
                  if (map.containsKey('cableOutputDetected')) {
                    _cableOutputDetected = map['cableOutputDetected'] == true;
                  }
                  if (map.containsKey('autoSwitchedDefaultMic')) {
                    _autoSwitchedDefaultMic = map['autoSwitchedDefaultMic'] == true;
                  }
                  if (map.containsKey('activeDefaultCaptureDevice')) {
                    final s = map['activeDefaultCaptureDevice']?.toString().trim();
                    _activeDefaultCaptureDevice = (s != null && s.isNotEmpty) ? s : null;
                  }
                  if (map.containsKey('previousDefaultCaptureDevice')) {
                    final s = map['previousDefaultCaptureDevice']?.toString().trim();
                    _previousDefaultCaptureDevice = (s != null && s.isNotEmpty) ? s : null;
                  }
                  if (map.containsKey('statusMessage')) {
                    final s = map['statusMessage']?.toString().trim();
                    _statusMessage = (s != null && s.isNotEmpty) ? s : null;
                  }
                  if (map.containsKey('loopbackEnabled')) {
                    _loopbackEnabled = map['loopbackEnabled'] == true;
                  }
                  notifyListeners();
                }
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

      _active = true;
      _connecting = false;
      notifyListeners();
      unawaited(refreshStatus());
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
