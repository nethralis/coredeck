import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../core/connection_manager.dart';
import '../../core/deck_service.dart';
import '../../core/media_service.dart';
import '../../core/native_media_bridge.dart';
import '../../models/deck_models.dart';
import '../../widgets/status_badge.dart';

enum DisplayFitMode {
  fit,
  fill,
  stretch,
}

enum DisplayFpsOverride {
  auto,
  fps30,
  fps60,
}

class DisplayTouchMapper {
  static BoxFit boxFitFor(DisplayFitMode mode) => switch (mode) {
        DisplayFitMode.fit => BoxFit.contain,
        DisplayFitMode.fill => BoxFit.cover,
        DisplayFitMode.stretch => BoxFit.fill,
      };

  static String labelForFit(DisplayFitMode mode) => switch (mode) {
        DisplayFitMode.fit => 'Fit',
        DisplayFitMode.fill => 'Fill',
        DisplayFitMode.stretch => 'Stretch',
      };

  /// Computes the rendered content rectangle inside boxSize for Fit/Fill/Stretch.
  static Rect computeRenderRect({
    required Size boxSize,
    required Size sourceSize,
    required DisplayFitMode fitMode,
  }) {
    if (boxSize.width <= 0 || boxSize.height <= 0) return Rect.zero;
    if (fitMode == DisplayFitMode.stretch ||
        sourceSize.width <= 0 ||
        sourceSize.height <= 0) {
      return Rect.fromLTWH(0, 0, boxSize.width, boxSize.height);
    }

    final srcAspect = sourceSize.width / sourceSize.height;
    final boxAspect = boxSize.width / boxSize.height;

    double renderW;
    double renderH;
    double offsetX;
    double offsetY;

    if (fitMode == DisplayFitMode.fit) {
      if (boxAspect > srcAspect) {
        renderH = boxSize.height;
        renderW = renderH * srcAspect;
        offsetX = (boxSize.width - renderW) / 2.0;
        offsetY = 0;
      } else {
        renderW = boxSize.width;
        renderH = renderW / srcAspect;
        offsetX = 0;
        offsetY = (boxSize.height - renderH) / 2.0;
      }
    } else {
      // DisplayFitMode.fill (BoxFit.cover)
      if (boxAspect > srcAspect) {
        renderW = boxSize.width;
        renderH = renderW / srcAspect;
        offsetX = 0;
        offsetY = (boxSize.height - renderH) / 2.0;
      } else {
        renderH = boxSize.height;
        renderW = renderH * srcAspect;
        offsetX = (boxSize.width - renderW) / 2.0;
        offsetY = 0;
      }
    }

    return Rect.fromLTWH(offsetX, offsetY, renderW, renderH);
  }

  /// Maps a touch position (optionally inside a pinch-zoomed/panned viewport) into exact [0..1]
  /// normalized coordinates on the target PC display.
  static Offset mapTouchToNormalized({
    required Offset localPos,
    required Size boxSize,
    required Size sourceSize,
    required DisplayFitMode fitMode,
    double zoomScale = 1.0,
    Offset panOffset = Offset.zero,
  }) {
    if (boxSize.width <= 0 || boxSize.height <= 0) {
      return const Offset(0.5, 0.5);
    }

    // Invert zoom & pan (transform is translate(pan) * scale(zoom))
    final safeZoom = zoomScale <= 0.01 ? 1.0 : zoomScale;
    final unzoomedPos = Offset(
      (localPos.dx - panOffset.dx) / safeZoom,
      (localPos.dy - panOffset.dy) / safeZoom,
    );

    final rect = computeRenderRect(
      boxSize: boxSize,
      sourceSize: sourceSize,
      fitMode: fitMode,
    );
    if (rect.width <= 0 || rect.height <= 0) {
      return const Offset(0.5, 0.5);
    }

    final nx = ((unzoomedPos.dx - rect.left) / rect.width).clamp(0.0, 1.0);
    final ny = ((unzoomedPos.dy - rect.top) / rect.height).clamp(0.0, 1.0);
    return Offset(nx, ny);
  }
}

enum _SingleGestureState {
  idle,
  pending,
  scrolling,
  holdArmed,
  dragging,
  pinching,
}

class SecondScreenPage extends StatefulWidget {
  final ConnectionManager connectionManager;

  const SecondScreenPage({super.key, required this.connectionManager});

  @override
  State<SecondScreenPage> createState() => _SecondScreenPageState();
}

