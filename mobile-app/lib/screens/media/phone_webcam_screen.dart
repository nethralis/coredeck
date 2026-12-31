import 'dart:async';
import 'dart:convert';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../core/connection_manager.dart';
import '../../core/media_service.dart';
import '../../theme/coredeck_theme.dart';
import '../../widgets/glass_surface.dart';

class PhoneWebcamScreen extends StatefulWidget {
  final ConnectionManager connectionManager;

  const PhoneWebcamScreen({super.key, required this.connectionManager});

  @override
  State<PhoneWebcamScreen> createState() => _PhoneWebcamScreenState();
}

class _PhoneWebcamScreenState extends State<PhoneWebcamScreen> {
  late final MediaService _mediaService;
  List<CameraDescription> _cameras = const [];
  int _cameraIdx = 0;
  CameraController? _controller;
  WebSocketChannel? _ws;
  StreamSubscription? _wsSub;

  bool _initializing = true;
  bool _isStreaming = false;
  bool _encodingFrame = false;
  DateTime _lastSent = DateTime.fromMillisecondsSinceEpoch(0);
  int _framesSent = 0;
  String? _obsViewerUrl;
  String? _error;

  @override
  void initState() {
    super.initState();
    _mediaService = MediaService(widget.connectionManager);
    _initCamera();
  }

  @override
  void dispose() {
    _stopStreaming();
    _controller?.dispose();
    super.dispose();
  }

  Future<void> _initCamera() async {
    setState(() {
      _initializing = true;
      _error = null;
    });
    try {
      if (_cameras.isEmpty) {
        _cameras = await availableCameras();
      }
      if (_cameras.isEmpty) {
        setState(() {
          _error = 'Kamera tidak ditemukan di perangkat ini.';
          _initializing = false;
        });
        return;
      }

      await _controller?.dispose();
      final ctrl = CameraController(
        _cameras[_cameraIdx % _cameras.length],
        ResolutionPreset.medium,
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.yuv420,
      );
      await ctrl.initialize();
      if (!mounted) {
        await ctrl.dispose();
        return;
      }
      setState(() {
        _controller = ctrl;
        _initializing = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Gagal inisialisasi kamera: $e';
        _initializing = false;
      });
    }
  }

  Future<void> _flipCamera() async {
    if (_cameras.length < 2) return;
    HapticFeedback.selectionClick();
    final wasStreaming = _isStreaming;
    if (wasStreaming) await _stopStreaming();
    _cameraIdx = (_cameraIdx + 1) % _cameras.length;
    await _initCamera();
    if (wasStreaming && mounted) await _startStreaming();
  }

  Future<void> _startStreaming() async {
    final ctrl = _controller;
    if (ctrl == null || !ctrl.value.isInitialized) return;
    HapticFeedback.mediumImpact();

    try {
      final ws = await _mediaService.connectWebcamIngest();
      _ws = ws;
      _framesSent = 0;

      _wsSub = ws.stream.listen(
        (msg) {
          try {
            final map = jsonDecode(msg.toString());
            if (map is Map<String, dynamic> && map['type'] == 'webcam_ready') {
              if (mounted) {
                setState(() => _obsViewerUrl = map['viewerUrl']?.toString());
              }
            }
          } catch (_) {}
        },
        onError: (_) => _stopStreaming(),
        onDone: () => _stopStreaming(),
      );

      await ctrl.startImageStream(_onCameraFrame);
      if (mounted) {
        setState(() {
          _isStreaming = true;
          _error = null;
        });
      }
    } catch (e) {
      await _stopStreaming();
      if (mounted) setState(() => _error = 'Gagal mulai stream ke PC: $e');
    }
  }

  void _onCameraFrame(CameraImage cameraImage) {
    if (!_isStreaming || _encodingFrame || _ws == null) return;
    final now = DateTime.now();
    // Cap at ~15 FPS for smooth, cool streaming over LAN/USB
    if (now.difference(_lastSent).inMilliseconds < 66) return;

    _encodingFrame = true;
    _lastSent = now;

    try {
      final jpegBytes = _encodeCameraImageToJpeg(cameraImage);
      if (jpegBytes != null && _isStreaming && _ws != null) {
        _ws!.sink.add(jpegBytes);
        _framesSent++;
      }
    } catch (_) {
      // Skip malformed frame safely.
    } finally {
      _encodingFrame = false;
    }
  }

