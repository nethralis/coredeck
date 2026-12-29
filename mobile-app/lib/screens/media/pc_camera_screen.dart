import 'dart:async';
import 'dart:convert';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../core/connection_manager.dart';
import '../../core/phone_mic_controller.dart';
import '../../widgets/tactile_press.dart';

/// Sleek dark frosted glass Live Laptop Camera Viewer:
/// - Connects to HMAC-signed `WS /ws/pc-camera/stream` for real-time JPEG webcam frames
///   rendered with `gaplessPlayback: true`.
/// - Top frosted status bar: camera name, real-state live indicator dot, resolution/FPS, close button.
/// - Bottom frosted dock: `Photo` shutter (`POST /api/v1/media/pc-camera/photo`), `Record` toggle
///   (`POST /api/v1/media/pc-camera/record/start` / `stop`) with live `MM:SS` timer & pulsing red dot.
/// - Subtle saved-file confirmation pill (`Downloads\CoreDeck\...`). Zero emoji.
class PcCameraScreen extends StatefulWidget {
  final ConnectionManager connectionManager;
  final PhoneMicController? phoneMicController;

  const PcCameraScreen({
    super.key,
    required this.connectionManager,
    this.phoneMicController,
  });

  @override
  State<PcCameraScreen> createState() => _PcCameraScreenState();
}