class _SecondScreenPageState extends State<SecondScreenPage> {
  static const _prefFitModeKey = 'coredeck_2nd_screen_fit_v1';
  static const _prefFpsOverrideKey = 'coredeck_2nd_screen_fps_v1';
  static const _holdDuration = Duration(milliseconds: 450);
  static const _moveSlopPx = 10.0;

  late final MediaService _mediaService;
  late final DeckService _deckService;
  final TextEditingController _kbController = TextEditingController();
  final FocusNode _kbFocusNode = FocusNode();

  List<DisplayDescriptorModel> _displays = const [];
  int _selectedDisplay = 0;
  Size _sourceSize = const Size(1920, 1080);
  DisplayFitMode _fitMode = DisplayFitMode.fit;
  DisplayFpsOverride _fpsOverride = DisplayFpsOverride.auto;

  // Codec / H.264 MediaCodec state
  bool _preferH264 = true;
  int? _h264TextureId;
  int _h264TexWidth = 0;
  int _h264TexHeight = 0;
  bool _h264FallbackTriggered = false;
  String _activeCodecLabel = '';
  Uint8List? _currentJpegFrame;

  WebSocketChannel? _ws;
  StreamSubscription? _wsSub;
  TransportMode? _lastTransportMode;
  bool _showOverlay = true;
  bool _showKeyboard = false;
  bool _pausedForGame = false;
  String? _statusMessage = 'Menghubungkan ke layar PC...';

  // Sticky modifier keys when keyboard is open
  final Set<String> _stickyModifiers = {};

  // Natural Mobile Gesture + Pinch-Zoom state
  final Map<int, Offset> _activePointers = {};
  _SingleGestureState _gestureState = _SingleGestureState.idle;
  int? _primaryPointer;
  Offset _downPos = Offset.zero;
  Offset _lastPos = Offset.zero;
  Timer? _holdTimer;
  double _accumScrollDx = 0;
  double _accumScrollDy = 0;
  DateTime _lastMoveSent = DateTime.fromMillisecondsSinceEpoch(0);
  Offset? _holdRingPos;

  // Pinch zoom & pan transform
  double _zoomScale = 1.0;
  Offset _panOffset = Offset.zero;
  double _pinchStartDist = 0;
  double _pinchStartScale = 1.0;
  Offset _pinchStartFocal = Offset.zero;
  Offset _pinchStartPan = Offset.zero;

  @override
  void initState() {
    super.initState();
    _mediaService = MediaService(widget.connectionManager);
    _deckService = DeckService(widget.connectionManager);
    _lastTransportMode = widget.connectionManager.status.mode;
    widget.connectionManager.addListener(_onConnectionStateChanged);

    NativeMediaBridge.setErrorCallback(_handleH264DecodeError);

    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _initPrefsAndConnect();
  }

  @override
  void dispose() {
    _holdTimer?.cancel();
    widget.connectionManager.removeListener(_onConnectionStateChanged);
    NativeMediaBridge.setErrorCallback(null);
    NativeMediaBridge.disposeH264Decoder();
    _kbController.dispose();
    _kbFocusNode.dispose();
    _closeStream();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    super.dispose();
  }

  void _onConnectionStateChanged() {
    if (!mounted) return;
    final currentMode = widget.connectionManager.status.mode;
    if (currentMode != _lastTransportMode) {
      _lastTransportMode = currentMode;
      // Seamless USB <-> LAN transport switch: automatically reconnect display stream with new profile!
      if (widget.connectionManager.status.isOnline) {
        _openStream(_selectedDisplay);
      }
    }
    setState(() {});
  }

  void _handleH264DecodeError() {
    if (!mounted || _h264FallbackTriggered) return;
    _h264FallbackTriggered = true;
    _preferH264 = false;
    NativeMediaBridge.disposeH264Decoder();
    setState(() {
      _h264TextureId = null;
      _statusMessage = 'Beralih ke mode MJPEG aman...';
    });
    _openStream(_selectedDisplay);
  }

  Future<void> _initPrefsAndConnect() async {
    final prefs = await SharedPreferences.getInstance();
    final savedFit = prefs.getString(_prefFitModeKey);
    final savedFps = prefs.getString(_prefFpsOverrideKey);

    if (mounted) {
      setState(() {
        _fitMode = switch (savedFit) {
          'fill' => DisplayFitMode.fill,
          'stretch' => DisplayFitMode.stretch,
          _ => DisplayFitMode.fit,
        };
        _fpsOverride = switch (savedFps) {
          'fps30' => DisplayFpsOverride.fps30,
          'fps60' => DisplayFpsOverride.fps60,
          _ => DisplayFpsOverride.auto,
        };
      });
    }

    await _initAndConnect();
  }

