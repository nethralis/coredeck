import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../core/audio_routing_controller.dart';
import '../../core/connection_manager.dart';
import '../../core/deck_service.dart';
import '../../core/jarvis_controller.dart';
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

  /// Maps an unzoomed scene point (e.g. produced by TransformationController.toScene)
  /// against the video RenderBox size and Fit/Fill/Stretch content rect to [0..1].
  static Offset mapScenePointToNormalized({
    required Offset scenePoint,
    required Size boxSize,
    required Size sourceSize,
    required DisplayFitMode fitMode,
  }) {
    final rect = computeRenderRect(
      boxSize: boxSize,
      sourceSize: sourceSize,
      fitMode: fitMode,
    );
    if (rect.width <= 0 || rect.height <= 0) {
      return const Offset(0.5, 0.5);
    }

    final nx = ((scenePoint.dx - rect.left) / rect.width).clamp(0.0, 1.0);
    final ny = ((scenePoint.dy - rect.top) / rect.height).clamp(0.0, 1.0);
    return Offset(nx, ny);
  }

  /// Clamps translation [pan] for a given [scale] strictly against the rendered video
  /// rectangle inside [boxSize], preventing lopsided shifts or solid black gaps on
  /// the right/left/top/bottom edges during pinch-to-zoom (e.g. 1.3x on 20:9 landscape screens).
  static Offset clampPanForViewport({
    required Offset pan,
    required double scale,
    required Size boxSize,
    required Size sourceSize,
    required DisplayFitMode fitMode,
  }) {
    if (boxSize.width <= 0 || boxSize.height <= 0) return Offset.zero;
    final safeScale = scale < 1.0 ? 1.0 : scale;
    if (safeScale <= 1.0001) return Offset.zero;

    final rect = computeRenderRect(
      boxSize: boxSize,
      sourceSize: sourceSize,
      fitMode: fitMode,
    );
    final scaledW = rect.width * safeScale;
    final scaledH = rect.height * safeScale;

    final double clampedX;
    if (scaledW <= boxSize.width) {
      // Narrower than viewport: keep video symmetrically centered
      clampedX = (boxSize.width - scaledW) / 2.0 - rect.left * safeScale;
    } else {
      // Wider than viewport: lock left edge <= 0 and right edge >= boxSize.width (zero black bars!)
      final minX = boxSize.width - rect.right * safeScale;
      final maxX = -rect.left * safeScale;
      clampedX = pan.dx.clamp(minX, maxX);
    }

    final double clampedY;
    if (scaledH <= boxSize.height) {
      clampedY = (boxSize.height - scaledH) / 2.0 - rect.top * safeScale;
    } else {
      final minY = boxSize.height - rect.bottom * safeScale;
      final maxY = -rect.top * safeScale;
      clampedY = pan.dy.clamp(minY, maxY);
    }

    return Offset(clampedX, clampedY);
  }

  /// Computes the exact viewport-space rectangle of the rendered video surface for
  /// a given [scale] and [pan] offset (strictly clamped via [clampPanForViewport]).
  /// Rendering [Texture] directly via [Positioned.fromRect] avoids wrapping external
  /// Android hardware textures in a [Transform] matrix layer (preventing Impeller
  /// right-side clipping / solid black blocks during live pinch-to-zoom).
  static Rect computeTransformedRect({
    required Size boxSize,
    required Size sourceSize,
    required DisplayFitMode fitMode,
    required double scale,
    required Offset pan,
  }) {
    final baseRect = computeRenderRect(
      boxSize: boxSize,
      sourceSize: sourceSize,
      fitMode: fitMode,
    );
    if (baseRect == Rect.zero) return Rect.zero;
    final safeScale = scale < 1.0 ? 1.0 : scale;
    final clampedPan = clampPanForViewport(
      pan: pan,
      scale: safeScale,
      boxSize: boxSize,
      sourceSize: sourceSize,
      fitMode: fitMode,
    );
    return Rect.fromLTWH(
      baseRect.left * safeScale + clampedPan.dx,
      baseRect.top * safeScale + clampedPan.dy,
      baseRect.width * safeScale,
      baseRect.height * safeScale,
    );
  }

  /// Computes the next clamped (scale, pan) state for a live pinch-to-zoom tick
  /// anchored around [startFocalLocal] -> [currentFocalLocal].
  static ({double scale, Offset pan}) computePinchStep({
    required double startScale,
    required Offset startPan,
    required Offset startFocalLocal,
    required double startDist,
    required Offset currentFocalLocal,
    required double currentDist,
    required Size boxSize,
    required Size sourceSize,
    required DisplayFitMode fitMode,
    double minScale = 1.0,
    double maxScale = 3.5,
  }) {
    final safeStartDist = startDist < 1.0 ? 1.0 : startDist;
    final safeCurDist = currentDist < 1.0 ? 1.0 : currentDist;
    final safeStartScale = startScale < minScale ? minScale : startScale;
    final nextScale = (safeStartScale * (safeCurDist / safeStartDist)).clamp(minScale, maxScale);
    final focalInContent = (startFocalLocal - startPan) / safeStartScale;
    final rawPan = currentFocalLocal - focalInContent * nextScale;
    final clampedPan = clampPanForViewport(
      pan: rawPan,
      scale: nextScale,
      boxSize: boxSize,
      sourceSize: sourceSize,
      fitMode: fitMode,
    );
    return (scale: nextScale, pan: clampedPan);
  }

  /// Convenience mapper accepting either a TransformationController or explicit zoom/pan.
  static Offset mapTouchToNormalized({
    required Offset localPos,
    required Size boxSize,
    required Size sourceSize,
    required DisplayFitMode fitMode,
    TransformationController? controller,
    double zoomScale = 1.0,
    Offset panOffset = Offset.zero,
  }) {
    if (boxSize.width <= 0 || boxSize.height <= 0) {
      return const Offset(0.5, 0.5);
    }

    final Offset scenePoint;
    if (controller != null) {
      scenePoint = controller.toScene(localPos);
    } else {
      final safeZoom = zoomScale <= 0.01 ? 1.0 : zoomScale;
      scenePoint = Offset(
        (localPos.dx - panOffset.dx) / safeZoom,
        (localPos.dy - panOffset.dy) / safeZoom,
      );
    }

    return mapScenePointToNormalized(
      scenePoint: scenePoint,
      boxSize: boxSize,
      sourceSize: sourceSize,
      fitMode: fitMode,
    );
  }

  /// Parses lightweight PC cursor_input WebSocket events to determine whether
  /// the Android soft keyboard should automatically open — STRICTLY on Windows IDC_IBEAM.
  static bool shouldAutoShowKeyboard(Map<String, dynamic> event) {
    if (event['type']?.toString() != 'cursor_input') return false;
    return event['showKeyboard'] == true && event['cursor']?.toString() == 'ibeam';
  }

  /// Computes exact left and right black letterbox widths inside [boxSize] when in Fit 1.0x mode.
  /// Side utility panels only appear when Fit mode is active, zoom <= 1.05x, and each bar >= 44dp.
  static ({double left, double right, bool canShowPanels}) computeLetterboxSideWidths({
    required Size boxSize,
    required Size sourceSize,
    required DisplayFitMode fitMode,
    required double zoomScale,
    double minBarWidth = 44.0,
  }) {
    if (fitMode != DisplayFitMode.fit || zoomScale > 1.05) {
      return (left: 0, right: 0, canShowPanels: false);
    }
    final rect = computeRenderRect(
      boxSize: boxSize,
      sourceSize: sourceSize,
      fitMode: fitMode,
    );
    final left = rect.left.clamp(0.0, boxSize.width / 2);
    final right = (boxSize.width - rect.right).clamp(0.0, boxSize.width / 2);
    final canShow = left >= minBarWidth && right >= minBarWidth;
    return (left: left, right: right, canShowPanels: canShow);
  }

  /// Computes double-tap zoom toggle state:
  /// - If currently zoomed (> 1.08x), resets cleanly to 1.0x (Offset.zero).
  /// - Otherwise zooms to [targetScale] (default 2.0x) centered on [localFocal], strictly clamped
  ///   via [clampPanForViewport] so zero black gaps appear.
  static ({double scale, Offset pan}) computeDoubleTapZoom({
    required Offset localFocal,
    required double currentScale,
    required Size boxSize,
    required Size sourceSize,
    required DisplayFitMode fitMode,
    double targetScale = 2.0,
  }) {
    if (currentScale > 1.08) {
      return (scale: 1.0, pan: Offset.zero);
    }
    final nextScale = targetScale.clamp(1.2, 3.5);
    final rawPan = Offset(
      boxSize.width / 2.0 - localFocal.dx * nextScale,
      boxSize.height / 2.0 - localFocal.dy * nextScale,
    );
    final clampedPan = clampPanForViewport(
      pan: rawPan,
      scale: nextScale,
      boxSize: boxSize,
      sourceSize: sourceSize,
      fitMode: fitMode,
    );
    return (scale: nextScale, pan: clampedPan);
  }
}