class _PcCameraScreenState extends State<PcCameraScreen>
    with SingleTickerProviderStateMixin {
  static const Cubic _easeOut = Cubic(0.23, 1.0, 0.32, 1.0);
  static const Color _glassFill = Color.fromRGBO(16, 19, 26, 0.88);
  static const Color _emerald = Color(0xFF10B981);
  static const Color _recordRed = Color(0xFFEF4444);
  static const Color _amber = Color(0xFFF59E0B);

  WebSocketChannel? _ws;
  StreamSubscription<dynamic>? _wsSub;
  Uint8List? _currentFrame;

  String _cameraName = 'Laptop Camera';
  String _resolutionLabel = '';
  bool _connecting = true;
  bool _streaming = false;
  bool _cameraAvailable = true;
  String? _errorMessage;

  bool _takingPhoto = false;
  bool _recording = false;
  bool _recordBusy = false;
  bool _pttHolding = false;
  bool _pttOwnedMicSession = false;
  int _recordSeconds = 0;
  Timer? _recordTimer;
  Timer? _savedPillTimer;
  Timer? _flashTimer;
  bool _flashVisible = false;

  String? _savedConfirmation;
  bool _savedIsError = false;

  late final AnimationController _recordPulseCtrl;

  @override
  void initState() {
    super.initState();
    _recordPulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );
    widget.connectionManager.addListener(_onConnectionChanged);
    _initCamera();
  }

  @override
  void dispose() {
    widget.connectionManager.removeListener(_onConnectionChanged);
    _recordTimer?.cancel();
    _savedPillTimer?.cancel();
    _flashTimer?.cancel();
    _recordPulseCtrl.dispose();
    if (_recording) {
      unawaited(_stopRecordingSilently());
    }
    if (_pttOwnedMicSession && widget.phoneMicController != null) {
      unawaited(widget.phoneMicController!.stop());
    }
    _closeStream();
    super.dispose();
  }

  Future<void> _startPttMic() async {
    final mic = widget.phoneMicController;
    if (mic == null || _pttHolding || !widget.connectionManager.status.isOnline) return;
    HapticFeedback.mediumImpact();
    setState(() => _pttHolding = true);
    if (!mic.isActive) {
      _pttOwnedMicSession = true;
      final started = await mic.start();
      if (!started && mounted) {
        _pttOwnedMicSession = false;
        setState(() => _pttHolding = false);
        _showSavedPill(mic.error ?? 'Gagal mengaktifkan Push-to-Talk Mic.', isError: true);
      }
    } else {
      _pttOwnedMicSession = false;
    }
  }

  Future<void> _stopPttMic() async {
    if (!_pttHolding && !_pttOwnedMicSession) return;
    HapticFeedback.selectionClick();
    final shouldStop = _pttOwnedMicSession;
    _pttOwnedMicSession = false;
    if (mounted) {
      setState(() => _pttHolding = false);
    }
    if (shouldStop && widget.phoneMicController != null) {
      await widget.phoneMicController!.stop();
    }
  }

  void _onConnectionChanged() {
    if (!mounted) return;
    if (!widget.connectionManager.status.isOnline) {
      _closeStream();
      setState(() {
        _streaming = false;
        _connecting = false;
        _errorMessage = 'PC sedang offline. Hubungkan via USB atau LAN.';
      });
    } else if (!_streaming && !_connecting) {
      _initCamera();
    }
  }

  Future<void> _initCamera() async {
    final baseUrl = widget.connectionManager.status.activeBaseUrl;
    final creds = widget.connectionManager.credentials;
    if (baseUrl == null || creds == null || !widget.connectionManager.status.isOnline) {
      if (mounted) {
        setState(() {
          _connecting = false;
          _streaming = false;
          _errorMessage = 'PC sedang offline. Hubungkan via USB atau LAN.';
        });
      }
      return;
    }

    if (mounted) {
      setState(() {
        _connecting = true;
        _errorMessage = null;
      });
    }

    try {
      final status = await widget.connectionManager.apiClient.signedGet(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/media/pc-camera/status',
        creds: creds,
      );
      if (!mounted) return;
      _applyStatusMap(status);
      if (!_cameraAvailable) {
        setState(() {
          _connecting = false;
          _streaming = false;
          _errorMessage = (status['message'] ?? 'Kamera laptop tidak terdeteksi.')
              .toString()
              .trim();
        });
        return;
      }
    } catch (_) {
      // Proceed to stream attempt even if status probe failed transiently
    }

    await _connectStream();
  }

  void _applyStatusMap(Map<String, dynamic> map) {
    final rawName =
        (map['cameraName'] ?? map['deviceName'] ?? map['name'] ?? '').toString().trim();
    if (rawName.isNotEmpty) {
      _cameraName = rawName;
    }
    if (map.containsKey('available')) {
      _cameraAvailable = map['available'] != false;
    }
    final w = map['width'];
    final h = map['height'];
    if (w is num && h is num && w > 0 && h > 0) {
      _resolutionLabel = '${w.round()}x${h.round()}';
    } else if (map['resolution'] != null) {
      final r = map['resolution'].toString().trim();
      if (r.isNotEmpty) _resolutionLabel = r;
    }
    if (map.containsKey('recording') || map.containsKey('isRecording')) {
      final rec = map['recording'] == true || map['isRecording'] == true;
      _setRecordingVisualState(rec);
    }
  }

  Future<void> _connectStream() async {
    await _closeStream();
    final baseUrl = widget.connectionManager.status.activeBaseUrl;
    final creds = widget.connectionManager.credentials;
    if (baseUrl == null || creds == null || !widget.connectionManager.status.isOnline) {
      if (mounted) {
        setState(() {
          _connecting = false;
          _streaming = false;
          _errorMessage = 'PC sedang offline.';
        });
      }
      return;
    }

    try {
      final channel = await widget.connectionManager.apiClient.connectSignedSocket(
        baseUrl: baseUrl,
        pathAndQuery: '/ws/pc-camera/stream',
        creds: creds,
      );
      if (!mounted) {
        try {
          await channel.sink.close();
        } catch (_) {}
        return;
      }
      _ws = channel;
      _wsSub = channel.stream.listen(
        (event) {
          if (!mounted) return;
          if (event is Uint8List || event is List<int>) {
            final bytes = event is Uint8List
                ? event
                : Uint8List.fromList(event as List<int>);
            if (bytes.length < 4) return;
            setState(() {
              _currentFrame = bytes;
              _connecting = false;
              _streaming = true;
              _errorMessage = null;
            });
            return;
          }
          if (event is String) {
            try {
              final map = jsonDecode(event);
              if (map is Map<String, dynamic>) {
                final type = (map['type'] ?? '').toString().toLowerCase();
                if (type == 'error' || type == 'camera_error') {
                  final msg = (map['message'] ?? 'Stream kamera bermasalah.').toString();
                  setState(() {
                    _connecting = false;
                    _streaming = false;
                    _errorMessage = msg;
                  });
                } else {
                  setState(() => _applyStatusMap(map));
                }
              }
            } catch (_) {}
          }
        },
        onError: (_) {
          if (!mounted) return;
          setState(() {
            _connecting = false;
            _streaming = false;
            _errorMessage = 'Koneksi stream kamera terputus.';
          });
        },
        onDone: () {
          if (!mounted) return;
          setState(() {
            _connecting = false;
            _streaming = false;
            _errorMessage ??= 'Stream kamera dihentikan.';
          });
        },
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _connecting = false;
        _streaming = false;
        _errorMessage = 'Gagal membuka stream kamera laptop.';
      });
    }
  }

  Future<void> _closeStream() async {
    await _wsSub?.cancel();
    _wsSub = null;
    final ws = _ws;
    _ws = null;
    if (ws != null) {
      try {
        await ws.sink.close();
      } catch (_) {}
    }
  }

  void _setRecordingVisualState(bool active) {
    if (_recording == active) return;
    _recording = active;
    if (active) {
      _recordSeconds = 0;
      _recordPulseCtrl.repeat(reverse: true);
      _recordTimer?.cancel();
      _recordTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted || !_recording) return;
        setState(() => _recordSeconds++);
      });
    } else {
      _recordTimer?.cancel();
      _recordTimer = null;
      _recordPulseCtrl.stop();
      _recordPulseCtrl.value = 0.0;
    }
  }

  void _showSavedPill(String text, {bool isError = false}) {
    _savedPillTimer?.cancel();
    if (!mounted) return;
    setState(() {
      _savedConfirmation = text;
      _savedIsError = isError;
    });
    _savedPillTimer = Timer(const Duration(milliseconds: 3400), () {
      if (mounted) {
        setState(() => _savedConfirmation = null);
      }
    });
  }

  static String _formatSavedPath(Map<String, dynamic> json, String fallbackFile) {
    final rawPath = (json['path'] ?? '').toString().trim();
    final fileName = (json['fileName'] ?? fallbackFile).toString().trim();
    if (rawPath.isNotEmpty) {
      final lower = rawPath.toLowerCase();
      final dlIdx = lower.indexOf('downloads\\coredeck');
      if (dlIdx >= 0) {
        return rawPath.substring(dlIdx);
      }
      final dlIdxSlash = lower.indexOf('downloads/coredeck');
      if (dlIdxSlash >= 0) {
        return rawPath.substring(dlIdxSlash).replaceAll('/', '\\');
      }
    }
    return fileName.isNotEmpty ? 'Downloads\\CoreDeck\\$fileName' : 'Downloads\\CoreDeck';
  }

  static String _formatTimer(int totalSeconds) {
    final safe = totalSeconds < 0 ? 0 : totalSeconds;
    final mm = (safe ~/ 60).toString().padLeft(2, '0');
    final ss = (safe % 60).toString().padLeft(2, '0');
    return '$mm:$ss';
  }

  Future<void> _capturePhoto() async {
    if (_takingPhoto) return;
    final baseUrl = widget.connectionManager.status.activeBaseUrl;
    final creds = widget.connectionManager.credentials;
    if (baseUrl == null || creds == null || !widget.connectionManager.status.isOnline) {
      _showSavedPill('PC sedang offline.', isError: true);
      return;
    }

    HapticFeedback.mediumImpact();
    _flashTimer?.cancel();
    setState(() {
      _takingPhoto = true;
      _flashVisible = true;
    });
    _flashTimer = Timer(const Duration(milliseconds: 110), () {
      if (mounted) setState(() => _flashVisible = false);
    });

    try {
      final res = await widget.connectionManager.apiClient.signedPost(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/media/pc-camera/photo',
        creds: creds,
        payload: const {},
        timeout: const Duration(seconds: 10),
      );
      if (!mounted) return;
      if (res['ok'] == true) {
        final savedLabel = _formatSavedPath(res, 'photo.jpg');
        _showSavedPill(savedLabel);
      } else {
        final msg = (res['message'] ?? 'Gagal mengambil foto.').toString();
        _showSavedPill(msg, isError: true);
      }
    } catch (_) {
      if (mounted) {
        _showSavedPill('Gagal menyimpan foto dari kamera PC.', isError: true);
      }
    } finally {
      if (mounted) setState(() => _takingPhoto = false);
    }
  }

  Future<void> _toggleRecord() async {
    if (_recordBusy) return;
    final baseUrl = widget.connectionManager.status.activeBaseUrl;
    final creds = widget.connectionManager.credentials;
    if (baseUrl == null || creds == null || !widget.connectionManager.status.isOnline) {
      _showSavedPill('PC sedang offline.', isError: true);
      return;
    }

    HapticFeedback.mediumImpact();
    final starting = !_recording;
    setState(() => _recordBusy = true);

    try {
      final endpoint = starting
          ? '/api/v1/media/pc-camera/record/start'
          : '/api/v1/media/pc-camera/record/stop';
      final res = await widget.connectionManager.apiClient.signedPost(
        baseUrl: baseUrl,
        pathAndQuery: endpoint,
        creds: creds,
        payload: const {},
        timeout: const Duration(seconds: 15),
      );
      if (!mounted) return;
      if (res['ok'] == true) {
        setState(() => _setRecordingVisualState(starting));
        if (!starting) {
          final savedLabel = _formatSavedPath(res, 'recording.mp4');
          _showSavedPill(savedLabel);
        }
      } else {
        final msg = (res['message'] ??
                (starting ? 'Gagal memulai rekaman.' : 'Gagal menghentikan rekaman.'))
            .toString();
        _showSavedPill(msg, isError: true);
      }
    } catch (_) {
      if (mounted) {
        _showSavedPill(
          starting ? 'Gagal memulai rekaman video.' : 'Gagal menyimpan rekaman video.',
          isError: true,
        );
      }
    } finally {
      if (mounted) setState(() => _recordBusy = false);
    }
  }

  Future<void> _stopRecordingSilently() async {
    final baseUrl = widget.connectionManager.status.activeBaseUrl;
    final creds = widget.connectionManager.credentials;
    if (baseUrl == null || creds == null) return;
    try {
      await widget.connectionManager.apiClient.signedPost(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/media/pc-camera/record/stop',
        creds: creds,
        payload: const {},
      );
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final online = widget.connectionManager.status.isOnline;

    final Color statusDotColor = _recording
        ? _recordRed
        : (_streaming
            ? _emerald
            : (_connecting ? _amber : const Color(0xFF64748B)));
    final String statusText = _recording
        ? 'REC ${_formatTimer(_recordSeconds)}'
        : (_streaming
            ? (_resolutionLabel.isNotEmpty ? _resolutionLabel : 'Live')
            : (_connecting ? 'Menghubungkan...' : (online ? 'Siap' : 'Offline')));

    return Scaffold(
      backgroundColor: const Color(0xFF05070B),
      body: Stack(
        fit: StackFit.expand,
        children: [
          // 1. Live Laptop Camera Video Viewport
          Positioned.fill(
            child: _currentFrame != null
                ? Image.memory(
                    _currentFrame!,
                    fit: BoxFit.contain,
                    gaplessPlayback: true,
                    filterQuality: FilterQuality.medium,
                  )
                : _buildEmptyViewportState(),
          ),

          // 2. Subtle Shutter Flash Feedback (110ms)
          Positioned.fill(
            child: IgnorePointer(
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 110),
                curve: _easeOut,
                opacity: _flashVisible ? 0.35 : 0.0,
                child: const ColoredBox(color: Colors.white),
              ),
            ),
          ),

          // 3. Top Dark Frosted Status Bar
          Positioned(
            top: mq.padding.top + 12,
            left: mq.padding.left + 14,
            right: mq.padding.right + 14,
            child: RepaintBoundary(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(18),
                child: BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
                    decoration: BoxDecoration(
                      color: _glassFill,
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: 0.14),
                        width: 1,
                      ),
                    ),
                    child: Row(
                      children: [
                        AnimatedBuilder(
                          animation: _recordPulseCtrl,
                          builder: (_, __) {
                            final pulseAlpha = _recording
                                ? (0.35 + 0.65 * _recordPulseCtrl.value)
                                : 1.0;
                            return Container(
                              width: 8,
                              height: 8,
                              decoration: BoxDecoration(
                                color: statusDotColor.withValues(alpha: pulseAlpha),
                                shape: BoxShape.circle,
                              ),
                            );
                          },
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                _cameraName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Color(0xFFF8FAFC),
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              Text(
                                statusText,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: _recording
                                      ? const Color(0xFFFCA5A5)
                                      : const Color(0xFF94A3B8),
                                  fontSize: 11,
                                  fontFamily: _recording ? 'monospace' : null,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Tooltip(
                          message: 'Tutup',
                          child: TactilePress(
                            pressedScale: 0.92,
                            haptic: TactileHaptic.selection,
                            onTap: () => Navigator.of(context).pop(),
                            child: Container(
                              width: 38,
                              height: 38,
                              decoration: BoxDecoration(
                                color: Colors.white.withValues(alpha: 0.08),
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: Colors.white.withValues(alpha: 0.12),
                                ),
                              ),
                              child: const Icon(
                                Icons.close_rounded,
                                size: 19,
                                color: Color(0xFFE2E8F0),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),

          // 4. Subtle Saved-File Confirmation Pill (Downloads\CoreDeck\...)
          Positioned(
            left: mq.padding.left + 20,
            right: mq.padding.right + 20,
            bottom: mq.padding.bottom + 114,
            child: IgnorePointer(
              child: Center(
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 180),
                  switchInCurve: _easeOut,
                  switchOutCurve: _easeOut,
                  transitionBuilder: (child, anim) {
                    return FadeTransition(
                      opacity: anim,
                      child: ScaleTransition(
                        scale: Tween<double>(begin: 0.95, end: 1.0).animate(anim),
                        child: child,
                      ),
                    );
                  },
                  child: _savedConfirmation == null
                      ? const SizedBox.shrink()
                      : RepaintBoundary(
                          key: ValueKey<String>(_savedConfirmation!),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(999),
                            child: BackdropFilter(
                              filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: _glassFill,
                                  borderRadius: BorderRadius.circular(999),
                                  border: Border.all(
                                    color: (_savedIsError ? _recordRed : _emerald)
                                        .withValues(alpha: 0.45),
                                    width: 1,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      _savedIsError
                                          ? Icons.error_outline_rounded
                                          : Icons.check_circle_outline_rounded,
                                      size: 15,
                                      color: _savedIsError ? _recordRed : _emerald,
                                    ),
                                    const SizedBox(width: 8),
                                    Flexible(
                                      child: Text(
                                        _savedConfirmation!,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          color: Color(0xFFF1F5F9),
                                          fontSize: 12,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                ),
              ),
            ),
          ),

          // 5. Bottom Dark Frosted Control Dock (Reconnect / Photo Shutter / Record)
          Positioned(
            left: mq.padding.left + 16,
            right: mq.padding.right + 16,
            bottom: mq.padding.bottom + 18,
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 380),
                child: RepaintBoundary(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(24),
                    child: BackdropFilter(
                      filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 12,
                        ),
                        decoration: BoxDecoration(
                          color: _glassFill,
                          borderRadius: BorderRadius.circular(24),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.14),
                            width: 1,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.55),
                              blurRadius: 24,
                              offset: const Offset(0, 10),
                            ),
                          ],
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            // Reconnect button
                            Tooltip(
                              message: 'Muat ulang stream',
                              child: TactilePress(
                                enabled: online && !_connecting,
                                pressedScale: 0.92,
                                haptic: TactileHaptic.selection,
                                onTap: _initCamera,
                                child: Container(
                                  width: 44,
                                  height: 44,
                                  decoration: BoxDecoration(
                                    color: Colors.white.withValues(alpha: 0.07),
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: Colors.white.withValues(alpha: 0.12),
                                    ),
                                  ),
                                  child: Icon(
                                    Icons.refresh_rounded,
                                    size: 20,
                                    color: online
                                        ? const Color(0xFFE2E8F0)
                                        : const Color(0xFF64748B),
                                  ),
                                ),
                              ),
                            ),

                            // Push-to-Talk Mic Button (hold to stream phone mic to PC / VB-Cable)
                            if (widget.phoneMicController != null)
                              AnimatedBuilder(
                                animation: widget.phoneMicController!,
                                builder: (_, __) {
                                  final mic = widget.phoneMicController!;
                                  final activePtt = _pttHolding || mic.isActive;
                                  return Tooltip(
                                    message: 'Tahan untuk Push-to-Talk Mic',
                                    child: Listener(
                                      key: const ValueKey('camera_ptt_mic_button'),
                                      behavior: HitTestBehavior.opaque,
                                      onPointerDown: online ? (_) => _startPttMic() : null,
                                      onPointerUp: (_) => _stopPttMic(),
                                      onPointerCancel: (_) => _stopPttMic(),
                                      child: AnimatedContainer(
                                        duration: const Duration(milliseconds: 140),
                                        curve: _easeOut,
                                        width: 46,
                                        height: 46,
                                        decoration: BoxDecoration(
                                          color: activePtt
                                              ? _emerald.withValues(alpha: 0.24)
                                              : Colors.white.withValues(alpha: 0.07),
                                          shape: BoxShape.circle,
                                          border: Border.all(
                                            color: activePtt
                                                ? _emerald.withValues(alpha: 0.85)
                                                : Colors.white.withValues(alpha: 0.12),
                                            width: activePtt ? 1.6 : 1.0,
                                          ),
                                          boxShadow: activePtt
                                              ? [
                                                  BoxShadow(
                                                    color: _emerald.withValues(alpha: 0.36),
                                                    blurRadius: 14,
                                                  ),
                                                ]
                                              : null,
                                        ),
                                        child: Icon(
                                          activePtt
                                              ? Icons.mic_rounded
                                              : Icons.mic_none_rounded,
                                          size: 21,
                                          color: activePtt
                                              ? _emerald
                                              : (online
                                                  ? const Color(0xFFE2E8F0)
                                                  : const Color(0xFF64748B)),
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              ),

                            // Primary Photo Shutter Button
                            Tooltip(
                              message: 'Ambil Foto',
                              child: TactilePress(
                                enabled: online && !_takingPhoto,
                                pressedScale: 0.92,
                                haptic: TactileHaptic.none,
                                onTap: _capturePhoto,
                                child: Container(
                                  width: 62,
                                  height: 62,
                                  padding: const EdgeInsets.all(4),
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: Colors.white.withValues(
                                        alpha: online ? 0.92 : 0.35,
                                      ),
                                      width: 2.5,
                                    ),
                                  ),
                                  child: Container(
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: _takingPhoto
                                          ? _emerald.withValues(alpha: 0.75)
                                          : Colors.white.withValues(
                                              alpha: online ? 0.95 : 0.25,
                                            ),
                                    ),
                                    child: _takingPhoto
                                        ? const Center(
                                            child: SizedBox(
                                              width: 18,
                                              height: 18,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                                color: Color(0xFF05070B),
                                              ),
                                            ),
                                          )
                                        : const Icon(
                                            Icons.camera_alt_rounded,
                                            size: 24,
                                            color: Color(0xFF0A0E16),
                                          ),
                                  ),
                                ),
                              ),
                            ),

                            // Record Toggle Button with live MM:SS timer & pulsing red dot
                            TactilePress(
                              enabled: online && !_recordBusy,
                              pressedScale: 0.95,
                              haptic: TactileHaptic.none,
                              onTap: _toggleRecord,
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 180),
                                curve: _easeOut,
                                height: 44,
                                padding: const EdgeInsets.symmetric(horizontal: 14),
                                decoration: BoxDecoration(
                                  color: _recording
                                      ? _recordRed.withValues(alpha: 0.20)
                                      : Colors.white.withValues(alpha: 0.08),
                                  borderRadius: BorderRadius.circular(999),
                                  border: Border.all(
                                    color: _recording
                                        ? _recordRed.withValues(alpha: 0.72)
                                        : Colors.white.withValues(alpha: 0.14),
                                    width: 1,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (_recordBusy)
                                      const SizedBox(
                                        width: 14,
                                        height: 14,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 1.8,
                                          color: Colors.white,
                                        ),
                                      )
                                    else if (_recording)
                                      AnimatedBuilder(
                                        animation: _recordPulseCtrl,
                                        builder: (_, __) => Container(
                                          width: 8,
                                          height: 8,
                                          decoration: BoxDecoration(
                                            color: _recordRed.withValues(
                                              alpha: 0.4 + 0.6 * _recordPulseCtrl.value,
                                            ),
                                            shape: BoxShape.circle,
                                          ),
                                        ),
                                      )
                                    else
                                      Container(
                                        width: 9,
                                        height: 9,
                                        decoration: const BoxDecoration(
                                          color: _recordRed,
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                    const SizedBox(width: 8),
                                    Text(
                                      _recording
                                          ? _formatTimer(_recordSeconds)
                                          : 'Record',
                                      style: TextStyle(
                                        color: _recording
                                            ? const Color(0xFFFCA5A5)
                                            : const Color(0xFFF1F5F9),
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w600,
                                        fontFamily: _recording ? 'monospace' : null,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyViewportState() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 28),
        child: RepaintBoundary(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(18),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 20),
                decoration: BoxDecoration(
                  color: _glassFill,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.12),
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_connecting) ...[
                      const SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.2,
                          color: _emerald,
                        ),
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        'Membuka kamera laptop...',
                        style: TextStyle(
                          color: Color(0xFFE2E8F0),
                          fontSize: 13.5,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ] else ...[
                      const Icon(
                        Icons.videocam_off_outlined,
                        size: 30,
                        color: Color(0xFF94A3B8),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        _errorMessage ?? 'Kamera laptop tidak tersedia.',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Color(0xFFE2E8F0),
                          fontSize: 13,
                          height: 1.4,
                        ),
                      ),
                      const SizedBox(height: 14),
                      FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: _emerald,
                          foregroundColor: const Color(0xFF05070B),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 18,
                            vertical: 10,
                          ),
                        ),
                        onPressed: _initCamera,
                        child: const Text(
                          'Coba lagi',
                          style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