  Future<void> _cycleFitMode() async {
    final next = switch (_fitMode) {
      DisplayFitMode.fit => DisplayFitMode.fill,
      DisplayFitMode.fill => DisplayFitMode.stretch,
      DisplayFitMode.stretch => DisplayFitMode.fit,
    };
    HapticFeedback.selectionClick();
    setState(() {
      _fitMode = next;
      _zoomScale = 1.0;
      _panOffset = Offset.zero;
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefFitModeKey, next.name);
  }

  Future<void> _cycleFpsOverride() async {
    final next = switch (_fpsOverride) {
      DisplayFpsOverride.auto => DisplayFpsOverride.fps30,
      DisplayFpsOverride.fps30 => DisplayFpsOverride.fps60,
      DisplayFpsOverride.fps60 => DisplayFpsOverride.auto,
    };
    HapticFeedback.selectionClick();
    setState(() => _fpsOverride = next);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefFpsOverrideKey, next.name);
    await _openStream(_selectedDisplay);
  }

  ({int fps, int maxWidth, int quality, int bitrateKbps, String label}) _resolveStreamProfile() {
    final isUsb = widget.connectionManager.status.mode == TransportMode.usb;
    final useHigh60 = switch (_fpsOverride) {
      DisplayFpsOverride.fps60 => true,
      DisplayFpsOverride.fps30 => false,
      DisplayFpsOverride.auto => isUsb,
    };

    if (useHigh60) {
      return (
        fps: 60,
        maxWidth: 1920,
        quality: 84,
        bitrateKbps: 8500,
        label: _fpsOverride == DisplayFpsOverride.auto ? 'Auto·60' : '60',
      );
    }
    return (
      fps: 30,
      maxWidth: 1280,
      quality: 70,
      bitrateKbps: 3800,
      label: _fpsOverride == DisplayFpsOverride.auto ? 'Auto·30' : '30',
    );
  }

  void _sendKeyboardText({bool withEnter = false}) {
    final text = _kbController.text;
    if (text.isNotEmpty) {
      if (_stickyModifiers.isNotEmpty && text.length == 1) {
        _deckService.sendKeyboardCombo([..._stickyModifiers, text.toUpperCase()]);
        setState(() => _stickyModifiers.clear());
      } else {
        _deckService.sendKeyboardText(text);
      }
      _kbController.clear();
    }
    if (withEnter) {
      _deckService.sendKeyboardCombo(const ['ENTER']);
    }
  }

  void _sendSpecialKey(String key) {
    HapticFeedback.selectionClick();
    if (_stickyModifiers.isNotEmpty) {
      _deckService.sendKeyboardCombo([..._stickyModifiers, key]);
      setState(() => _stickyModifiers.clear());
    } else {
      _deckService.sendKeyboardCombo([key]);
    }
  }

  Future<void> _initAndConnect() async {
    try {
      final (displays, recommended) = await _mediaService.listDisplays();
      if (!mounted) return;
      final recIdx = displays.isEmpty ? 0 : recommended.clamp(0, displays.length - 1);
      final recDisp = displays.isNotEmpty ? displays[recIdx] : null;
      setState(() {
        _displays = displays;
        _selectedDisplay = recIdx;
        if (recDisp != null) {
          _sourceSize = Size(recDisp.width.toDouble(), recDisp.height.toDouble());
        }
      });
      await _openStream(recIdx);
    } catch (e) {
      if (!mounted) return;
      setState(() => _statusMessage = 'Gagal memuat daftar layar: $e');
    }
  }

  Future<void> _ensureH264Decoder(int width, int height) async {
    if (!_preferH264) return;
    if (_h264TextureId != null && _h264TexWidth == width && _h264TexHeight == height) {
      return;
    }

    final texId = await NativeMediaBridge.createH264Decoder(width: width, height: height);
    if (!mounted) return;
    if (texId != null) {
      setState(() {
        _h264TextureId = texId;
        _h264TexWidth = width;
        _h264TexHeight = height;
        _currentJpegFrame = null;
        _statusMessage = null;
      });
    } else {
      _handleH264DecodeError();
    }
  }