  Uint8List? _encodeCameraImageToJpeg(CameraImage image) {
    if (image.planes.isEmpty) return null;

    // Direct JPEG plane if camera driver provides it
    if (image.format.group == ImageFormatGroup.jpeg && image.planes.length == 1) {
      return image.planes[0].bytes;
    }

    // Fast YUV420 -> RGB (downsampled 2x if > 640px wide) -> JPEG
    if (image.planes.length >= 3) {
      final srcW = image.width;
      final srcH = image.height;
      final step = srcW > 640 ? 2 : 1;
      final outW = srcW ~/ step;
      final outH = srcH ~/ step;

      final yPlane = image.planes[0];
      final uPlane = image.planes[1];
      final vPlane = image.planes[2];
      final uvPixelStride = uPlane.bytesPerPixel ?? 1;

      final outImg = img.Image(width: outW, height: outH);
      for (int y = 0; y < outH; y++) {
        final sy = y * step;
        final yRow = sy * yPlane.bytesPerRow;
        final uvRow = (sy >> 1) * uPlane.bytesPerRow;
        for (int x = 0; x < outW; x++) {
          final sx = x * step;
          final yp = yPlane.bytes[yRow + sx];
          final uvIdx = uvRow + (sx >> 1) * uvPixelStride;
          final up = uPlane.bytes[uvIdx] - 128;
          final vp = vPlane.bytes[uvIdx] - 128;

          final r = (yp + (1.370705 * vp)).round().clamp(0, 255);
          final g = (yp - (0.337633 * up) - (0.698001 * vp)).round().clamp(0, 255);
          final b = (yp + (1.732446 * up)).round().clamp(0, 255);
          outImg.setPixelRgb(x, y, r, g, b);
        }
      }

      return Uint8List.fromList(img.encodeJpg(outImg, quality: 72));
    }

    return null;
  }

  Future<void> _stopStreaming() async {
    try {
      if (_controller != null && _controller!.value.isStreamingImages) {
        await _controller!.stopImageStream();
      }
    } catch (_) {}

    await _wsSub?.cancel();
    _wsSub = null;
    try {
      await _ws?.sink.close();
    } catch (_) {}
    _ws = null;

    if (mounted) {
      setState(() {
        _isStreaming = false;
        _obsViewerUrl = null;
      });
    }
  }

  Future<void> _launchObsOnPc() async {
    HapticFeedback.selectionClick();
    try {
      final msg = await _mediaService.launchObsStudio();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Gagal: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final ctrl = _controller;

    return Scaffold(
      backgroundColor: CoreDeckTheme.charcoalBg,
      appBar: AppBar(
        backgroundColor: CoreDeckTheme.charcoalBg,
        foregroundColor: CoreDeckTheme.charcoalText,
        title: const Text(
          'Phone Webcam (OBS Bridge)',
          style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16.5),
        ),
        actions: [
          IconButton(
            tooltip: 'Ganti Kamera',
            onPressed: _cameras.length > 1 ? _flipCamera : null,
            icon: const Icon(Icons.cameraswitch_rounded),
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: Container(
              color: CoreDeckTheme.charcoalBezelWell,
              width: double.infinity,
              child: _initializing
                  ? Center(child: CircularProgressIndicator(color: accent))
                  : (_error != null || ctrl == null || !ctrl.value.isInitialized)
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(20),
                            child: Text(
                              _error ?? 'Kamera belum siap.',
                              textAlign: TextAlign.center,
                              style: const TextStyle(color: CoreDeckTheme.charcoalMuted),
                            ),
                          ),
                        )
                      : Center(child: CameraPreview(ctrl)),
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
              child: GlassSurface(
                enableBlur: false,
                borderRadius: BorderRadius.circular(20),
                padding: const EdgeInsets.all(14),
                highlightColor: _isStreaming ? QoveSemanticColors.good : null,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_obsViewerUrl != null) ...[
                      Row(
                        children: [
                          const Icon(
                            Icons.videocam_rounded,
                            color: QoveSemanticColors.good,
                            size: 18,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              'Streaming aktif ($_framesSent frame) · URL OBS siap (klik kanan Tray > Copy OBS URL)',
                              style: const TextStyle(
                                fontSize: 12,
                                color: QoveSemanticColors.good,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      GestureDetector(
                        onTap: () {
                          HapticFeedback.selectionClick();
                          Clipboard.setData(ClipboardData(text: _obsViewerUrl!));
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('URL OBS disalin ke clipboard HP.')),
                          );
                        },
                        child: Text(
                          _obsViewerUrl!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 11,
                            color: CoreDeckTheme.charcoalMuted,
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                    ],
                    Row(
                      children: [
                        Expanded(
                          child: FilledButton.icon(
                            style: FilledButton.styleFrom(
                              backgroundColor: _isStreaming ? QoveSemanticColors.danger : accent,
                              foregroundColor: _isStreaming
                                  ? Colors.white
                                  : CoreDeckTheme.charcoalBg,
                              minimumSize: const Size.fromHeight(44),
                            ),
                            onPressed: _initializing
                                ? null
                                : () {
                                    if (_isStreaming) {
                                      HapticFeedback.selectionClick();
                                      _stopStreaming();
                                    } else {
                                      _startStreaming();
                                    }
                                  },
                            icon: Icon(_isStreaming ? Icons.stop_rounded : Icons.play_arrow_rounded),
                            label: Text(_isStreaming ? 'Stop Stream' : 'Mulai Stream ke PC'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(minimumSize: const Size(0, 44)),
                          onPressed: _launchObsOnPc,
                          icon: const Icon(Icons.open_in_new_rounded, size: 18),
                          label: const Text('OBS'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
