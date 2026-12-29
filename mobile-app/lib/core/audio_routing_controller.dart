import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/deck_models.dart';
import 'connection_manager.dart';
import 'native_media_bridge.dart';

enum AudioRoutingMode {
  pc,
  phone,
  both,
}

extension AudioRoutingModeExt on AudioRoutingMode {
  String get wireValue => switch (this) {
        AudioRoutingMode.pc => 'pc',
        AudioRoutingMode.phone => 'phone',
        AudioRoutingMode.both => 'both',
      };

  String get shortLabel => switch (this) {
        AudioRoutingMode.pc => 'Laptop',
        AudioRoutingMode.phone => 'HP',
        AudioRoutingMode.both => 'Keduanya',
      };

  String get description => switch (this) {
        AudioRoutingMode.pc => 'Audio hanya di speaker PC',
        AudioRoutingMode.phone => 'Stream ke HP · Speaker PC auto-mute',
        AudioRoutingMode.both => 'Stream ke HP · Speaker PC tetap aktif',
      };

  static AudioRoutingMode parse(String? raw) => switch ((raw ?? '').trim().toLowerCase()) {
        'phone' || 'hp' => AudioRoutingMode.phone,
        'both' || 'all' => AudioRoutingMode.both,
        _ => AudioRoutingMode.pc,
      };
}

/// App-wide controller for 3-mode Windows -> Android audio routing (/ws/audio + native AudioTrack).
/// Automatically stops playback & cleans up on PC disconnect or when switching back to PC Only.
class AudioRoutingController extends ChangeNotifier {
  final ConnectionManager connectionManager;

  AudioRoutingMode _mode = AudioRoutingMode.pc;
  bool _isStreaming = false;
  bool _busy = false;
  bool _disposed = false;
  String? _lastError;

  WebSocketChannel? _ws;
  StreamSubscription? _wsSub;
  bool _audioTrackActive = false;
  bool _awaitingAudioConfig = false;
  bool _startingAudioTrack = false;
  int _socketGen = 0;
  int? _activeSampleRate;
  int? _activeChannels;
  String _activeEncoding = 'pcm16';
  bool _opusFallbackRetried = false;

  AudioRoutingController(this.connectionManager) {
    connectionManager.addListener(_onConnectionChanged);
  }

  AudioRoutingMode get mode => _mode;
  bool get isStreaming => _isStreaming;
  bool get isBusy => _busy;
  String? get lastError => _lastError;
  String get activeEncoding => _activeEncoding;
  String get activeTransport =>
      connectionManager.status.mode == TransportMode.usb ? 'usb' : 'lan';

  static String buildAudioWsPath({
    required AudioRoutingMode mode,
    required bool requestOpus,
    required String transport,
  }) {
    final normalizedTransport =
        transport.trim().toLowerCase() == 'usb' ? 'usb' : 'lan';
    return requestOpus
        ? '/ws/audio?mode=${mode.wireValue}&codec=opus&bitrate=96&transport=$normalizedTransport'
        : '/ws/audio?mode=${mode.wireValue}&transport=$normalizedTransport';
  }

  void _onConnectionChanged() {
    if (!connectionManager.status.isOnline && (_mode != AudioRoutingMode.pc || _ws != null || _audioTrackActive)) {
      _stopLocalStream(resetModeToPc: true);
    }
  }

  Future<void> syncFromServer() async {
    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;
    if (baseUrl == null || creds == null || !connectionManager.status.isOnline) return;
    try {
      final json = await connectionManager.apiClient.signedGet(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/media/audio-routing',
        creds: creds,
      );
      final serverMode = AudioRoutingModeExt.parse(json['mode']?.toString());
      if (serverMode == AudioRoutingMode.pc && _mode != AudioRoutingMode.pc) {
        await _stopLocalStream(resetModeToPc: true);
      }
    } catch (_) {}
  }