  Future<void> _openStream(int displayIndex) async {
    await _closeStream();
    final profile = _resolveStreamProfile();

    setState(() {
      _pausedForGame = false;
      _statusMessage = 'Menyambung Monitor ${displayIndex + 1} (${profile.fps} FPS)...';
    });

    try {
      final ws = await _mediaService.connectDisplayStream(
        displayIndex: displayIndex,
        maxWidth: profile.maxWidth,
        quality: profile.quality,
        fps: profile.fps,
        bitrateKbps: profile.bitrateKbps,
        codec: _preferH264 ? 'h264' : 'mjpeg',
        engine: profile.fps >= 45 ? 'qsv' : 'auto',
      );
      _ws = ws;
      _wsSub = ws.stream.listen(
        (event) {
          if (event is Uint8List || event is List<int>) {
            final bytes = event is Uint8List ? event : Uint8List.fromList(event as List<int>);
            if (bytes.length < 4) return;

            // JPEG starts with 0xFF 0xD8; H.264 Annex-B starts with 0x00 0x00
            final isJpeg = bytes[0] == 0xFF && bytes[1] == 0xD8;
            if (isJpeg) {
              if (mounted) {
                setState(() {
                  _h264TextureId = null;
                  _currentJpegFrame = bytes;
                  _statusMessage = null;
                  _pausedForGame = false;
                });
              }
            } else if (_h264TextureId != null) {
              NativeMediaBridge.decodeH264Frame(bytes);
              if (_statusMessage != null && mounted) {
                setState(() {
                  _statusMessage = null;
                  _pausedForGame = false;
                });
              }
            }
          } else {
            try {
              final map = jsonDecode(event.toString());
              if (map is Map<String, dynamic>) {
                final type = map['type']?.toString();
                if (type == 'display_info') {
                  final w = (map['width'] is num) ? (map['width'] as num).toDouble() : _sourceSize.width;
                  final h = (map['height'] is num) ? (map['height'] as num).toDouble() : _sourceSize.height;
                  final sw = (map['streamWidth'] is int) ? map['streamWidth'] as int : w.round();
                  final sh = (map['streamHeight'] is int) ? map['streamHeight'] as int : h.round();
                  final codec = (map['codec'] ?? 'mjpeg').toString();

                  if (mounted) {
                    setState(() {
                      if (w > 0 && h > 0) _sourceSize = Size(w, h);
                      _activeCodecLabel = codec == 'h264' ? 'H.264' : 'JPG';
                    });
                  }
                  if (codec == 'h264') {
                    _ensureH264Decoder(sw, sh);
                  } else {
                    NativeMediaBridge.disposeH264Decoder();
                    if (mounted) setState(() => _h264TextureId = null);
                  }
                } else if (type == 'display_paused') {
                  if (mounted) {
                    setState(() {
                      _pausedForGame = true;
                      _statusMessage = 'Auto-paused saat game fullscreen aktif (hemat GPU/FPS).';
                    });
                  }
                } else if (type == 'display_resumed') {
                  if (mounted) setState(() => _pausedForGame = false);
                }
              }
            } catch (_) {}
          }
        },
        onError: (_) {
          if (mounted) setState(() => _statusMessage = 'Stream layar terputus.');
        },
        onDone: () {
          if (mounted) setState(() => _statusMessage = 'Stream layar dihentikan.');
        },
      );
    } catch (e) {
      if (mounted) setState(() => _statusMessage = 'Gagal konek stream: $e');
    }
  }

  Future<void> _closeStream() async {
    await _wsSub?.cancel();
    _wsSub = null;
    try {
      await _ws?.sink.close();
    } catch (_) {}
    _ws = null;
  }

  void _switchDisplay(int index) {
    final disp = (index >= 0 && index < _displays.length) ? _displays[index] : null;
    setState(() {
      _selectedDisplay = index;
      _zoomScale = 1.0;
      _panOffset = Offset.zero;
      if (disp != null) {
        _sourceSize = Size(disp.width.toDouble(), disp.height.toDouble());
      }
    });
    _ws?.sink.add(jsonEncode({'type': 'select_display', 'displayIndex': index}));
  }

  void _sendTouch(String action, Offset localPos, Size boxSize, {int dy = 0, int dx = 0}) {
    final ws = _ws;
    if (ws == null || boxSize.width <= 0 || boxSize.height <= 0) return;

    if (action == 'move') {
      final now = DateTime.now();
      if (now.difference(_lastMoveSent).inMilliseconds < 14) return;
      _lastMoveSent = now;
    }

    final norm = DisplayTouchMapper.mapTouchToNormalized(
      localPos: localPos,
      boxSize: boxSize,
      sourceSize: _sourceSize,
      fitMode: _fitMode,
      zoomScale: _zoomScale,
      panOffset: _panOffset,
    );

    ws.sink.add(jsonEncode({
      'type': 'touch',
      'action': action,
      'x': norm.dx,
      'y': norm.dy,
      if (dy != 0) 'dy': dy,
      if (dx != 0) 'dx': dx,
    }));
  }