enum DisplayGpuMode {
  eco,
  turbo,
}

enum DisplayInputMode {
  touch,
  cursor,
}

enum _SingleGestureState {
  idle,
  pending,
  scrolling,
  cursorMoving,
  holdArmed,
  dragging,
  twoFingerPending,
  twoFingerScrolling,
  pinching,
}

class SecondScreenPage extends StatefulWidget {
  final ConnectionManager connectionManager;
  final AudioRoutingController? audioRoutingController;
  final JarvisController? jarvisController;

  const SecondScreenPage({
    super.key,
    required this.connectionManager,
    this.audioRoutingController,
    this.jarvisController,
  });

  @override
  State<SecondScreenPage> createState() => _SecondScreenPageState();
}

class _SecondScreenPageState extends State<SecondScreenPage> with WidgetsBindingObserver {
  static const _prefFitModeKey = 'coredeck_2nd_screen_fit_v1';
  static const _prefFpsOverrideKey = 'coredeck_2nd_screen_fps_v1';
  static const _prefGpuModeKey = 'coredeck_2nd_screen_gpu_v1';
  static const _prefInputModeKey = 'coredeck_2nd_screen_input_v1';
  static const _prefTouchpadSensKey = 'coredeck_touchpad_sensitivity_v1';
  static const _toolbarAutoHideDuration = Duration(milliseconds: 3400);
  static const _holdDuration = Duration(milliseconds: 450);
  static const _doubleTapWindow = Duration(milliseconds: 195);
  static const _doubleTapSlopPx = 34.0;
  static const _moveSlopPx = 10.0;

  late final MediaService _mediaService;
  late final DeckService _deckService;
  final GlobalKey _videoViewportKey = GlobalKey();
  final TransformationController _transformController = TransformationController();
  final ValueNotifier<({double scale, Offset pan})> _viewportZoomNotifier =
      ValueNotifier<({double scale, Offset pan})>((scale: 1.0, pan: Offset.zero));
  final ValueNotifier<Offset?> _holdRingNotifier = ValueNotifier<Offset?>(null);
  final TextEditingController _kbController = TextEditingController();
  final FocusNode _kbFocusNode = FocusNode();

  List<DisplayDescriptorModel> _displays = const [];
  int _selectedDisplay = 0;
  Size _sourceSize = const Size(1920, 1080);
  DisplayFitMode _fitMode = DisplayFitMode.fit;
  DisplayFpsOverride _fpsOverride = DisplayFpsOverride.auto;
  DisplayGpuMode _gpuMode = DisplayGpuMode.eco;
  DisplayInputMode _inputMode = DisplayInputMode.touch;
  double _cursorSensitivity = 1.6;
  Timer? _toolbarAutoHideTimer;
  bool _monitorMenuOpen = false;

  // Letterbox quick-panel state (PC master volume + mic mute)
  int _pcVolumePercent = 60;
  bool _pcMicMuted = false;
  int _lastVolumeHapticStep = 12;
  Timer? _volumeDebounce;
  double _stripScrollAccum = 0;
  double _stripHapticAccum = 0;

  // Codec / H.264 MediaCodec state
  bool _preferH264 = true;
  int? _h264TextureId;
  int _h264TexWidth = 0;
  int _h264TexHeight = 0;
  bool _h264Initializing = false;
  int _h264InitGen = 0;
  final List<Uint8List> _pendingInitH264Frames = [];
  bool _h264FallbackTriggered = false;
  String _activeCodecLabel = '';
  String _activeEngineName = '';
  String _perfSummary = '';
  double? _lastDecodeMs;
  int _lastDecodeDrop = 0;
  Size _lastViewportSize = Size.zero;
  Uint8List? _currentJpegFrame;

  WebSocketChannel? _ws;
  StreamSubscription? _wsSub;
  TransportMode? _lastTransportMode;
  bool _showOverlay = true;
  bool _showKeyboard = false;
  DateTime _lastManualKeyboardClose = DateTime.fromMillisecondsSinceEpoch(0);
  bool _pausedForGame = false;
  String? _statusMessage = 'Menghubungkan ke layar PC...';

  // Natural Mobile Gesture + Cursor Mode + Pinch/Double-Tap Zoom state
  final Map<int, Offset> _activePointersGlobal = {};
  _SingleGestureState _gestureState = _SingleGestureState.idle;
  int? _primaryPointer;
  Offset _downGlobalPos = Offset.zero;
  Offset _lastGlobalPos = Offset.zero;
  Timer? _holdTimer;
  Timer? _singleTapTimer;
  DateTime _lastTapAt = DateTime.fromMillisecondsSinceEpoch(0);
  Offset _lastTapGlobalPos = Offset.zero;
  double _accumScrollDx = 0;
  double _accumScrollDy = 0;
  double _accumCursorDx = 0;
  double _accumCursorDy = 0;
  DateTime _lastMoveSent = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _twoFingerDownAt = DateTime.fromMillisecondsSinceEpoch(0);
  Offset _twoFingerLastMid = Offset.zero;
  bool _twoFingerMoved = false;

  // Pinch zoom & pan state (mutates _transformController without full Scaffold rebuilds!)
  double _zoomScale = 1.0;
  Offset _panOffset = Offset.zero;
  double _pinchStartDist = 0;
  double _pinchStartScale = 1.0;
  Offset _pinchStartFocalLocal = Offset.zero;
  Offset _pinchStartPan = Offset.zero;

  @override
  void initState() {
    super.initState();
    _mediaService = MediaService(widget.connectionManager);
    _deckService = DeckService(widget.connectionManager);
    _lastTransportMode = widget.connectionManager.status.mode;
    widget.connectionManager.addListener(_onConnectionStateChanged);

    NativeMediaBridge.setCallbacks(
      onDecodeError: _handleH264DecodeError,
      onDecodeStats: (stats) {
        if (!mounted) return;
        final decMs = (stats['avgDecodeMs'] is num) ? (stats['avgDecodeMs'] as num).toDouble() : null;
        final drop = (stats['droppedFrames'] is int) ? stats['droppedFrames'] as int : 0;
        final fps = (stats['decodedFps'] is num) ? (stats['decodedFps'] as num).toDouble() : null;
        _lastDecodeMs = decMs;
        _lastDecodeDrop = drop;
        debugPrint(
          '[CoreDeck 2ndMonitor Android] fps=${fps?.toStringAsFixed(1) ?? "?"} '
          'dec=${decMs?.toStringAsFixed(1) ?? "?"}ms drop=$drop',
        );
      },
    );

    WidgetsBinding.instance.addObserver(this);
    widget.jarvisController?.monitorSwitchRequest.addListener(_onJarvisMonitorSwitch);
    _enforceSensorLandscape();
    _scheduleToolbarAutoHide();
    _initPrefsAndConnect();
  }