  Future<void> setMode(AudioRoutingMode nextMode) async {
    if (_busy) return;
    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;

    if (nextMode == AudioRoutingMode.pc) {
      _busy = true;
      _lastError = null;
      notifyListeners();
      try {
        await _stopLocalStream(resetModeToPc: true);
        if (baseUrl != null && creds != null && connectionManager.status.isOnline) {
          await connectionManager.apiClient.signedPost(
            baseUrl: baseUrl,
            pathAndQuery: '/api/v1/media/audio-routing',
            creds: creds,
            payload: {'mode': 'pc'},
          );
        }
      } catch (e) {
        _lastError = e.toString();
      } finally {
        _busy = false;
        notifyListeners();
      }
      return;
    }

    if (baseUrl == null || creds == null || !connectionManager.status.isOnline) {
      _lastError = 'PC sedang offline.';
      notifyListeners();
      return;
    }

    _busy = true;
    _lastError = null;
    notifyListeners();

    try {
      // If already streaming on /ws/audio, switch live between phone <-> both with zero audio gap
      if (_ws != null && _isStreaming) {
        _ws!.sink.add(jsonEncode({'type': 'set_mode', 'mode': nextMode.wireValue}));
        _mode = nextMode;
        _busy = false;
        notifyListeners();
        return;
      }

      await _stopLocalStream(resetModeToPc: false);
      _opusFallbackRetried = false;
      final opusSupported = await NativeMediaBridge.isOpusAudioSupported();
      await _openAudioSocket(
        baseUrl: baseUrl,
        creds: creds,
        nextMode: nextMode,
        requestOpus: opusSupported,
      );
    } catch (e) {
      _lastError = 'Gagal mulai audio stream: $e';
      await _stopLocalStream(resetModeToPc: true);
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> _openAudioSocket({
    required String baseUrl,
    required PairedHostCredentials creds,
    required AudioRoutingMode nextMode,
    required bool requestOpus,
  }) async {
    final transport = activeTransport;
    final pathAndQuery = buildAudioWsPath(
      mode: nextMode,
      requestOpus: requestOpus,
      transport: transport,
    );

    final ws = await connectionManager.apiClient.connectSignedSocket(
      baseUrl: baseUrl,
      pathAndQuery: pathAndQuery,
      creds: creds,
    );
    _attachAudioStream(
      stream: ws.stream,
      ws: ws,
      baseUrl: baseUrl,
      creds: creds,
      nextMode: nextMode,
      requestOpus: requestOpus,
      transport: transport,
    );
  }

  /// Attaches a raw audio WebSocket stream with strict `_awaitingAudioConfig` /
  /// `_startingAudioTrack` gating BEFORE `stream.listen(...)` so early binary Opus
  /// packets #1/#2 arriving before `await startAudioPlayback(encoding: 'opus')` finishes
  /// are safely dropped and NEVER overwrite the player with `pcm16`.
  void _attachAudioStream({
    required Stream<dynamic> stream,
    WebSocketChannel? ws,
    required String? baseUrl,
    required PairedHostCredentials? creds,
    required AudioRoutingMode nextMode,
    required bool requestOpus,
    String? transport,
  }) {
    final myGen = ++_socketGen;
    final effectiveTransport = transport ?? activeTransport;
    _ws = ws;
    _mode = nextMode;
    _isStreaming = true;
    _activeEncoding = requestOpus ? 'opus' : 'pcm16';
    _audioTrackActive = false;
    _awaitingAudioConfig = true;
    _startingAudioTrack = false;

    _wsSub = stream.listen(
      (event) async {
        if (_disposed || myGen != _socketGen) return;
        if (event is Uint8List || event is List<int>) {
          final bytes = event is Uint8List ? event : Uint8List.fromList(event as List<int>);
          if (bytes.isEmpty) return;
          // Gate: drop early binary packets until audio_config has finished initializing
          // the exact negotiated codec (prevents Opus packets from triggering pcm16 fallback!).
          if (_awaitingAudioConfig || _startingAudioTrack || !_audioTrackActive) {
            return;
          }
          NativeMediaBridge.enqueueAudioPcm(bytes);
        } else {
          try {
            final map = jsonDecode(event.toString());
            if (map is Map<String, dynamic>) {
              final type = map['type']?.toString();
              if (type == 'audio_config') {
                final sr = (map['sampleRate'] is int) ? map['sampleRate'] as int : 48000;
                final ch = (map['channels'] is int) ? map['channels'] as int : 2;
                final encRaw = (map['encoding'] ?? 'pcm16').toString().trim().toLowerCase();
                final enc = encRaw == 'opus' ? 'opus' : 'pcm16';

                final needsStart = !_audioTrackActive ||
                    _activeSampleRate != sr ||
                    _activeChannels != ch ||
                    _activeEncoding != enc;

                if (needsStart && !_startingAudioTrack) {
                  _startingAudioTrack = true;
                  _audioTrackActive = false;
                  _activeSampleRate = sr;
                  _activeChannels = ch;
                  _activeEncoding = enc;
                  bool started = false;
                  try {
                    started = await NativeMediaBridge.startAudioPlayback(
                      sampleRate: sr,
                      channels: ch,
                      encoding: enc,
                      transport: effectiveTransport,
                    );
                  } finally {
                    if (myGen == _socketGen) {
                      _startingAudioTrack = false;
                    }
                  }
                  if (_disposed || myGen != _socketGen) return;
                  if (!started &&
                      enc == 'opus' &&
                      !_opusFallbackRetried &&
                      baseUrl != null &&
                      creds != null) {
                    // Safe automatic fallback to PCM16 if Android Opus MediaCodec rejects config
                    _opusFallbackRetried = true;
                    await _stopLocalStream(resetModeToPc: false);
                    await _openAudioSocket(
                      baseUrl: baseUrl,
                      creds: creds,
                      nextMode: nextMode,
                      requestOpus: false,
                    );
                    return;
                  }
                  _audioTrackActive = started;
                  _awaitingAudioConfig = !started;
                } else if (!needsStart) {
                  _awaitingAudioConfig = false;
                }
                if (_disposed || myGen != _socketGen) return;
                _mode = AudioRoutingModeExt.parse(map['mode']?.toString());
                _isStreaming = true;
                notifyListeners();
              } else if (type == 'audio_mode') {
                final parsed = AudioRoutingModeExt.parse(map['mode']?.toString());
                _mode = parsed;
                if (parsed == AudioRoutingMode.pc) {
                  await _stopLocalStream(resetModeToPc: true);
                } else {
                  notifyListeners();
                }
              }
            }
          } catch (_) {}
        }
      },
      onError: (err) {
        if (myGen != _socketGen) return;
        _lastError = 'Stream audio terputus';
        _stopLocalStream(resetModeToPc: true);
      },
      onDone: () {
        if (myGen != _socketGen) return;
        _stopLocalStream(resetModeToPc: true);
      },
    );
  }

  /// Exposes stream attachment for deterministic unit testing of the Opus `audio_config` gate.
  @visibleForTesting
  void attachTestAudioStream(
    Stream<dynamic> stream, {
    AudioRoutingMode mode = AudioRoutingMode.phone,
    bool requestOpus = true,
    String? transportOverride,
  }) {
    _attachAudioStream(
      stream: stream,
      ws: null,
      baseUrl: null,
      creds: null,
      nextMode: mode,
      requestOpus: requestOpus,
      transport: transportOverride,
    );
  }

  Future<void> cycleMode() {
    final next = switch (_mode) {
      AudioRoutingMode.pc => AudioRoutingMode.phone,
      AudioRoutingMode.phone => AudioRoutingMode.both,
      AudioRoutingMode.both => AudioRoutingMode.pc,
    };
    return setMode(next);
  }

  Future<void> _stopLocalStream({required bool resetModeToPc}) async {
    _socketGen++;
    _awaitingAudioConfig = false;
    _startingAudioTrack = false;

    final sub = _wsSub;
    _wsSub = null;
    await sub?.cancel();

    final ws = _ws;
    _ws = null;
    if (ws != null) {
      try {
        await ws.sink.close();
      } catch (_) {}
    }

    if (_audioTrackActive) {
      _audioTrackActive = false;
      _activeSampleRate = null;
      _activeChannels = null;
      _activeEncoding = 'pcm16';
      await NativeMediaBridge.stopAudioPlayback();
    } else {
      _activeSampleRate = null;
      _activeChannels = null;
      _activeEncoding = 'pcm16';
    }

    _isStreaming = false;
    if (resetModeToPc) {
      _mode = AudioRoutingMode.pc;
    }
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    connectionManager.removeListener(_onConnectionChanged);
    _stopLocalStream(resetModeToPc: true);
    super.dispose();
  }
}