  Offset _clampPan(Offset pan, double scale, Size boxSize) {
    if (scale <= 1.0) return Offset.zero;
    final minX = boxSize.width * (1.0 - scale);
    final minY = boxSize.height * (1.0 - scale);
    return Offset(
      pan.dx.clamp(minX, 0.0),
      pan.dy.clamp(minY, 0.0),
    );
  }

  // --- Natural Mobile Pointer State Machine ---
  void _onPointerDown(PointerDownEvent e, Size boxSize) {
    _activePointers[e.pointer] = e.localPosition;

    if (_activePointers.length >= 2) {
      // Transition cleanly into 2-finger pinch-zoom + pan
      _holdTimer?.cancel();
      if (_gestureState == _SingleGestureState.dragging) {
        _sendTouch('up', _lastPos, boxSize);
      }
      if (_holdRingPos != null) setState(() => _holdRingPos = null);
      _gestureState = _SingleGestureState.pinching;

      final pts = _activePointers.values.take(2).toList();
      _pinchStartDist = (pts[0] - pts[1]).distance.clamp(1.0, 10000.0);
      _pinchStartScale = _zoomScale;
      _pinchStartFocal = (pts[0] + pts[1]) / 2.0;
      _pinchStartPan = _panOffset;
      return;
    }

    // 1-finger touch started
    _primaryPointer = e.pointer;
    _downPos = e.localPosition;
    _lastPos = e.localPosition;
    _accumScrollDx = 0;
    _accumScrollDy = 0;
    _gestureState = _SingleGestureState.pending;

    _holdTimer?.cancel();
    _holdTimer = Timer(_holdDuration, () {
      if (!mounted || _gestureState != _SingleGestureState.pending) return;
      HapticFeedback.lightImpact();
      setState(() {
        _gestureState = _SingleGestureState.holdArmed;
        _holdRingPos = _downPos;
      });
    });
  }

  void _onPointerMove(PointerMoveEvent e, Size boxSize) {
    if (!_activePointers.containsKey(e.pointer)) return;
    _activePointers[e.pointer] = e.localPosition;

    if (_gestureState == _SingleGestureState.pinching) {
      if (_activePointers.length < 2) return;
      final pts = _activePointers.values.take(2).toList();
      final curDist = (pts[0] - pts[1]).distance.clamp(1.0, 10000.0);
      final curFocal = (pts[0] + pts[1]) / 2.0;

      final nextScale = (_pinchStartScale * (curDist / _pinchStartDist)).clamp(1.0, 3.5);
      // Keep focal point anchored under fingers while zooming & panning
      final focalInContent = (_pinchStartFocal - _pinchStartPan) / _pinchStartScale;
      final rawPan = curFocal - focalInContent * nextScale;
      final clampedPan = _clampPan(rawPan, nextScale, boxSize);

      setState(() {
        _zoomScale = nextScale;
        _panOffset = clampedPan;
      });
      return;
    }

    if (e.pointer != _primaryPointer) return;
    final delta = e.localPosition - _lastPos;
    _lastPos = e.localPosition;

    switch (_gestureState) {
      case _SingleGestureState.pending:
        if ((e.localPosition - _downPos).distance > _moveSlopPx) {
          _holdTimer?.cancel();
          _gestureState = _SingleGestureState.scrolling;
          _feedScrollDelta(delta, e.localPosition, boxSize);
        }
        break;

      case _SingleGestureState.scrolling:
        _feedScrollDelta(delta, e.localPosition, boxSize);
        break;

      case _SingleGestureState.holdArmed:
        if ((e.localPosition - _downPos).distance > _moveSlopPx) {
          // Hold + Move -> Start real mouse Drag!
          HapticFeedback.selectionClick();
          _gestureState = _SingleGestureState.dragging;
          if (_holdRingPos != null) setState(() => _holdRingPos = null);
          _sendTouch('down', _downPos, boxSize);
          _sendTouch('move', e.localPosition, boxSize);
        }
        break;

      case _SingleGestureState.dragging:
        _sendTouch('move', e.localPosition, boxSize);
        break;

      case _SingleGestureState.idle:
      case _SingleGestureState.pinching:
        break;
    }
  }

  void _feedScrollDelta(Offset delta, Offset pos, Size boxSize) {
    _accumScrollDy += delta.dy * 4.0;
    _accumScrollDx += -delta.dx * 3.5;

    final dy = _accumScrollDy.round();
    final dx = _accumScrollDx.round();
    if (dy.abs() >= 18 || dx.abs() >= 24) {
      final sendDy = dy.abs() >= 18 ? dy.clamp(-480, 480) : 0;
      final sendDx = dx.abs() >= 24 ? dx.clamp(-480, 480) : 0;
      if (sendDy != 0) _accumScrollDy -= dy;
      if (sendDx != 0) _accumScrollDx -= dx;
      _sendTouch('scroll', pos, boxSize, dy: sendDy, dx: sendDx);
    }
  }