  void _enforceSensorLandscape() {
    NativeMediaBridge.setScreenOrientation('sensor_landscape');
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      _enforceSensorLandscape();
    }
  }

  @override
  void dispose() {
    widget.jarvisController?.monitorSwitchRequest.removeListener(_onJarvisMonitorSwitch);
    WidgetsBinding.instance.removeObserver(this);
    _holdTimer?.cancel();
    _singleTapTimer?.cancel();
    _volumeDebounce?.cancel();
    _toolbarAutoHideTimer?.cancel();
    widget.connectionManager.removeListener(_onConnectionStateChanged);
    NativeMediaBridge.setErrorCallback(null);
    NativeMediaBridge.disposeH264Decoder();
    _transformController.dispose();
    _viewportZoomNotifier.dispose();
    _holdRingNotifier.dispose();
    _kbController.dispose();
    _kbFocusNode.dispose();
    _closeStream();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    NativeMediaBridge.setScreenOrientation('portrait');
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    super.dispose();
  }

  void _applyZoomPan(double scale, Offset pan) {
    final safeScale = scale < 1.0 ? 1.0 : scale;
    final safePan = safeScale <= 1.0001 ? Offset.zero : pan;
    _zoomScale = safeScale;
    _panOffset = safePan;
    _viewportZoomNotifier.value = (scale: safeScale, pan: safePan);
    final matrix = Matrix4.identity()
      ..translateByDouble(safePan.dx, safePan.dy, 0, 1)
      ..scaleByDouble(safeScale, safeScale, 1, 1);
    _transformController.value = matrix;
  }

  void _resetZoom() {
    _applyZoomPan(1.0, Offset.zero);
  }

  void _onConnectionStateChanged() {
    if (!mounted) return;
    final currentMode = widget.connectionManager.status.mode;
    if (currentMode != _lastTransportMode) {
      _lastTransportMode = currentMode;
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
    _h264Initializing = false;
    _h264InitGen++;
    _pendingInitH264Frames.clear();
    NativeMediaBridge.disposeH264Decoder();
    setState(() {
      _h264TextureId = null;
      _statusMessage = 'Beralih ke mode MJPEG aman...';
    });
    _openStream(_selectedDisplay);
  }

  void _scheduleToolbarAutoHide() {
    _toolbarAutoHideTimer?.cancel();
    if (!_showOverlay || _showKeyboard || _monitorMenuOpen) return;
    _toolbarAutoHideTimer = Timer(_toolbarAutoHideDuration, () {
      if (!mounted || !_showOverlay || _showKeyboard || _monitorMenuOpen) return;
      setState(() => _showOverlay = false);
    });
  }

  void _revealToolbar() {
    if (!mounted) return;
    if (!_showOverlay) {
      setState(() => _showOverlay = true);
    }
    _scheduleToolbarAutoHide();
  }

  Future<void> _toggleGpuMode() async {
    final next = _gpuMode == DisplayGpuMode.eco ? DisplayGpuMode.turbo : DisplayGpuMode.eco;
    HapticFeedback.selectionClick();
    setState(() => _gpuMode = next);
    _scheduleToolbarAutoHide();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefGpuModeKey, next.name);
    await _openStream(_selectedDisplay);
  }

  Future<void> _toggleInputMode() async {
    final next = _inputMode == DisplayInputMode.touch
        ? DisplayInputMode.cursor
        : DisplayInputMode.touch;
    HapticFeedback.lightImpact();
    setState(() => _inputMode = next);
    _scheduleToolbarAutoHide();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefInputModeKey, next.name);
  }

  Future<void> _loadAudioQuickState() async {
    try {
      final snap = await _deckService.getAudioSnapshot();
      if (!mounted) return;
      setState(() {
        _pcVolumePercent = snap.masterVolumePercent.clamp(0, 100);
        _lastVolumeHapticStep = _pcVolumePercent ~/ 5;
        _pcMicMuted = snap.micMuted;
      });
    } catch (_) {}
  }

  void _onSideVolumeChanged(double rawPercent) {
    final pct = rawPercent.round().clamp(0, 100);
    final step = pct ~/ 5;
    if (step != _lastVolumeHapticStep) {
      _lastVolumeHapticStep = step;
      HapticFeedback.selectionClick();
    }
    setState(() => _pcVolumePercent = pct);
    _volumeDebounce?.cancel();
    _volumeDebounce = Timer(const Duration(milliseconds: 70), () {
      _deckService.setMasterAudio(volumePercent: pct, mute: pct == 0 ? true : false).catchError((_) {});
    });
  }

  Future<void> _toggleSideMicMute() async {
    HapticFeedback.lightImpact();
    try {
      final muted = await _deckService.toggleMicMute(toggle: true);
      if (mounted) setState(() => _pcMicMuted = muted);
    } catch (_) {}
  }

  void _sendMoveWindowMonitor(String direction) {
    HapticFeedback.selectionClick();
    _deckService.sendKeyboardCombo(['WIN', 'SHIFT', direction]);
    _scheduleToolbarAutoHide();
  }

  void _sendAppTextZoom(String key) {
    HapticFeedback.selectionClick();
    _deckService.sendKeyboardCombo(['CTRL', key]);
  }

  Future<void> _initPrefsAndConnect() async {
    final prefs = await SharedPreferences.getInstance();
    final savedFit = prefs.getString(_prefFitModeKey);
    final savedFps = prefs.getString(_prefFpsOverrideKey);
    final savedGpu = prefs.getString(_prefGpuModeKey);
    final savedInput = prefs.getString(_prefInputModeKey);
    final savedSens = prefs.getDouble(_prefTouchpadSensKey);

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
        _gpuMode = savedGpu == DisplayGpuMode.turbo.name
            ? DisplayGpuMode.turbo
            : DisplayGpuMode.eco;
        _inputMode = savedInput == DisplayInputMode.cursor.name
            ? DisplayInputMode.cursor
            : DisplayInputMode.touch;
        if (savedSens != null) {
          _cursorSensitivity = savedSens.clamp(0.6, 3.5);
        }
      });
    }

    _loadAudioQuickState();
    await _initAndConnect();
  }

  Future<void> _cycleFitMode() async {
    final next = switch (_fitMode) {
      DisplayFitMode.fit => DisplayFitMode.fill,
      DisplayFitMode.fill => DisplayFitMode.stretch,
      DisplayFitMode.stretch => DisplayFitMode.fit,
    };
    HapticFeedback.selectionClick();
    _resetZoom();
    setState(() => _fitMode = next);
    _scheduleToolbarAutoHide();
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
    _scheduleToolbarAutoHide();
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
        quality: 86,
        bitrateKbps: isUsb ? 16000 : 12000,
        label: _fpsOverride == DisplayFpsOverride.auto ? 'Auto·60' : '60',
      );
    }
    return (
      fps: 30,
      maxWidth: 1280,
      quality: 74,
      bitrateKbps: isUsb ? 7500 : 5500,
      label: _fpsOverride == DisplayFpsOverride.auto ? 'Auto·30' : '30',
    );
  }

  void _openSoftKeyboard() {
    if (!mounted) return;
    if (!_showKeyboard) {
      setState(() => _showKeyboard = true);
    } else if (_kbFocusNode.hasFocus) {
      // If Android IME was dismissed via system Back/hide button while TextField kept focus,
      // unfocus first so EditableText cleanly re-attaches TextInputConnection on next frame.
      _kbFocusNode.unfocus();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_showKeyboard) return;
      FocusScope.of(context).requestFocus(_kbFocusNode);
      // Wait briefly for Flutter's focus microtask -> TextInput.setClient before TextInput.show
      Future<void>.delayed(const Duration(milliseconds: 60), () {
        if (!mounted || !_showKeyboard) return;
        if (!_kbFocusNode.hasFocus) {
          FocusScope.of(context).requestFocus(_kbFocusNode);
        }
        SystemChannels.textInput.invokeMethod<void>('TextInput.show');
      });
    });
  }

  void _closeSoftKeyboard() {
    _lastManualKeyboardClose = DateTime.now();
    _kbFocusNode.unfocus();
    SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
    if (mounted && _showKeyboard) {
      setState(() => _showKeyboard = false);
    }
  }

  void _sendKeyboardText({bool withEnter = false}) {
    final text = _kbController.text;
    if (text.isNotEmpty) {
      _deckService.sendKeyboardText(text);
      _kbController.clear();
    }
    if (withEnter) {
      _deckService.sendKeyboardCombo(const ['ENTER']);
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
    if (_h264Initializing && _h264TexWidth == width && _h264TexHeight == height) {
      return;
    }

    final gen = ++_h264InitGen;
    _h264Initializing = true;
    _h264TexWidth = width;
    _h264TexHeight = height;

    final texId = await NativeMediaBridge.createH264Decoder(width: width, height: height);
    if (!mounted || gen != _h264InitGen) return;
    _h264Initializing = false;
    if (texId != null) {
      final buffered = List<Uint8List>.from(_pendingInitH264Frames);
      _pendingInitH264Frames.clear();
      setState(() {
        _h264TextureId = texId;
        _h264TexWidth = width;
        _h264TexHeight = height;
        _currentJpegFrame = null;
        _statusMessage = null;
      });
      // Immediately feed buffered initial keyframe + frames so video renders without waiting for 2nd IDR
      for (final frame in buffered) {
        NativeMediaBridge.decodeH264Frame(frame);
      }
    } else {
      _pendingInitH264Frames.clear();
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
        gpuMode: _gpuMode.name,
      );
      _ws = ws;
      _wsSub = ws.stream.listen(
        (event) {
          if (event is Uint8List || event is List<int>) {
            final bytes = event is Uint8List ? event : Uint8List.fromList(event as List<int>);
            if (bytes.length < 4) return;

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
            } else if (_preferH264) {
              // Buffer initial H.264 frames while MediaCodec SurfaceProducer finishes async init
              if (_pendingInitH264Frames.length >= 6) {
                _pendingInitH264Frames.removeAt(0);
              }
              _pendingInitH264Frames.add(bytes);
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
                  final engine = (map['engine'] ?? '').toString();

                  if (mounted) {
                    setState(() {
                      if (w > 0 && h > 0) _sourceSize = Size(w, h);
                      _activeCodecLabel = codec == 'h264' ? 'H.264' : 'JPG';
                      _activeEngineName = engine;
                    });
                  }
                  if (codec == 'h264') {
                    _ensureH264Decoder(sw, sh);
                  } else {
                    _h264Initializing = false;
                    _h264InitGen++;
                    _pendingInitH264Frames.clear();
                    NativeMediaBridge.disposeH264Decoder();
                    if (mounted) setState(() => _h264TextureId = null);
                  }
                } else if (type == 'stream_stats') {
                  final capMs = (map['avgCaptureMs'] is num) ? (map['avgCaptureMs'] as num).toDouble() : 0.0;
                  final qMs = (map['avgQueueMs'] is num) ? (map['avgQueueMs'] as num).toDouble() : 0.0;
                  final sendMs = (map['avgSendMs'] is num) ? (map['avgSendMs'] as num).toDouble() : 0.0;
                  final drop = (map['droppedFrames'] is int) ? map['droppedFrames'] as int : 0;
                  final decPart = _lastDecodeMs != null ? ' · dec ${_lastDecodeMs!.toStringAsFixed(1)}ms' : '';
                  final summary =
                      'cap ${capMs.toStringAsFixed(0)}ms · q ${qMs.toStringAsFixed(1)}ms · '
                      'send ${sendMs.toStringAsFixed(1)}ms$decPart · drop ${drop + _lastDecodeDrop}';
                  debugPrint('[CoreDeck 2ndMonitor Perf] $_activeEngineName | $summary');
                  if (mounted) {
                    setState(() => _perfSummary = summary);
                  }
                } else if (DisplayTouchMapper.shouldAutoShowKeyboard(map)) {
                  // Ignore stale events right after user manually dismissed the keyboard
                  if (DateTime.now().difference(_lastManualKeyboardClose).inMilliseconds > 350) {
                    _openSoftKeyboard();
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
    _pendingInitH264Frames.clear();
    await _wsSub?.cancel();
    _wsSub = null;
    try {
      await _ws?.sink.close();
    } catch (_) {}
    _ws = null;
  }

  void _onJarvisMonitorSwitch() {
    final idx = widget.jarvisController?.monitorSwitchRequest.value;
    if (idx != null && mounted && _displays.isNotEmpty) {
      _switchDisplay(idx.clamp(0, _displays.length - 1));
    }
  }

  void _switchDisplay(int index) {
    final disp = (index >= 0 && index < _displays.length) ? _displays[index] : null;
    _resetZoom();
    setState(() {
      _selectedDisplay = index;
      if (disp != null) {
        _sourceSize = Size(disp.width.toDouble(), disp.height.toDouble());
      }
    });
    _ws?.sink.add(jsonEncode({'type': 'select_display', 'displayIndex': index}));
  }

  RenderBox? _getVideoRenderBox() {
    final ro = _videoViewportKey.currentContext?.findRenderObject();
    return (ro is RenderBox && ro.hasSize) ? ro : null;
  }

  void _sendTouchGlobal(String action, Offset globalPos, {int dy = 0, int dx = 0}) {
    final ws = _ws;
    final box = _getVideoRenderBox();
    if (ws == null || box == null) return;

    if (action == 'move') {
      final now = DateTime.now();
      if (now.difference(_lastMoveSent).inMilliseconds < 14) return;
      _lastMoveSent = now;
    }

    // Exact RenderBox local position -> current clamped (zoomScale, panOffset) -> Fit/Fill/Stretch rect
    final localInViewport = box.globalToLocal(globalPos);
    final norm = DisplayTouchMapper.mapTouchToNormalized(
      localPos: localInViewport,
      boxSize: box.size,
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

  void _sendCursorAction(String action, {int dx = 0, int dy = 0}) {
    final ws = _ws;
    if (ws == null) return;
    if (action == 'move') {
      final now = DateTime.now();
      if (now.difference(_lastMoveSent).inMilliseconds < 12) return;
      _lastMoveSent = now;
    }
    ws.sink.add(jsonEncode({
      'type': 'cursor',
      'action': action,
      if (dx != 0) 'dx': dx,
      if (dy != 0) 'dy': dy,
    }));
  }

  void _flushCursorMoveDelta({bool force = false}) {
    final now = DateTime.now();
    if (!force && now.difference(_lastMoveSent).inMilliseconds < 12) return;
    final dx = _accumCursorDx.round();
    final dy = _accumCursorDy.round();
    if (dx == 0 && dy == 0) return;
    _accumCursorDx -= dx;
    _accumCursorDy -= dy;
    _lastMoveSent = now;
    _ws?.sink.add(jsonEncode({
      'type': 'cursor',
      'action': 'move',
      'dx': dx.clamp(-220, 220),
      'dy': dy.clamp(-220, 220),
    }));
  }

  void _handleDoubleTapZoomAt(Offset globalPos) {
    final box = _getVideoRenderBox();
    if (box == null) return;
    final local = box.globalToLocal(globalPos);
    final res = DisplayTouchMapper.computeDoubleTapZoom(
      localFocal: local,
      currentScale: _zoomScale,
      boxSize: box.size,
      sourceSize: _sourceSize,
      fitMode: _fitMode,
      targetScale: 2.0,
    );
    HapticFeedback.lightImpact();
    _applyZoomPan(res.scale, res.pan);
  }

  Offset _clampPan(Offset pan, double scale, Size boxSize) {
    return DisplayTouchMapper.clampPanForViewport(
      pan: pan,
      scale: scale,
      boxSize: boxSize,
      sourceSize: _sourceSize,
      fitMode: _fitMode,
    );
  }

  Future<void> _confirmExitSecondScreen() async {
    if (!mounted) return;
    final shouldExit = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF14161B),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: const BorderSide(color: Color(0xFF23262F)),
        ),
        title: const Text(
          'Keluar dari 2nd Monitor?',
          style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600),
        ),
        content: const Text(
          'Stream layar ke HP akan dihentikan.',
          style: TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Batal'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Keluar'),
          ),
        ],
      ),
    );
    if (shouldExit == true && mounted) {
      Navigator.of(context).pop();
    }
  }

  void _anchorPinchFromActivePointers() {
    if (_activePointersGlobal.length < 2) return;
    final box = _getVideoRenderBox();
    final pts = _activePointersGlobal.values.take(2).toList();
    final p0 = box != null ? box.globalToLocal(pts[0]) : pts[0];
    final p1 = box != null ? box.globalToLocal(pts[1]) : pts[1];

    _pinchStartDist = (p0 - p1).distance.clamp(1.0, 10000.0);
    _pinchStartScale = _zoomScale;
    _pinchStartFocalLocal = (p0 + p1) / 2.0;
    _pinchStartPan = _panOffset;
  }

  // --- Natural Mobile Pointer State Machine (Touch Direct + Cursor Trackpad + Pinch + Double-Tap Zoom) ---
  void _onPointerDown(PointerDownEvent e) {
    _activePointersGlobal[e.pointer] = e.position;

    if (_activePointersGlobal.length >= 2) {
      _holdTimer?.cancel();
      _singleTapTimer?.cancel();
      if (_gestureState == _SingleGestureState.dragging) {
        if (_inputMode == DisplayInputMode.cursor) {
          _sendCursorAction('up');
        } else {
          _sendTouchGlobal('up', _lastGlobalPos);
        }
      }
      _holdRingNotifier.value = null;
      _anchorPinchFromActivePointers();
      _twoFingerDownAt = DateTime.now();
      _twoFingerMoved = false;
      final pts = _activePointersGlobal.values.take(2).toList();
      _twoFingerLastMid = (pts[0] + pts[1]) / 2.0;
      _accumScrollDx = 0;
      _accumScrollDy = 0;
      _gestureState = _inputMode == DisplayInputMode.cursor
          ? _SingleGestureState.twoFingerPending
          : _SingleGestureState.pinching;
      return;
    }

    // 1-finger touch started
    _primaryPointer = e.pointer;
    _downGlobalPos = e.position;
    _lastGlobalPos = e.position;
    _accumScrollDx = 0;
    _accumScrollDy = 0;
    _accumCursorDx = 0;
    _accumCursorDy = 0;
    _gestureState = _SingleGestureState.pending;

    _holdTimer?.cancel();
    _holdTimer = Timer(_holdDuration, () {
      if (!mounted || _gestureState != _SingleGestureState.pending) return;
      HapticFeedback.lightImpact();
      _gestureState = _SingleGestureState.holdArmed;
      final box = _getVideoRenderBox();
      _holdRingNotifier.value = box != null ? box.globalToLocal(_downGlobalPos) : _downGlobalPos;
    });
  }

  void _onPointerMove(PointerMoveEvent e) {
    if (!_activePointersGlobal.containsKey(e.pointer)) return;
    _activePointersGlobal[e.pointer] = e.position;

    if (_gestureState == _SingleGestureState.twoFingerPending ||
        _gestureState == _SingleGestureState.twoFingerScrolling ||
        _gestureState == _SingleGestureState.pinching) {
      if (_activePointersGlobal.length < 2) return;
      final box = _getVideoRenderBox();
      if (box == null) return;

      final pts = _activePointersGlobal.values.take(2).toList();
      final p0 = box.globalToLocal(pts[0]);
      final p1 = box.globalToLocal(pts[1]);
      final curDist = (p0 - p1).distance.clamp(1.0, 10000.0);
      final curFocal = (p0 + p1) / 2.0;
      final curMidGlobal = (pts[0] + pts[1]) / 2.0;

      if (_gestureState == _SingleGestureState.twoFingerPending) {
        final distDelta = (curDist - _pinchStartDist).abs();
        final midDelta = (curFocal - _pinchStartFocalLocal).distance;
        if (distDelta > 18.0) {
          _twoFingerMoved = true;
          _gestureState = _SingleGestureState.pinching;
        } else if (midDelta > 10.0) {
          _twoFingerMoved = true;
          _gestureState = _SingleGestureState.twoFingerScrolling;
        } else {
          return;
        }
      }

      if (_gestureState == _SingleGestureState.twoFingerScrolling) {
        final midDelta = curMidGlobal - _twoFingerLastMid;
        _twoFingerLastMid = curMidGlobal;
        _feedCursorScrollDelta(midDelta);
        return;
      }

      // Pinch-to-zoom (Touch & Cursor mode)
      final step = DisplayTouchMapper.computePinchStep(
        startScale: _pinchStartScale,
        startPan: _pinchStartPan,
        startFocalLocal: _pinchStartFocalLocal,
        startDist: _pinchStartDist,
        currentFocalLocal: curFocal,
        currentDist: curDist,
        boxSize: box.size,
        sourceSize: _sourceSize,
        fitMode: _fitMode,
      );
      _applyZoomPan(step.scale, step.pan);
      return;
    }

    if (e.pointer != _primaryPointer) return;
    final delta = e.position - _lastGlobalPos;
    _lastGlobalPos = e.position;

    switch (_gestureState) {
      case _SingleGestureState.pending:
        if ((e.position - _downGlobalPos).distance > _moveSlopPx) {
          _holdTimer?.cancel();
          if (_inputMode == DisplayInputMode.cursor) {
            _gestureState = _SingleGestureState.cursorMoving;
            _accumCursorDx += delta.dx * _cursorSensitivity;
            _accumCursorDy += delta.dy * _cursorSensitivity;
            _flushCursorMoveDelta();
          } else {
            _gestureState = _SingleGestureState.scrolling;
            _feedScrollDelta(delta, e.position);
          }
        }
        break;

      case _SingleGestureState.scrolling:
        _feedScrollDelta(delta, e.position);
        break;

      case _SingleGestureState.cursorMoving:
        _accumCursorDx += delta.dx * _cursorSensitivity;
        _accumCursorDy += delta.dy * _cursorSensitivity;
        _flushCursorMoveDelta();
        break;

      case _SingleGestureState.holdArmed:
        if ((e.position - _downGlobalPos).distance > _moveSlopPx) {
          HapticFeedback.selectionClick();
          _gestureState = _SingleGestureState.dragging;
          _holdRingNotifier.value = null;
          if (_inputMode == DisplayInputMode.cursor) {
            _sendCursorAction('down');
            _accumCursorDx += delta.dx * _cursorSensitivity;
            _accumCursorDy += delta.dy * _cursorSensitivity;
            _flushCursorMoveDelta(force: true);
          } else {
            _sendTouchGlobal('down', _downGlobalPos);
            _sendTouchGlobal('move', e.position);
          }
        }
        break;

      case _SingleGestureState.dragging:
        if (_inputMode == DisplayInputMode.cursor) {
          _accumCursorDx += delta.dx * _cursorSensitivity;
          _accumCursorDy += delta.dy * _cursorSensitivity;
          _flushCursorMoveDelta();
        } else {
          _sendTouchGlobal('move', e.position);
        }
        break;

      case _SingleGestureState.idle:
      case _SingleGestureState.twoFingerPending:
      case _SingleGestureState.twoFingerScrolling:
      case _SingleGestureState.pinching:
        break;
    }
  }

  void _feedScrollDelta(Offset delta, Offset globalPos) {
    _accumScrollDy += delta.dy * 4.0;
    _accumScrollDx += -delta.dx * 3.5;

    final dy = _accumScrollDy.round();
    final dx = _accumScrollDx.round();
    if (dy.abs() >= 18 || dx.abs() >= 24) {
      final sendDy = dy.abs() >= 18 ? dy.clamp(-480, 480) : 0;
      final sendDx = dx.abs() >= 24 ? dx.clamp(-480, 480) : 0;
      if (sendDy != 0) _accumScrollDy -= dy;
      if (sendDx != 0) _accumScrollDx -= dx;
      _sendTouchGlobal('scroll', globalPos, dy: sendDy, dx: sendDx);
    }
  }

  void _feedCursorScrollDelta(Offset delta) {
    _accumScrollDy += delta.dy * 4.2;
    _accumScrollDx += -delta.dx * 3.5;

    final dy = _accumScrollDy.round();
    final dx = _accumScrollDx.round();
    if (dy.abs() >= 18 || dx.abs() >= 24) {
      final sendDy = dy.abs() >= 18 ? dy.clamp(-480, 480) : 0;
      final sendDx = dx.abs() >= 24 ? dx.clamp(-480, 480) : 0;
      if (sendDy != 0) _accumScrollDy -= dy;
      if (sendDx != 0) _accumScrollDx -= dx;
      _sendCursorAction('scroll', dy: sendDy, dx: sendDx);
    }
  }

  void _onPointerUpOrCancel(int pointer, Offset globalPos, {bool cancelled = false}) {
    _activePointersGlobal.remove(pointer);
    _holdRingNotifier.value = null;

    if (_gestureState == _SingleGestureState.twoFingerPending ||
        _gestureState == _SingleGestureState.twoFingerScrolling ||
        _gestureState == _SingleGestureState.pinching) {
      if (!cancelled &&
          _gestureState == _SingleGestureState.twoFingerPending &&
          !_twoFingerMoved &&
          DateTime.now().difference(_twoFingerDownAt).inMilliseconds <= 240 &&
          _activePointersGlobal.isEmpty) {
        // 2-finger tap in Cursor Mode -> Right Click!
        HapticFeedback.lightImpact();
        _sendCursorAction('right_click');
      }

      if (_activePointersGlobal.isEmpty) {
        _gestureState = _SingleGestureState.idle;
      } else if (_activePointersGlobal.length >= 2) {
        _anchorPinchFromActivePointers();
      }
      return;
    }

    if (pointer != _primaryPointer) return;
    _holdTimer?.cancel();

    if (!cancelled) {
      switch (_gestureState) {
        case _SingleGestureState.pending:
          final now = DateTime.now();
          final isDoubleTap = now.difference(_lastTapAt) <= _doubleTapWindow &&
              (globalPos - _lastTapGlobalPos).distance <= _doubleTapSlopPx;
          if (isDoubleTap) {
            _singleTapTimer?.cancel();
            _lastTapAt = DateTime.fromMillisecondsSinceEpoch(0);
            _handleDoubleTapZoomAt(globalPos);
          } else {
            _lastTapAt = now;
            _lastTapGlobalPos = globalPos;
            final tapPos = globalPos;
            final tapInputMode = _inputMode;
            _singleTapTimer?.cancel();
            _singleTapTimer = Timer(_doubleTapWindow, () {
              if (!mounted) return;
              HapticFeedback.selectionClick();
              if (tapInputMode == DisplayInputMode.cursor) {
                _sendCursorAction('tap');
              } else {
                _sendTouchGlobal('tap', tapPos);
              }
            });
          }
          break;
        case _SingleGestureState.holdArmed:
          HapticFeedback.lightImpact();
          if (_inputMode == DisplayInputMode.cursor) {
            _sendCursorAction('right_click');
          } else {
            _sendTouchGlobal('right_click', _downGlobalPos);
          }
          break;
        case _SingleGestureState.dragging:
          HapticFeedback.selectionClick();
          if (_inputMode == DisplayInputMode.cursor) {
            _flushCursorMoveDelta(force: true);
            _sendCursorAction('up');
          } else {
            _sendTouchGlobal('up', globalPos);
          }
          break;
        case _SingleGestureState.cursorMoving:
          _flushCursorMoveDelta(force: true);
          break;
        case _SingleGestureState.scrolling:
        case _SingleGestureState.idle:
        case _SingleGestureState.twoFingerPending:
        case _SingleGestureState.twoFingerScrolling:
        case _SingleGestureState.pinching:
          break;
      }
    } else if (_gestureState == _SingleGestureState.dragging) {
      if (_inputMode == DisplayInputMode.cursor) {
        _sendCursorAction('up');
      } else {
        _sendTouchGlobal('up', globalPos);
      }
    }

    _primaryPointer = null;
    _gestureState = _SingleGestureState.idle;
  }

  Widget _buildDisplaySurface(Size boxSize) {
    if (_h264TextureId == null && _currentJpegFrame == null) {
      return Center(
        child: Text(
          _statusMessage ?? 'Menunggu frame...',
          style: const TextStyle(color: Colors.white70, fontSize: 13),
        ),
      );
    }

    final Widget mediaChild = _h264TextureId != null
        ? Texture(
            key: ValueKey<int>(_h264TextureId!),
            textureId: _h264TextureId!,
            filterQuality: FilterQuality.medium,
          )
        : Image.memory(
            _currentJpegFrame!,
            fit: BoxFit.fill,
            gaplessPlayback: true,
            filterQuality: FilterQuality.medium,
          );

    // Direct screen-space Positioned.fromRect layout (ZERO Transform matrix layer and ZERO
    // redundant outer RepaintBoundary around TextureBox) so Android Impeller composites the
    // hardware SurfaceProducer texture at exact viewport pixel bounds without right-side clipping.
    return ClipRect(
      child: ValueListenableBuilder<({double scale, Offset pan})>(
        valueListenable: _viewportZoomNotifier,
        child: mediaChild,
        builder: (_, viewport, child) {
          final rect = DisplayTouchMapper.computeTransformedRect(
            boxSize: boxSize,
            sourceSize: _sourceSize,
            fitMode: _fitMode,
            scale: viewport.scale,
            pan: viewport.pan,
          );
          return Stack(
            fit: StackFit.expand,
            clipBehavior: Clip.none,
            children: [
              Positioned.fromRect(
                rect: rect,
                child: child!,
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildMonitorPicker(Color accent) {
    final safeIdx = _selectedDisplay.clamp(0, _displays.length - 1);
    final active = _displays[safeIdx];
    final shortTag = 'Mon ${active.index + 1}';

    return PopupMenuButton<int>(
      tooltip: 'Pilih Monitor',
      color: const Color(0xFF14161B),
      elevation: 10,
      offset: const Offset(0, 34),
      constraints: const BoxConstraints(minWidth: 192, maxWidth: 212),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(11),
        side: const BorderSide(color: Color(0xFF23262F), width: 1),
      ),
      onOpened: () {
        _monitorMenuOpen = true;
        _toolbarAutoHideTimer?.cancel();
      },
      onCanceled: () {
        _monitorMenuOpen = false;
        _scheduleToolbarAutoHide();
      },
      onSelected: (idx) {
        _monitorMenuOpen = false;
        HapticFeedback.selectionClick();
        _switchDisplay(idx);
        _scheduleToolbarAutoHide();
      },
      itemBuilder: (_) => [
        for (final d in _displays)
          PopupMenuItem<int>(
            value: d.index,
            height: 44,
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
              decoration: BoxDecoration(
                color: d.index == safeIdx
                    ? const Color(0xFF10B981).withValues(alpha: 0.12)
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: d.index == safeIdx
                      ? const Color(0xFF10B981).withValues(alpha: 0.4)
                      : Colors.transparent,
                  width: 1,
                ),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          'Monitor ${d.index + 1} (${d.isPrimary ? "Utama" : (d.isVirtualLikely ? "Virtual" : "Eksternal")})',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: d.index == safeIdx ? const Color(0xFF10B981) : Colors.white,
                            fontSize: 12.5,
                            fontWeight: d.index == safeIdx ? FontWeight.w700 : FontWeight.w500,
                          ),
                        ),
                        const SizedBox(height: 1),
                        Text(
                          '${d.width}×${d.height}',
                          style: const TextStyle(
                            color: Color(0xFF94A3B8),
                            fontSize: 10.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (d.index == safeIdx) ...[
                    const SizedBox(width: 6),
                    const Icon(Icons.check_rounded, size: 15, color: Color(0xFF10B981)),
                  ],
                ],
              ),
            ),
          ),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(
          color: const Color(0xFF14161B),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: const Color(0xFF23262F), width: 1),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.monitor_rounded, size: 13, color: Color(0xFF10B981)),
            const SizedBox(width: 5),
            Text(
              shortTag,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(width: 2),
            const Icon(Icons.keyboard_arrow_down_rounded, size: 15, color: Color(0xFF94A3B8)),
          ],
        ),
      ),
    );
  }

  Widget _buildLeftLetterboxPanel(double barWidth, Color accent) {
    final panelWidth = (barWidth - 8).clamp(38.0, 56.0);
    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 52, 4, 14),
        child: SizedBox(
          width: panelWidth,
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
            decoration: BoxDecoration(
              color: const Color(0xCC14161B),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0xFF23262F)),
            ),
            child: Column(
              children: [
                Icon(
                  _pcVolumePercent == 0 ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                  size: 14,
                  color: _pcVolumePercent == 0 ? const Color(0xFFF87171) : accent,
                ),
                const SizedBox(height: 2),
                Text(
                  '$_pcVolumePercent',
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 9.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                Expanded(
                  child: RotatedBox(
                    quarterTurns: 3,
                    child: SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        trackHeight: 4,
                        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                        overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                        activeTrackColor: accent,
                        inactiveTrackColor: const Color(0xFF23262F),
                        thumbColor: accent,
                      ),
                      child: Slider(
                        value: _pcVolumePercent.toDouble(),
                        min: 0,
                        max: 100,
                        onChanged: _onSideVolumeChanged,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                Tooltip(
                  message: _pcMicMuted ? 'Unmute Mic PC' : 'Mute Mic PC',
                  child: InkWell(
                    borderRadius: BorderRadius.circular(9),
                    onTap: _toggleSideMicMute,
                    child: Container(
                      width: 32,
                      height: 32,
                      decoration: BoxDecoration(
                        color: (_pcMicMuted ? const Color(0xFFF87171) : accent).withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(9),
                        border: Border.all(
                          color: (_pcMicMuted ? const Color(0xFFF87171) : accent).withValues(alpha: 0.45),
                        ),
                      ),
                      child: Icon(
                        _pcMicMuted ? Icons.mic_off_rounded : Icons.mic_rounded,
                        size: 16,
                        color: _pcMicMuted ? const Color(0xFFF87171) : accent,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildRightLetterboxPanel(double barWidth, Color accent) {
    final panelWidth = (barWidth - 8).clamp(40.0, 62.0);
    final isCursor = _inputMode == DisplayInputMode.cursor;
    return Align(
      alignment: Alignment.centerRight,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 52, 4, 14),
        child: SizedBox(
          width: panelWidth,
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 4),
            decoration: BoxDecoration(
              color: const Color(0xCC14161B),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0xFF23262F)),
            ),
            child: Column(
              children: [
                // Smooth Vertical Scroll Strip
                Expanded(
                  child: Tooltip(
                    message: 'Scroll Strip (geser atas/bawah)',
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onVerticalDragStart: (_) {
                        _stripScrollAccum = 0;
                        _stripHapticAccum = 0;
                      },
                      onVerticalDragUpdate: (details) {
                        _stripScrollAccum += details.delta.dy * 4.5;
                        _stripHapticAccum += details.delta.dy.abs();
                        if (_stripHapticAccum >= 28.0) {
                          _stripHapticAccum = 0;
                          HapticFeedback.selectionClick();
                        }
                        final dy = _stripScrollAccum.round();
                        if (dy.abs() >= 18) {
                          final sendDy = dy.clamp(-480, 480);
                          _stripScrollAccum -= dy;
                          _sendCursorAction('scroll', dy: sendDy);
                        }
                      },
                      child: Container(
                        width: double.infinity,
                        decoration: BoxDecoration(
                          color: const Color(0xFF0A0B0E),
                          borderRadius: BorderRadius.circular(9),
                          border: Border.all(color: const Color(0xFF23262F)),
                        ),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const Icon(Icons.keyboard_arrow_up_rounded, size: 13, color: Color(0xFF64748B)),
                            const SizedBox(height: 3),
                            for (int i = 0; i < 3; i++)
                              Container(
                                margin: const EdgeInsets.symmetric(vertical: 2),
                                width: 14,
                                height: 2,
                                decoration: BoxDecoration(
                                  color: accent.withValues(alpha: 0.45),
                                  borderRadius: BorderRadius.circular(2),
                                ),
                              ),
                            const SizedBox(height: 3),
                            const Icon(Icons.keyboard_arrow_down_rounded, size: 13, color: Color(0xFF64748B)),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                // Quick Touch / Cursor Mode Toggle
                Tooltip(
                  message: isCursor ? 'Cursor Mode (Trackpad)' : 'Touch Mode (Direct)',
                  child: InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: _toggleInputMode,
                    child: Container(
                      width: 34,
                      height: 28,
                      decoration: BoxDecoration(
                        color: isCursor ? accent.withValues(alpha: 0.16) : const Color(0xFF0A0B0E),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: isCursor ? accent : const Color(0xFF23262F),
                        ),
                      ),
                      child: Icon(
                        isCursor ? Icons.mouse_rounded : Icons.touch_app_rounded,
                        size: 15,
                        color: isCursor ? accent : Colors.white70,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 5),
                // Quick Keyboard Button
                Tooltip(
                  message: _showKeyboard ? 'Tutup Keyboard' : 'Buka Keyboard',
                  child: InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: () {
                      HapticFeedback.selectionClick();
                      if (_showKeyboard) {
                        _closeSoftKeyboard();
                      } else {
                        _toolbarAutoHideTimer?.cancel();
                        _openSoftKeyboard();
                      }
                    },
                    child: Container(
                      width: 34,
                      height: 28,
                      decoration: BoxDecoration(
                        color: _showKeyboard ? accent.withValues(alpha: 0.16) : const Color(0xFF0A0B0E),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: _showKeyboard ? accent : const Color(0xFF23262F),
                        ),
                      ),
                      child: Icon(
                        Icons.keyboard_rounded,
                        size: 15,
                        color: _showKeyboard ? accent : Colors.white70,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 5),
                // Mini App Text Zoom: Ctrl + / 0 / -
                Container(
                  width: 34,
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  decoration: BoxDecoration(
                    color: const Color(0xFF0A0B0E),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: const Color(0xFF23262F)),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _MiniZoomBtn(label: '+', onTap: () => _sendAppTextZoom('PLUS')),
                      const Divider(height: 1, thickness: 1, color: Color(0xFF23262F)),
                      _MiniZoomBtn(label: '0', onTap: () => _sendAppTextZoom('0')),
                      const Divider(height: 1, thickness: 1, color: Color(0xFF23262F)),
                      _MiniZoomBtn(label: '−', onTap: () => _sendAppTextZoom('MINUS')),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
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

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _confirmExitSecondScreen();
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        resizeToAvoidBottomInset: false,
        body: Stack(
          fit: StackFit.expand,
          children: [
            // Interactive Display Canvas: exact RenderBox + content-rect-clamped Transform + outer RepaintBoundary
            Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: _onPointerDown,
              onPointerMove: _onPointerMove,
              onPointerUp: (e) => _onPointerUpOrCancel(e.pointer, e.position),
              onPointerCancel: (e) => _onPointerUpOrCancel(e.pointer, e.position, cancelled: true),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final boxSize = Size(constraints.maxWidth, constraints.maxHeight);
                  if (_lastViewportSize != boxSize) {
                    _lastViewportSize = boxSize;
                    if (_zoomScale > 1.0001) {
                      final reclamped = _clampPan(_panOffset, _zoomScale, boxSize);
                      if (reclamped != _panOffset) {
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          if (mounted) _applyZoomPan(_zoomScale, reclamped);
                        });
                      }
                    }
                  }
                  final videoChild = _buildDisplaySurface(boxSize);

                  return SizedBox(
                    key: _videoViewportKey,
                    width: boxSize.width,
                    height: boxSize.height,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        videoChild,
                        ValueListenableBuilder<Offset?>(
                          valueListenable: _holdRingNotifier,
                          builder: (_, ringPos, __) {
                            if (ringPos == null) return const SizedBox.shrink();
                            return Positioned(
                              left: ringPos.dx - 22,
                              top: ringPos.dy - 22,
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
                            );
                          },
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),

          // Letterbox Side Panels (ONLY visible at Fit 1.0x when black bars >= 44dp & keyboard closed).
          // Auto fades out & ignores pointer immediately on pinch/double-tap zoom (> 1.05x) or Fill/Stretch.
          Positioned.fill(
            child: LayoutBuilder(
              builder: (_, constraints) {
                final boxSize = Size(constraints.maxWidth, constraints.maxHeight);
                return ValueListenableBuilder<({double scale, Offset pan})>(
                  valueListenable: _viewportZoomNotifier,
                  builder: (_, viewport, __) {
                    final bars = DisplayTouchMapper.computeLetterboxSideWidths(
                      boxSize: boxSize,
                      sourceSize: _sourceSize,
                      fitMode: _fitMode,
                      zoomScale: viewport.scale,
                    );
                    final showPanels = bars.canShowPanels && !_showKeyboard && !_pausedForGame;
                    return IgnorePointer(
                      ignoring: !showPanels,
                      child: AnimatedOpacity(
                        duration: const Duration(milliseconds: 200),
                        curve: Curves.easeOutCubic,
                        opacity: showPanels ? 1.0 : 0.0,
                        child: Stack(
                          children: [
                            if (bars.left >= 44) _buildLeftLetterboxPanel(bars.left, accent),
                            if (bars.right >= 44) _buildRightLetterboxPanel(bars.right, accent),
                          ],
                        ),
                      ),
                    );
                  },
                );
              },
            ),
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

          // Dockable Edge Handle (top-center flush at top edge when collapsed -> leaves Windows top-right
          // Minimize / Maximize / Close buttons 100% free and unobstructed!)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              ignoring: _showOverlay,
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
                opacity: _showOverlay ? 0.0 : 1.0,
                child: Center(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      HapticFeedback.selectionClick();
                      _revealToolbar();
                    },
                    child: Container(
                      width: 64,
                      height: 20,
                      decoration: BoxDecoration(
                        color: const Color(0xCC14161B),
                        borderRadius: const BorderRadius.vertical(bottom: Radius.circular(9)),
                        border: const Border(
                          left: BorderSide(color: Color(0xFF23262F)),
                          right: BorderSide(color: Color(0xFF23262F)),
                          bottom: BorderSide(color: Color(0xFF23262F)),
                        ),
                      ),
                      child: Center(
                        child: Icon(
                          Icons.keyboard_arrow_down_rounded,
                          size: 16,
                          color: accent,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),

          // Dockable Floating Top Toolbar (slides & fades smoothly; auto-collapses after idle)
          Positioned(
            top: 8,
            right: 10,
            left: 10,
            child: SafeArea(
              child: IgnorePointer(
                ignoring: !_showOverlay,
                child: AnimatedSlide(
                  duration: const Duration(milliseconds: 250),
                  curve: Curves.easeOutCubic,
                  offset: _showOverlay ? Offset.zero : const Offset(0, -0.45),
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 250),
                    curve: Curves.easeOutCubic,
                    opacity: _showOverlay ? 1.0 : 0.0,
                    child: Row(
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: Material(
                            color: const Color(0xE814161B),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(11),
                              side: const BorderSide(color: Color(0xFF23262F)),
                            ),
                            child: IconButton(
                              tooltip: 'Keluar dari 2nd Monitor',
                              visualDensity: VisualDensity.compact,
                              color: Colors.white,
                              icon: const Icon(Icons.arrow_back_rounded, size: 19),
                              onPressed: () {
                                HapticFeedback.selectionClick();
                                _confirmExitSecondScreen();
                              },
                            ),
                          ),
                        ),
                        Expanded(
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                                decoration: BoxDecoration(
                                  color: const Color(0xEE14161B),
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(color: const Color(0xFF23262F)),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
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
                                    if (_displays.isNotEmpty) ...[
                                      const SizedBox(width: 7),
                                      _buildMonitorPicker(accent),
                                    ],
                                    // Compact Win+Shift+Left / Right window transfer across Mon 1 <-> Mon 2
                                    const SizedBox(width: 6),
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: const Color(0xFF0A0B0E),
                                        borderRadius: BorderRadius.circular(8),
                                        border: Border.all(color: const Color(0xFF23262F)),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Tooltip(
                                            message: 'Pindah Window ke Monitor Kiri (Win+Shift+←)',
                                            child: InkWell(
                                              borderRadius: BorderRadius.circular(6),
                                              onTap: () => _sendMoveWindowMonitor('LEFT'),
                                              child: Padding(
                                                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                                child: Icon(Icons.west_rounded, size: 13, color: accent),
                                              ),
                                            ),
                                          ),
                                          Container(width: 1, height: 12, color: const Color(0xFF23262F)),
                                          Tooltip(
                                            message: 'Pindah Window ke Monitor Kanan (Win+Shift+→)',
                                            child: InkWell(
                                              borderRadius: BorderRadius.circular(6),
                                              onTap: () => _sendMoveWindowMonitor('RIGHT'),
                                              child: Padding(
                                                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                                child: Icon(Icons.east_rounded, size: 13, color: accent),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Tooltip(
                                      message: _inputMode == DisplayInputMode.cursor
                                          ? 'Cursor Mode (Trackpad ala Moonlight)'
                                          : 'Touch Mode (Direct Tap & Scroll)',
                                      child: _ToolbarPill(
                                        label: _inputMode == DisplayInputMode.cursor ? 'Cursor' : 'Touch',
                                        icon: _inputMode == DisplayInputMode.cursor
                                            ? Icons.mouse_rounded
                                            : Icons.touch_app_rounded,
                                        accent: _inputMode == DisplayInputMode.cursor
                                            ? const Color(0xFF38BDF8)
                                            : accent,
                                        onTap: _toggleInputMode,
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
                                    Tooltip(
                                      message: _perfSummary.isNotEmpty
                                          ? '$_activeEngineName | $_perfSummary'
                                          : (_activeEngineName.isEmpty
                                              ? 'FPS & Codec'
                                              : 'Engine: $_activeEngineName'),
                                      child: _ToolbarPill(
                                        label: _activeCodecLabel.isNotEmpty
                                            ? '${profile.label} $_activeCodecLabel'
                                            : profile.label,
                                        icon: Icons.speed_rounded,
                                        accent: accent,
                                        onTap: _cycleFpsOverride,
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Tooltip(
                                      message: _gpuMode == DisplayGpuMode.eco
                                          ? 'Mode Eco: Intel UHD (GTX 1650 Ti tidur D3cold)'
                                          : 'Mode Turbo: GTX 1650 Ti NVENC 60 FPS Low-Latency',
                                      child: _ToolbarPill(
                                        label: _gpuMode == DisplayGpuMode.eco ? 'Eco' : 'Turbo',
                                        icon: _gpuMode == DisplayGpuMode.eco
                                            ? Icons.eco_rounded
                                            : Icons.bolt_rounded,
                                        accent: _gpuMode == DisplayGpuMode.eco
                                            ? const Color(0xFF10B981)
                                            : const Color(0xFFF59E0B),
                                        onTap: _toggleGpuMode,
                                      ),
                                    ),
                                    if (widget.audioRoutingController != null) ...[
                                      const SizedBox(width: 6),
                                      AnimatedBuilder(
                                        animation: widget.audioRoutingController!,
                                        builder: (_, __) {
                                          final ctrl = widget.audioRoutingController!;
                                          final mode = ctrl.mode;
                                          return Tooltip(
                                            message: 'Audio Routing: ${mode.description}',
                                            child: _ToolbarPill(
                                              label: mode == AudioRoutingMode.pc
                                                  ? 'PC'
                                                  : (mode == AudioRoutingMode.phone ? 'HP' : 'PC+HP'),
                                              icon: mode == AudioRoutingMode.pc
                                                  ? Icons.volume_up_rounded
                                                  : (mode == AudioRoutingMode.phone
                                                      ? Icons.headphones_rounded
                                                      : Icons.speaker_group_rounded),
                                              accent: mode == AudioRoutingMode.pc
                                                  ? const Color(0xFF94A3B8)
                                                  : accent,
                                              onTap: () {
                                                HapticFeedback.selectionClick();
                                                ctrl.cycleMode();
                                                _scheduleToolbarAutoHide();
                                              },
                                            ),
                                          );
                                        },
                                      ),
                                    ],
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
                                        if (_showKeyboard) {
                                          _closeSoftKeyboard();
                                          _scheduleToolbarAutoHide();
                                        } else {
                                          _toolbarAutoHideTimer?.cancel();
                                          _openSoftKeyboard();
                                        }
                                      },
                                    ),
                                    IconButton(
                                      tooltip: 'Ciutkan Toolbar ke Tepi',
                                      visualDensity: VisualDensity.compact,
                                      color: accent,
                                      icon: const Icon(Icons.keyboard_arrow_up_rounded, size: 19),
                                      onPressed: () {
                                        HapticFeedback.selectionClick();
                                        _toolbarAutoHideTimer?.cancel();
                                        setState(() => _showOverlay = false);
                                      },
                                    ),
                                  ],
                                ),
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

          // Zoom Reset Indicator anchored cleanly at bottom-right (never blocks center or Windows top-right controls)
          Positioned(
            bottom: 12,
            right: 12,
            child: SafeArea(
              top: false,
              child: ValueListenableBuilder<Matrix4>(
                valueListenable: _transformController,
                builder: (_, matrix, __) {
                  final scale = matrix.getMaxScaleOnAxis();
                  if (scale <= 1.03 || _showKeyboard) return const SizedBox.shrink();
                  return _ToolbarPill(
                    label: '${scale.toStringAsFixed(1)}x Reset',
                    icon: Icons.zoom_out_map_rounded,
                    accent: accent,
                    onTap: () {
                      HapticFeedback.lightImpact();
                      _resetZoom();
                    },
                  );
                },
              ),
            ),
          ),

          // Simplified 4-Button Keyboard Overlay (Copy, Paste, Backspace icon, Enter icon)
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
                      Row(
                        children: [
                          Expanded(
                            child: _QuickKeyButton(
                              label: 'Copy',
                              icon: Icons.content_copy_rounded,
                              onTap: () {
                                HapticFeedback.selectionClick();
                                _deckService.sendKeyboardCombo(const ['CTRL', 'C']);
                              },
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: _QuickKeyButton(
                              label: 'Paste',
                              icon: Icons.content_paste_rounded,
                              onTap: () {
                                HapticFeedback.selectionClick();
                                _deckService.sendKeyboardCombo(const ['CTRL', 'V']);
                              },
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: _QuickKeyButton(
                              tooltip: 'Backspace',
                              icon: Icons.backspace_outlined,
                              onTap: () {
                                HapticFeedback.selectionClick();
                                _deckService.sendKeyboardCombo(const ['BACKSPACE']);
                              },
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: _QuickKeyButton(
                              tooltip: 'Enter',
                              icon: Icons.keyboard_return_rounded,
                              onTap: () {
                                HapticFeedback.selectionClick();
                                _deckService.sendKeyboardCombo(const ['ENTER']);
                              },
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _kbController,
                              focusNode: _kbFocusNode,
                              autofocus: true,
                              style: const TextStyle(color: Colors.white, fontSize: 13.5),
                              textInputAction: TextInputAction.send,
                              decoration: InputDecoration(
                                hintText: 'Ketik di sini (terlihat sebelum dikirim)...',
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
                            onPressed: _closeSoftKeyboard,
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

class _QuickKeyButton extends StatelessWidget {
  final String? label;
  final String? tooltip;
  final IconData icon;
  final VoidCallback onTap;

  const _QuickKeyButton({
    this.label,
    this.tooltip,
    required this.icon,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final btn = InkWell(
      borderRadius: BorderRadius.circular(9),
      onTap: onTap,
      child: Container(
        height: 34,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: const Color(0xFF0A0B0E),
          borderRadius: BorderRadius.circular(9),
          border: Border.all(color: const Color(0xFF23262F)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 16, color: Colors.white),
            if (label != null) ...[
              const SizedBox(width: 5),
              Text(
                label!,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ],
        ),
      ),
    );
    return tooltip != null ? Tooltip(message: tooltip!, child: btn) : btn;
  }
}

class _MiniZoomBtn extends StatelessWidget {
  final String label;
  final VoidCallback onTap;

  const _MiniZoomBtn({required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(5),
      onTap: onTap,
      child: SizedBox(
        width: 34,
        height: 20,
        child: Center(
          child: Text(
            label,
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 11,
              fontWeight: FontWeight.w700,
              height: 1.0,
            ),
          ),
        ),
      ),
    );
  }
}