  void _onPointerUpOrCancel(int pointer, Offset pos, Size boxSize, {bool cancelled = false}) {
    _activePointers.remove(pointer);
    if (_holdRingPos != null) setState(() => _holdRingPos = null);

    if (_gestureState == _SingleGestureState.pinching) {
      if (_activePointers.isEmpty) {
        _gestureState = _SingleGestureState.idle;
      }
      return;
    }

    if (pointer != _primaryPointer) return;
    _holdTimer?.cancel();

    if (!cancelled) {
      switch (_gestureState) {
        case _SingleGestureState.pending:
          // Quick 1-finger tap -> Left click
          _sendTouch('tap', pos, boxSize);
          break;
        case _SingleGestureState.holdArmed:
          // Held still ~0.5s then lifted -> Right click
          _sendTouch('right_click', _downPos, boxSize);
          break;
        case _SingleGestureState.dragging:
          // Drag ended -> Mouse up
          _sendTouch('up', pos, boxSize);
          break;
        case _SingleGestureState.scrolling:
        case _SingleGestureState.idle:
        case _SingleGestureState.pinching:
          break;
      }
    } else if (_gestureState == _SingleGestureState.dragging) {
      _sendTouch('up', pos, boxSize);
    }

    _primaryPointer = null;
    _gestureState = _SingleGestureState.idle;
  }

  Widget _buildDisplaySurface(Size boxSize) {
    if (_h264TextureId != null) {
      final rect = DisplayTouchMapper.computeRenderRect(
        boxSize: boxSize,
        sourceSize: _sourceSize,
        fitMode: _fitMode,
      );
      return ClipRect(
        child: Stack(
          children: [
            Positioned.fromRect(
              rect: rect,
              child: Texture(
                textureId: _h264TextureId!,
                filterQuality: FilterQuality.low,
              ),
            ),
          ],
        ),
      );
    }

    if (_currentJpegFrame != null) {
      return Image.memory(
        _currentJpegFrame!,
        width: boxSize.width,
        height: boxSize.height,
        fit: DisplayTouchMapper.boxFitFor(_fitMode),
        gaplessPlayback: true,
        filterQuality: FilterQuality.low,
      );
    }

    return Center(
      child: Text(
        _statusMessage ?? 'Menunggu frame...',
        style: const TextStyle(color: Colors.white70, fontSize: 13),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final profile = _resolveStreamProfile();
    final connStatus = widget.connectionManager.status;
    final ms = connStatus.latencyMs;
    final latColor = ms != null ? StatusBadge.latencyColorFor(ms) : accent;

    return Scaffold(
      backgroundColor: Colors.black,
      resizeToAvoidBottomInset: false,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Interactive Display Canvas with Natural Gestures + Pinch Zoom
          LayoutBuilder(
            builder: (context, constraints) {
              final boxSize = Size(constraints.maxWidth, constraints.maxHeight);
              final matrix = Matrix4.identity()
                ..translateByDouble(_panOffset.dx, _panOffset.dy, 0, 1)
                ..scaleByDouble(_zoomScale, _zoomScale, 1, 1);

              return Listener(
                behavior: HitTestBehavior.opaque,
                onPointerDown: (e) => _onPointerDown(e, boxSize),
                onPointerMove: (e) => _onPointerMove(e, boxSize),
                onPointerUp: (e) => _onPointerUpOrCancel(e.pointer, e.localPosition, boxSize),
                onPointerCancel: (e) => _onPointerUpOrCancel(
                  e.pointer,
                  e.localPosition,
                  boxSize,
                  cancelled: true,
                ),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    ClipRect(
                      child: Transform(
                        transform: matrix,
                        child: _buildDisplaySurface(boxSize),
                      ),
                    ),
                    // Subtle visual ring when Hold (Right-click / Drag armed) triggers
                    if (_holdRingPos != null)
                      Positioned(
                        left: _holdRingPos!.dx - 22,
                        top: _holdRingPos!.dy - 22,
                        child: IgnorePointer(
                          child: Container(
                            width: 44,
                            height: 44,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(color: accent, width: 2),
                              color: accent.withValues(alpha: 0.18),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              );
            },
          ),

          if (_pausedForGame)
            Container(
              color: Colors.black87,
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.sports_esports_rounded, color: accent, size: 36),
                    const SizedBox(height: 10),
                    Text(
                      _statusMessage ?? 'Auto-paused untuk gaming.',
                      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                    ),
                  ],
                ),
              ),
            ),

          // Collapsible Top Floating Toolbar with USB/LAN · Xms Badge
          Positioned(
            top: 8,
            right: 10,
            left: 10,
            child: SafeArea(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (_zoomScale > 1.03) ...[
                    _ToolbarPill(
                      label: '${_zoomScale.toStringAsFixed(1)}x Reset',
                      icon: Icons.zoom_out_map_rounded,
                      accent: accent,
                      onTap: () {
                        HapticFeedback.selectionClick();
                        setState(() {
                          _zoomScale = 1.0;
                          _panOffset = Offset.zero;
                        });
                      },
                    ),
                    const SizedBox(width: 6),
                  ],
                  if (_showOverlay) ...[
                    Flexible(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                          decoration: BoxDecoration(
                            color: const Color(0xDC14161B),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: const Color(0xFF23262F)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              // Live Transport + Latency indicator (USB · 1ms / LAN · 12ms)
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
                                decoration: BoxDecoration(
                                  color: latColor.withValues(alpha: 0.14),
                                  borderRadius: BorderRadius.circular(8),
                                  border: Border.all(color: latColor.withValues(alpha: 0.4)),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Container(
                                      width: 6,
                                      height: 6,
                                      decoration: BoxDecoration(color: latColor, shape: BoxShape.circle),
                                    ),
                                    const SizedBox(width: 5),
                                    Text(
                                      ms != null
                                          ? '${connStatus.compactModeLabel} · ${ms}ms'
                                          : connStatus.compactModeLabel,
                                      style: TextStyle(
                                        color: latColor,
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 8),
                              if (_displays.isNotEmpty)
                                DropdownButtonHideUnderline(
                                  child: DropdownButton<int>(
                                    value: _selectedDisplay.clamp(0, _displays.length - 1),
                                    dropdownColor: const Color(0xFF14161B),
                                    style: const TextStyle(color: Colors.white, fontSize: 11),
                                    items: [
                                      for (final d in _displays)
                                        DropdownMenuItem(
                                          value: d.index,
                                          child: Text(d.displayLabel),
                                        ),
                                    ],
                                    onChanged: (idx) {
                                      if (idx != null) _switchDisplay(idx);
                                    },
                                  ),
                                ),
                              const SizedBox(width: 6),
                              _ToolbarPill(
                                label: DisplayTouchMapper.labelForFit(_fitMode),
                                icon: Icons.aspect_ratio_rounded,
                                accent: accent,
                                onTap: _cycleFitMode,
                              ),
                              const SizedBox(width: 6),
                              _ToolbarPill(
                                label: _activeCodecLabel.isNotEmpty
                                    ? '${profile.label} $_activeCodecLabel'
                                    : profile.label,
                                icon: Icons.speed_rounded,
                                accent: accent,
                                onTap: _cycleFpsOverride,
                              ),
                              const SizedBox(width: 4),
                              IconButton(
                                tooltip: _showKeyboard ? 'Tutup Keyboard' : 'Buka Keyboard',
                                visualDensity: VisualDensity.compact,
                                color: _showKeyboard ? accent : Colors.white70,
                                icon: Icon(
                                  _showKeyboard ? Icons.keyboard_hide_rounded : Icons.keyboard_rounded,
                                  size: 18,
                                ),
                                onPressed: () {
                                  HapticFeedback.selectionClick();
                                  setState(() => _showKeyboard = !_showKeyboard);
                                  if (_showKeyboard) {
                                    _kbFocusNode.requestFocus();
                                  } else {
                                    _kbFocusNode.unfocus();
                                  }
                                },
                              ),
                              IconButton(
                                tooltip: 'Keluar',
                                visualDensity: VisualDensity.compact,
                                color: Colors.white,
                                icon: const Icon(Icons.close_rounded, size: 18),
                                onPressed: () => Navigator.of(context).pop(),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                  Material(
                    color: const Color(0xDC14161B),
                    shape: const CircleBorder(),
                    child: IconButton(
                      tooltip: _showOverlay ? 'Sembunyikan Toolbar' : 'Tampilkan Toolbar',
                      color: accent,
                      icon: Icon(
                        _showOverlay ? Icons.visibility_off_rounded : Icons.tune_rounded,
                        size: 18,
                      ),
                      onPressed: () => setState(() => _showOverlay = !_showOverlay),
                    ),
                  ),
                ],
              ),
            ),
          ),

          // Floating Keyboard Overlay with Quick Modifier Bar (Esc, Tab, Ctrl, Alt, Win)
          if (_showKeyboard)
            Positioned(
              left: 12,
              right: 12,
              bottom: MediaQuery.of(context).viewInsets.bottom + 8,
              child: SafeArea(
                top: false,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                  decoration: BoxDecoration(
                    color: const Color(0xEE14161B),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: const Color(0xFF23262F)),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            // Sticky toggle modifiers (Ctrl, Alt, Win)
                            for (final mod in const [('Ctrl', 'CTRL'), ('Alt', 'ALT'), ('Win', 'WIN')]) ...[
                              _ModifierKeyChip(
                                label: mod.$1,
                                active: _stickyModifiers.contains(mod.$2),
                                accent: accent,
                                onTap: () {
                                  HapticFeedback.selectionClick();
                                  setState(() {
                                    if (_stickyModifiers.contains(mod.$2)) {
                                      _stickyModifiers.remove(mod.$2);
                                    } else {
                                      _stickyModifiers.add(mod.$2);
                                    }
                                  });
                                },
                              ),
                              const SizedBox(width: 6),
                            ],
                            // Immediate quick keys (Esc, Tab, Bksp, Enter + common combos)
                            for (final key in const [
                              ('Esc', 'ESC'),
                              ('Tab', 'TAB'),
                              ('Bksp', 'BACKSPACE'),
                              ('Enter', 'ENTER'),
                            ]) ...[
                              _ModifierKeyChip(
                                label: key.$1,
                                active: false,
                                accent: accent,
                                onTap: () => _sendSpecialKey(key.$2),
                              ),
                              const SizedBox(width: 6),
                            ],
                            for (final combo in const [
                              ('Ctrl+C', ['CTRL', 'C']),
                              ('Ctrl+V', ['CTRL', 'V']),
                              ('Alt+Tab', ['ALT', 'TAB']),
                            ]) ...[
                              _ModifierKeyChip(
                                label: combo.$1,
                                active: false,
                                accent: accent,
                                onTap: () {
                                  HapticFeedback.selectionClick();
                                  _deckService.sendKeyboardCombo(combo.$2);
                                },
                              ),
                              const SizedBox(width: 6),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _kbController,
                              focusNode: _kbFocusNode,
                              style: const TextStyle(color: Colors.white, fontSize: 13.5),
                              textInputAction: TextInputAction.send,
                              decoration: InputDecoration(
                                hintText: _stickyModifiers.isEmpty
                                    ? 'Ketik di sini (terlihat sebelum dikirim)...'
                                    : '${_stickyModifiers.join("+")} + ketik 1 huruf...',
                                hintStyle: const TextStyle(color: Color(0xFF94A3B8), fontSize: 12.5),
                                filled: true,
                                fillColor: const Color(0xFF0A0B0E),
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(10),
                                  borderSide: const BorderSide(color: Color(0xFF23262F)),
                                ),
                                enabledBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(10),
                                  borderSide: const BorderSide(color: Color(0xFF23262F)),
                                ),
                                focusedBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(10),
                                  borderSide: BorderSide(color: accent),
                                ),
                              ),
                              onSubmitted: (_) => _sendKeyboardText(withEnter: true),
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton(
                            style: FilledButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                              minimumSize: Size.zero,
                            ),
                            onPressed: () => _sendKeyboardText(withEnter: false),
                            child: const Text('Kirim', style: TextStyle(fontSize: 12.5)),
                          ),
                          const SizedBox(width: 4),
                          IconButton(
                            tooltip: 'Tutup Keyboard',
                            visualDensity: VisualDensity.compact,
                            color: Colors.white70,
                            icon: const Icon(Icons.keyboard_hide_rounded, size: 19),
                            onPressed: () {
                              _kbFocusNode.unfocus();
                              setState(() {
                                _showKeyboard = false;
                                _stickyModifiers.clear();
                              });
                            },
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

class _ToolbarPill extends StatelessWidget {
  final String label;
  final IconData icon;
  final Color accent;
  final VoidCallback onTap;

  const _ToolbarPill({
    required this.label,
    required this.icon,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        decoration: BoxDecoration(
          color: const Color(0xFF0A0B0E),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: accent.withValues(alpha: 0.4)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: accent),
            const SizedBox(width: 4),
            Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ModifierKeyChip extends StatelessWidget {
  final String label;
  final bool active;
  final Color accent;
  final VoidCallback onTap;

  const _ModifierKeyChip({
    required this.label,
    required this.active,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: active ? accent.withValues(alpha: 0.25) : const Color(0xFF0A0B0E),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: active ? accent : const Color(0xFF23262F)),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: active ? accent : Colors.white,
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}
