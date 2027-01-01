import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' show FramePhase;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../core/audio_routing_controller.dart';
import '../../core/auto_hide_tab_prefs.dart';
import '../../core/connection_manager.dart';
import '../../core/deck_service.dart';
import '../../core/hmac_signer.dart';
import '../../core/jarvis_controller.dart';
import '../../core/media_service.dart';
import '../../core/monitor_service.dart';
import '../../core/native_media_bridge.dart';
import '../../core/phone_mic_controller.dart';
import '../../models/deck_feature_models.dart';
import '../../models/deck_models.dart';
import '../../models/virtual_gamepad_layout.dart';
import '../../widgets/glass_dialog.dart';
import '../../widgets/liquid_hold_button.dart';
import '../../widgets/status_badge.dart';
import '../../widgets/tactile_press.dart';
import '../../widgets/virtual_gamepad_overlay.dart';

// Unified 100% Solid Warm Charcoal Matte + Double-Bezel tokens for Qove 2nd Monitor Mode
const Color _kMatteBezelWell = Color(0xFF151413);
const Color _kMatteCanvas = Color(0xFF1C1B1A);
const Color _kMatteSurfaceTop = Color(0xFF2C2A28);
const Color _kMatteSurface = Color(0xFF262523);
const Color _kMatteSurfaceBot = Color(0xFF22211F);
const Color _kMatteElevated = Color(0xFF2E2D2B);
const Color _kMatteField = Color(0xFF1E1D1C);
const Color _kMatteText = Color(0xFFEDE6DA);
const Color _kMatteMuted = Color(0xFF8F887E);
const Color _kMatteAmber = Color(0xFFD9A773);
const Color _kMatteSage = Color(0xFF8FB573);
const Color _kMatteRed = Color(0xFFD16969);
const Color _kMatteBlue = Color(0xFF7FA1C3);
const Color _kMatteHairline = Color.fromRGBO(237, 230, 218, 0.08);
const Color _kMatteHairlineMed = Color.fromRGBO(237, 230, 218, 0.13);
const Color _kMatteCatchLight = Color.fromRGBO(255, 247, 235, 0.14);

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
    final double clampedY;
    if (fitMode == DisplayFitMode.fit) {
      // Keep zoomed/panned Fit surface strictly inside the fitted 16:9 frame so
      // left/right black bars remain as punch-hole safe margins on ultra-wide phones.
      final minX = rect.right - rect.right * safeScale;
      final maxX = rect.left - rect.left * safeScale;
      clampedX = pan.dx.clamp(minX, maxX);

      final minY = rect.bottom - rect.bottom * safeScale;
      final maxY = rect.top - rect.top * safeScale;
      clampedY = pan.dy.clamp(minY, maxY);
      return Offset(clampedX, clampedY);
    }

    if (scaledW <= boxSize.width) {
      // Narrower than viewport: keep video symmetrically centered
      clampedX = (boxSize.width - scaledW) / 2.0 - rect.left * safeScale;
    } else {
      // Wider than viewport: lock left edge <= 0 and right edge >= boxSize.width (zero black bars!)
      final minX = boxSize.width - rect.right * safeScale;
      final maxX = -rect.left * safeScale;
      clampedX = pan.dx.clamp(minX, maxX);
    }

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

  /// Smooths volatile Wi-Fi Ping RTT readings for display in the Monitor badge
  /// using light Exponential Moving Average (raw Ping values still go to client_latency.log).
  static double? smoothPingEma(double? prevEma, int? rawPingMs, {double alpha = 0.28}) {
    if (rawPingMs == null || rawPingMs < 0) return prevEma;
    if (prevEma == null) return rawPingMs.toDouble();
    return prevEma * (1.0 - alpha) + rawPingMs * alpha;
  }

  /// Formats Monitor Mode latency pill strings (`Ping Xms` & `Video Yms`, or
  /// uppercase 3-letter RTSS style `NET Xms` / `VID Yms` when [rtssStyle] is true).
  static ({String pingText, String? videoText, String combinedText}) formatLatencyLabels({
    required int? pingMs,
    required double? videoDecodeMs,
    required String fallbackModeLabel,
    bool rtssStyle = false,
  }) {
    final pingPrefix = rtssStyle ? 'NET' : 'Ping';
    final videoPrefix = rtssStyle ? 'VID' : 'Video';
    final ping = pingMs != null ? '$pingPrefix ${pingMs}ms' : fallbackModeLabel;
    final video = videoDecodeMs != null
        ? '$videoPrefix ${videoDecodeMs.toStringAsFixed(0)}ms'
        : null;
    final combined = video != null ? '$ping  $video' : ping;
    return (pingText: ping, videoText: video, combinedText: combined);
  }

  /// Formats compact monospace Mini Live HUD lines for the Monitor Mode black bar.
  /// Returns stacked compact lines for narrow bars and a single inline string for wide bars.
  static ({String inlineText, List<String> compactLines}) formatMiniHudMetrics({
    required TelemetrySnapshot? snapshot,
    required double? fps,
  }) {
    final cpuTemp = snapshot?.cpuTempC != null ? '${snapshot!.cpuTempC!.round()}°C' : '--';
    final cpuLoad = snapshot != null ? '${snapshot.cpuLoadPercent.round()}%' : '--';
    final gpuTemp = (snapshot != null && snapshot.gpuPolled && snapshot.gpuTempC != null)
        ? '${snapshot.gpuTempC!.round()}°C'
        : '--';
    final vramGb = (snapshot != null && snapshot.gpuPolled && snapshot.vramUsedMb != null)
        ? '${(snapshot.vramUsedMb! / 1024.0).toStringAsFixed(1)}G'
        : '--';
    final fpsText = fps != null ? '${fps.round()} FPS' : '-- FPS';

    final inlineText = 'CPU $cpuTemp $cpuLoad · GPU $gpuTemp · VRAM $vramGb · $fpsText';
    final compactLines = <String>[
      'CPU $cpuTemp $cpuLoad',
      'GPU $gpuTemp',
      'VRAM $vramGb',
      fpsText,
    ];
    return (inlineText: inlineText, compactLines: compactLines);
  }

  /// Computes rolling displayed FPS from frame finish timestamps (microseconds)
  /// over the trailing [windowUs] window (default 1.0 second).
  static double? computeRollingFps(
    List<int> timestampsUs,
    int nowUs, {
    int windowUs = 1000000,
  }) {
    final cutoff = nowUs - windowUs;
    while (timestampsUs.isNotEmpty && timestampsUs.first < cutoff) {
      timestampsUs.removeAt(0);
    }
    if (timestampsUs.isEmpty) return null;
    if (timestampsUs.length == 1) return 1.0;
    final spanUs = math.max(100000, nowUs - timestampsUs.first);
    final effectiveSpanSec = (spanUs >= windowUs ? windowUs : spanUs) / 1000000.0;
    return (timestampsUs.length / effectiveSpanSec).clamp(0.0, 240.0);
  }

  /// Combines [MediaQueryData.padding] and [MediaQueryData.viewPadding] component-wise
  /// so physical camera punch-hole cutouts remain respected in both `landscapeLeft` and
  /// `landscapeRight` even under `SystemUiMode.immersiveSticky`.
  static EdgeInsets effectiveSafePadding(MediaQueryData mq) {
    return EdgeInsets.fromLTRB(
      mq.padding.left > mq.viewPadding.left ? mq.padding.left : mq.viewPadding.left,
      mq.padding.top > mq.viewPadding.top ? mq.padding.top : mq.viewPadding.top,
      mq.padding.right > mq.viewPadding.right ? mq.padding.right : mq.viewPadding.right,
      mq.padding.bottom > mq.viewPadding.bottom ? mq.padding.bottom : mq.viewPadding.bottom,
    );
  }

  /// Computes floating-control safe bounds strictly inside the rendered video rectangle
  /// AND strictly clear of punch-hole camera / display-cutout insets on all 4 edges.
  /// Flush horizontally to the video edge so toolbar & Nara orb dock neatly without floating inward.
  static Rect computeSafeVideoBounds({
    required Size boxSize,
    required Size sourceSize,
    required DisplayFitMode fitMode,
    required EdgeInsets safePadding,
  }) {
    final videoRect = computeRenderRect(
      boxSize: boxSize,
      sourceSize: sourceSize,
      fitMode: fitMode,
    );
    final left = videoRect.left > safePadding.left ? videoRect.left : safePadding.left;
    final right = (videoRect.right < boxSize.width - safePadding.right
            ? videoRect.right
            : boxSize.width - safePadding.right)
        .clamp(left + 60.0, boxSize.width);
    final top = (videoRect.top > safePadding.top ? videoRect.top : safePadding.top) + 4.0;
    final bottom = ((videoRect.bottom < boxSize.height - safePadding.bottom
                ? videoRect.bottom
                : boxSize.height - safePadding.bottom) -
            4.0)
        .clamp(top + 60.0, boxSize.height);
    return Rect.fromLTRB(left, top, right, bottom);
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
  final PhoneMicController? phoneMicController;

  const SecondScreenPage({
    super.key,
    required this.connectionManager,
    this.audioRoutingController,
    this.jarvisController,
    this.phoneMicController,
  });

  /// Resolves Monitor stream profile strictly honoring the selected resolution
  /// (`480p` | `720p` | `900p` | `1080p`) for both Wi-Fi (LAN) and USB.
  static ({int fps, int maxWidth, int quality, int bitrateKbps, String resolution})
      resolveStreamProfileFor({
    required String resolution,
    required int fps,
    required bool isUsb,
  }) {
    final res = AutoHideTabController.normalizeMonitorResolution(resolution);
    final is60 = fps >= 60;
    return switch (res) {
      '480p' => (
          fps: is60 ? 60 : 30,
          maxWidth: 854,
          quality: is60 ? 82 : 74,
          bitrateKbps: is60 ? 4000 : 2200,
          resolution: '480p',
        ),
      '720p' => (
          fps: is60 ? 60 : 30,
          maxWidth: 1280,
          quality: is60 ? 84 : 76,
          bitrateKbps: is60 ? 7500 : 4000,
          resolution: '720p',
        ),
      '1080p' => (
          fps: is60 ? 60 : 30,
          maxWidth: 1920,
          quality: is60 ? 86 : 80,
          bitrateKbps: is60 ? (isUsb ? 16000 : 14000) : 7500,
          resolution: '1080p',
        ),
      _ => (
          fps: is60 ? 60 : 30,
          maxWidth: 1600,
          quality: is60 ? 85 : 78,
          bitrateKbps: is60 ? 10500 : 5500,
          resolution: '900p',
        ),
    };
  }

  @override
  State<SecondScreenPage> createState() => _SecondScreenPageState();
}

class _SecondScreenPageState extends State<SecondScreenPage> with WidgetsBindingObserver {
  static const _prefFitModeKey = 'coredeck_2nd_screen_fit_v1';
  static const _prefFpsOverrideKey = 'coredeck_2nd_screen_fps_v1';
  static const _prefGpuModeKey = 'coredeck_2nd_screen_gpu_v1';
  static const _prefInputModeKey = 'coredeck_2nd_screen_input_v1';
  static const _prefTouchpadSensKey = 'coredeck_touchpad_sensitivity_v1';
  static const _toolbarAutoHideDuration = Duration(milliseconds: 4200);
  static const _holdDuration = Duration(milliseconds: 450);
  static const _doubleTapWindow = Duration(milliseconds: 195);
  static const _doubleTapSlopPx = 34.0;
  static const _moveSlopPx = 10.0;

  String? _smartContextKind; // 'youtube' | 'streaming' | 'vscode' | null
  Timer? _smartContextTimer;

  static String? classifySmartContext(String appName, String title) {
    final hay = '$appName $title'.toLowerCase();
    if (hay.contains('youtube')) return 'youtube';
    if (hay.contains('miruro') ||
        hay.contains('idlix') ||
        hay.contains('netflix') ||
        hay.contains('hianime') ||
        hay.contains('bilibili')) {
      return 'streaming';
    }
    if (hay.contains('visual studio code') ||
        hay.contains('vs code') ||
        hay.contains('vscode') ||
        hay.contains('powershell') ||
        hay.contains('terminal') ||
        hay.contains('windows terminal')) {
      return 'vscode';
    }
    return null;
  }

  Future<void> _refreshSmartContext() async {
    if (!mounted || !_showOverlay || !widget.connectionManager.status.isOnline) return;
    final ctx = await _deckService.getActiveWindowContext();
    if (!mounted || ctx == null) return;
    final nextKind = classifySmartContext(ctx.appName, ctx.title);
    if (nextKind != _smartContextKind) {
      setState(() => _smartContextKind = nextKind);
    }
  }

  late final MediaService _mediaService;
  late final DeckService _deckService;
  late final MonitorService _monitorService;
  AudioRoutingController? _fallbackAudioRouting;
  PhoneMicController? _fallbackPhoneMic;
  final GlobalKey _videoViewportKey = GlobalKey();
  final TransformationController _transformController = TransformationController();
  final ValueNotifier<({double scale, Offset pan})> _viewportZoomNotifier =
      ValueNotifier<({double scale, Offset pan})>((scale: 1.0, pan: Offset.zero));
  final ValueNotifier<Offset?> _holdRingNotifier = ValueNotifier<Offset?>(null);
  final ValueNotifier<({TelemetrySnapshot? snapshot, double? fps})> _miniHudNotifier =
      ValueNotifier<({TelemetrySnapshot? snapshot, double? fps})>((snapshot: null, fps: null));
  final ValueNotifier<({int? pingMs, double? decodeMs, String compactModeLabel})>
      _latencyStatsNotifier =
      ValueNotifier<({int? pingMs, double? decodeMs, String compactModeLabel})>(
    (pingMs: null, decodeMs: null, compactModeLabel: 'LAN'),
  );
  final List<int> _renderedFrameTimestampsUs = <int>[];
  final List<int> _mjpegFrameTimestampsUs = <int>[];
  int _lastFpsPublishUs = 0;
  double? _displayedFps;
  bool _lastConnOnline = false;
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
  bool _hasPhysicalGamepad = false;

  // Right utility + unified full Audio Mixer popover & free-drag toolbar state
  int _pcVolumePercent = 60;
  bool _pcMasterMuted = false;
  bool _pcMicMuted = false;
  bool _mediaIsPlaying = true;
  bool _altTabHoldActive = false;
  double _altTabLastStepX = 0;
  static const double _altTabStepThresholdPx = 34.0;
  List<AudioAppSession> _audioSessions = const [];
  bool _loadingAudioSessions = false;
  int _lastVolumeHapticStep = 12;
  Timer? _volumeDebounce;
  final Map<int, Timer> _appVolumeDebounces = {};
  final Map<int, int> _appHapticSteps = {};
  bool _rightUtilityOpen = false;
  bool _smartActionsOpen = false;
  bool _audioSectionExpanded = false;
  SleepTimerStatus _sleepTimer = SleepTimerStatus.inactive;
  Timer? _sleepTimerTicker;
  StreamSubscription<Map<String, dynamic>>? _controlWsEventsSub;
  bool _cancellingSleepTimer = false;
  bool _draggingToolbar = false;
  Offset _toolbarPos = const Offset(12, 10);
  bool _toolbarPosInitialized = false;
  Offset _lastAppliedToolbarNormPos = AutoHideTabController.defaultToolbarNormPos;
  Rect _lastSafeVideoBounds = Rect.zero;
  EdgeInsets _lastMediaPadding = EdgeInsets.zero;
  Size _lastMediaSize = Size.zero;

  // Codec / H.264 MediaCodec state (Anti-White-Screen: always hold last valid frame!)
  bool _preferH264 = true;
  int? _h264TextureId;
  int _h264TexWidth = 0;
  int _h264TexHeight = 0;
  bool _h264Initializing = false;
  int _h264InitGen = 0;
  int? _deferredReinitWidth;
  int? _deferredReinitHeight;
  bool _pendingDisposeOldH264OnJpeg = false;
  bool _awaitingFreshStreamFrame = false;
  final List<Uint8List> _pendingInitH264Frames = [];
  bool _h264FallbackTriggered = false;
  String _activeCodecLabel = '';
  String _activeEngineName = '';
  String _perfSummary = '';
  double? _lastDecodeMs;
  double? _lastDecodedFps;
  int _lastDecodeDrop = 0;
  TelemetrySnapshot? _miniHudSnapshot;
  Timer? _miniHudPollTimer;
  bool _miniHudFetching = false;
  Timer? _rttReportTimer;
  bool _appIsResumed = true;
  int? _udpPingMs;
  double? _emaPingMs;
  int? _lastRawPingSample;
  bool _wifiLockHeld = false;
  int _rxBytesWindow = 0;
  DateTime _rxWindowStart = DateTime.now();
  final List<Map<String, dynamic>> _latencyLogBuffer = [];
  bool _flushingLatencyLog = false;
  Size _lastViewportSize = Size.zero;
  Uint8List? _currentJpegFrame;

  WebSocketChannel? _ws;
  StreamSubscription? _wsSub;
  bool _usingNativeDisplayStream = false;
  TransportMode? _lastTransportMode;
  bool _showOverlay = true;
  bool _showKeyboard = false;
  DateTime _lastManualKeyboardClose = DateTime.fromMillisecondsSinceEpoch(0);
  bool _pausedForGame = false;
  String? _statusMessage = 'Connecting to PC display...';
  String? _transitionMessage;

  bool get _hasRenderedFrame => _h264TextureId != null || _currentJpegFrame != null;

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
    _monitorService = MonitorService(widget.connectionManager);
    _lastTransportMode = widget.connectionManager.status.mode;
    _lastConnOnline = widget.connectionManager.status.isOnline;
    _refreshLatencyNotifier();
    SchedulerBinding.instance.addTimingsCallback(_onFrameTimings);
    widget.connectionManager.addListener(_onConnectionStateChanged);
    AutoHideTabController.instance.addListener(_onGamingPrefsChanged);
    _controlWsEventsSub = widget.connectionManager.wsEvents.listen(_onControlWsEvent);
    _smartContextTimer = Timer.periodic(
      const Duration(milliseconds: 4500),
      (_) => unawaited(_refreshSmartContext()),
    );
    _rttReportTimer = Timer.periodic(
      const Duration(seconds: 3),
      (_) => _sendClientRttIfOnline(),
    );
    unawaited(_refreshSmartContext());
    unawaited(_refreshSleepTimerStatus());
    _syncNativeGamingCapture();
    _reconcileMiniHudPolling();

    unawaited(NativeMediaBridge.setKeepScreenOn(true));
    unawaited(
      NativeMediaBridge.setWifiLowLatencyLock(true).then((held) {
        _wifiLockHeld = held;
      }),
    );
    NativeMediaBridge.setCallbacks(
      onDecodeError: _handleH264DecodeError,
      onDecodeStats: (stats) {
        if (!mounted) return;
        final decMs = (stats['avgDecodeMs'] is num) ? (stats['avgDecodeMs'] as num).toDouble() : null;
        final drop = (stats['droppedFrames'] is int) ? stats['droppedFrames'] as int : 0;
        final qDepth = (stats['queueDepth'] is int) ? stats['queueDepth'] as int : 0;
        final fps = (stats['decodedFps'] is num) ? (stats['decodedFps'] as num).toDouble() : null;
        final now = DateTime.now();
        final elapsedMs = math.max(1, now.difference(_rxWindowStart).inMilliseconds);
        final nativeRx = (stats['rxBytes'] is num) ? (stats['rxBytes'] as num).toInt() : 0;
        final totalRxBytes = _usingNativeDisplayStream && nativeRx > 0 ? nativeRx : _rxBytesWindow;
        final bitrateKbps = (totalRxBytes * 8.0) / elapsedMs;
        _rxBytesWindow = 0;
        _rxWindowStart = now;
        final hasActiveVideoStats =
            _h264TextureId != null &&
            (decMs != null || (fps != null && fps > 0) || nativeRx > 0);
        _lastDecodeMs = decMs;
        _lastDecodedFps = fps;
        _lastDecodeDrop = drop;
        _refreshLatencyNotifier();
        _refreshMiniHudNotifier();
        if (hasActiveVideoStats &&
            (_statusMessage != null ||
                _transitionMessage != null ||
                _awaitingFreshStreamFrame)) {
          _awaitingFreshStreamFrame = false;
          setState(() {
            _statusMessage = null;
            _transitionMessage = null;
            _pausedForGame = false;
          });
        }
        unawaited(_recordClientLatencySample(
          pingMs: _udpPingMs ?? widget.connectionManager.status.latencyMs,
          decodeMs: decMs,
          queueDepth: qDepth,
          droppedFrames: drop,
          bitrateKbps: bitrateKbps,
        ));
        debugPrint(
          '[CoreDeck Monitor Android] fps=${fps?.toStringAsFixed(1) ?? "?"} '
          'dec=${decMs?.toStringAsFixed(1) ?? "?"}ms drop=$drop q=$qDepth kbps=${bitrateKbps.toStringAsFixed(0)}',
        );
      },
      onRequestIdr: () {
        _sendStreamJson(const {'type': 'request_idr'});
      },
    );
    NativeMediaBridge.setDisplayStreamCallbacks(
      onText: _handleDisplayStreamText,
      onJpeg: _handleDisplayStreamJpeg,
      onFirstFrame: () {
        if (!mounted) return;
        if (_statusMessage != null || _transitionMessage != null || _awaitingFreshStreamFrame) {
          _awaitingFreshStreamFrame = false;
          setState(() {
            _statusMessage = null;
            _transitionMessage = null;
            _pausedForGame = false;
          });
        }
      },
      onClosed: (_) {
        _udpPingMs = null;
        if (!mounted || !_usingNativeDisplayStream) return;
        setState(() {
          if (_hasRenderedFrame) {
            _transitionMessage = 'Stream paused, reconnecting...';
          } else {
            _statusMessage = 'Display stream disconnected.';
          }
        });
      },
    );

    WidgetsBinding.instance.addObserver(this);
    widget.jarvisController?.monitorSwitchRequest.addListener(_onJarvisMonitorSwitch);
    _enforceSensorLandscape();
    _scheduleToolbarAutoHide();
    _initPrefsAndConnect();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _recomputeAndPushVideoBounds(forceNotify: true);
    });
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
      _appIsResumed = true;
      _enforceSensorLandscape();
      unawaited(NativeMediaBridge.setKeepScreenOn(true));
      unawaited(_refreshPhysicalGamepadStatus());
      _syncNativeGamingCapture();
      _reconcileMiniHudPolling();
    } else if (state == AppLifecycleState.inactive || state == AppLifecycleState.paused) {
      _appIsResumed = false;
      _endMonitorAltTab();
      unawaited(NativeMediaBridge.setKeepScreenOn(false));
      _syncNativeGamingCapture(forceOff: true);
      _stopMiniHudPolling();
    }
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    // Handles 180° landscapeLeft <-> landscapeRight flips where screen size stays identical
    // but punch-hole MediaQuery.padding flips left <-> right and RenderBox viewport shifts.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _syncAfterOrientationOrMetricsChange();
    });
  }

  void _syncAfterOrientationOrMetricsChange() {
    final mq = MediaQuery.maybeOf(context);
    if (mq == null || mq.size.width <= 0 || mq.size.height <= 0) return;

    final newSize = mq.size;
    final newPad = DisplayTouchMapper.effectiveSafePadding(mq);
    final sizeChanged = newSize != _lastMediaSize;
    final padChanged = newPad != _lastMediaPadding;
    if (!sizeChanged && !padChanged) return;

    _lastMediaSize = newSize;
    _lastMediaPadding = newPad;

    // Cancel any stale touch/cursor drag across 180° rotation so coordinates stay accurate
    _holdTimer?.cancel();
    _singleTapTimer?.cancel();
    _activePointersGlobal.clear();
    _primaryPointer = null;
    _gestureState = _SingleGestureState.idle;
    _holdRingNotifier.value = null;

    final safeVideo = _computeSafeVideoBounds(newSize, newPad);
    final oldBounds = _lastSafeVideoBounds;
    _lastSafeVideoBounds = safeVideo;

    // Reclamp floating toolbar strictly inside the punch-hole-safe video bounds (never in black bar)
    final tabW = AutoHideTabController.instance.width;
    final tabH = AutoHideTabController.instance.height;
    final maxW = _draggingToolbar ? 44.0 : (_showOverlay ? 44.0 : tabW);
    final minX = safeVideo.left;
    final maxX = (safeVideo.right - maxW).clamp(minX, newSize.width);
    final minY = safeVideo.top;
    final maxY = (safeVideo.bottom - tabH).clamp(minY, newSize.height);

    if (!_toolbarPosInitialized) {
      _toolbarPosInitialized = true;
      _toolbarPos = Offset(safeVideo.left + 8.0, safeVideo.top + 8.0);
    } else if (!_showOverlay && oldBounds != Rect.zero) {
      final wasLeft = (_toolbarPos.dx - oldBounds.left) < (oldBounds.right - _toolbarPos.dx);
      _toolbarPos = Offset(wasLeft ? minX : maxX, _toolbarPos.dy.clamp(minY, maxY));
    } else {
      _toolbarPos = Offset(
        _toolbarPos.dx.clamp(minX, maxX),
        _toolbarPos.dy.clamp(minY, maxY),
      );
    }

    // Push updated punch-hole-safe video bounds to Nara Orb immediately
    _pushVideoBoundsToNara(safeVideo, forceNotify: true);

    // Refresh RenderBox viewport & transform matrix so Touch and Cursor modes stay 100% aligned
    final box = _getVideoRenderBox();
    final vpSize = (box != null && box.size.width > 0 && box.size.height > 0) ? box.size : newSize;
    _lastViewportSize = vpSize;
    if (sizeChanged || _zoomScale <= 1.0001) {
      _applyZoomPan(1.0, Offset.zero);
    } else {
      _applyZoomPan(_zoomScale, _clampPan(_panOffset, _zoomScale, vpSize));
    }

    if (mounted) {
      setState(() {});
    }
  }

  void _pushVideoBoundsToNara(Rect safeVideo, {bool forceNotify = false}) {
    final jarvis = widget.jarvisController;
    if (jarvis == null || safeVideo.width < 60 || safeVideo.height < 60) return;
    if (forceNotify && jarvis.activeVideoBounds.value == safeVideo) {
      // Force ValueNotifier re-clamp without ever clearing bounds to null (prevents black-bar jump)
      jarvis.activeVideoBounds.value = Rect.fromLTRB(
        safeVideo.left,
        safeVideo.top,
        safeVideo.right,
        safeVideo.bottom - 0.01,
      );
    }
    jarvis.activeVideoBounds.value = safeVideo;
  }

  void _recomputeAndPushVideoBounds({bool forceNotify = false}) {
    if (!mounted) return;
    final mq = MediaQuery.maybeOf(context);
    final size = (mq != null && mq.size.width > 0 && mq.size.height > 0)
        ? mq.size
        : _lastMediaSize;
    if (size.width <= 0 || size.height <= 0) return;
    final pad = mq != null
        ? DisplayTouchMapper.effectiveSafePadding(mq)
        : _lastMediaPadding;
    final safeVideo = _computeSafeVideoBounds(size, pad);
    _lastMediaSize = size;
    _lastMediaPadding = pad;
    _lastSafeVideoBounds = safeVideo;
    _pushVideoBoundsToNara(safeVideo, forceNotify: forceNotify);
  }

  Future<void> _recordClientLatencySample({
    required int? pingMs,
    required double? decodeMs,
    required int queueDepth,
    required int droppedFrames,
    required double bitrateKbps,
  }) async {
    final thermal = await NativeMediaBridge.getThermalStatus();
    if (!mounted) return;
    _latencyLogBuffer.add({
      'pingMs': pingMs ?? -1,
      'decodeMs': decodeMs != null ? double.parse(decodeMs.toStringAsFixed(1)) : -1,
      'queueDepth': queueDepth,
      'droppedFrames': droppedFrames,
      'bitrateKbps': bitrateKbps.round(),
      'wifiLock': _wifiLockHeld,
      'thermalStatus': thermal,
      'transport': widget.connectionManager.status.mode == TransportMode.usb ? 'usb' : 'lan',
    });
    if (_latencyLogBuffer.length >= 3) {
      await _flushClientLatencyBatch();
    }
  }

  Future<void> _flushClientLatencyBatch() async {
    if (_flushingLatencyLog || _latencyLogBuffer.isEmpty) return;
    final baseUrl = widget.connectionManager.status.activeBaseUrl;
    final creds = widget.connectionManager.credentials;
    if (baseUrl == null || creds == null || !widget.connectionManager.status.isOnline) return;
    _flushingLatencyLog = true;
    final batch = List<Map<String, dynamic>>.from(_latencyLogBuffer);
    _latencyLogBuffer.clear();
    try {
      await widget.connectionManager.apiClient.signedPost(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/debug/client-latency',
        creds: creds,
        payload: {'samples': batch},
        timeout: const Duration(seconds: 3),
      );
    } catch (_) {
      // Best-effort telemetry; never block or interrupt Monitor streaming.
    } finally {
      _flushingLatencyLog = false;
    }
  }

  void _onFrameTimings(List<FrameTiming> timings) {
    if (!mounted || timings.isEmpty) return;
    int latestUs = 0;
    for (final timing in timings) {
      final finishUs = timing.timestampInMicroseconds(FramePhase.rasterFinish);
      if (finishUs > 0) {
        _renderedFrameTimestampsUs.add(finishUs);
        if (finishUs > latestUs) latestUs = finishUs;
      }
    }
    if (latestUs <= 0) return;
    // Trim rolling 1.0s window and publish at ~2Hz into _miniHudNotifier (0 setState!)
    final fps = DisplayTouchMapper.computeRollingFps(_renderedFrameTimestampsUs, latestUs);
    if (latestUs - _lastFpsPublishUs >= 500000) {
      _lastFpsPublishUs = latestUs;
      _displayedFps = fps;
      _refreshMiniHudNotifier();
    }
  }

  void _refreshMiniHudNotifier() {
    final effectiveFps = (_displayedFps != null && _displayedFps! > 0.5)
        ? _displayedFps
        : _lastDecodedFps;
    final prev = _miniHudNotifier.value;
    final fpsChanged = (prev.fps == null) != (effectiveFps == null) ||
        (prev.fps != null &&
            effectiveFps != null &&
            (prev.fps! - effectiveFps).abs() >= 0.4);
    if (prev.snapshot != _miniHudSnapshot || fpsChanged) {
      _miniHudNotifier.value = (snapshot: _miniHudSnapshot, fps: effectiveFps);
    }
  }

  void _refreshLatencyNotifier() {
    final connStatus = widget.connectionManager.status;
    final rawMs = _udpPingMs ?? connStatus.latencyMs;
    if (rawMs != _lastRawPingSample) {
      _lastRawPingSample = rawMs;
      if (rawMs == null) {
        _emaPingMs = null;
      } else {
        _emaPingMs = DisplayTouchMapper.smoothPingEma(_emaPingMs, rawMs);
      }
    }
    final next = (
      pingMs: _emaPingMs?.round() ?? rawMs,
      decodeMs: _lastDecodeMs,
      compactModeLabel: connStatus.compactModeLabel,
    );
    if (_latencyStatsNotifier.value != next) {
      _latencyStatsNotifier.value = next;
    }
  }

  @override
  void dispose() {
    SchedulerBinding.instance.removeTimingsCallback(_onFrameTimings);
    unawaited(_flushClientLatencyBatch());
    _endMonitorAltTab();
    _stopMiniHudPolling();
    _rttReportTimer?.cancel();
    _rttReportTimer = null;
    AutoHideTabController.instance.removeListener(_onGamingPrefsChanged);
    unawaited(NativeMediaBridge.setGamepadCaptureEnabled(false));
    unawaited(NativeMediaBridge.setGyroAimConfig(
      mode: 'off',
      sensitivity: AutoHideTabController.instance.gyroSensitivity,
      invertX: AutoHideTabController.instance.gyroInvertX,
      invertY: AutoHideTabController.instance.gyroInvertY,
      deadzone: AutoHideTabController.instance.gyroDeadzone,
    ));
    unawaited(NativeMediaBridge.setKeepScreenOn(false));
    _controlWsEventsSub?.cancel();
    _sleepTimerTicker?.cancel();
    widget.jarvisController?.monitorSwitchRequest.removeListener(_onJarvisMonitorSwitch);
    widget.jarvisController?.activeVideoBounds.value = null;
    WidgetsBinding.instance.removeObserver(this);
    _holdTimer?.cancel();
    _singleTapTimer?.cancel();
    _smartContextTimer?.cancel();
    _volumeDebounce?.cancel();
    for (final t in _appVolumeDebounces.values) {
      t.cancel();
    }
    _appVolumeDebounces.clear();
    _toolbarAutoHideTimer?.cancel();
    if (_fallbackAudioRouting != null) {
      final fbAudio = _fallbackAudioRouting!;
      _fallbackAudioRouting = null;
      fbAudio.setMode(AudioRoutingMode.pc);
    }
    if (_fallbackPhoneMic != null) {
      final fbMic = _fallbackPhoneMic!;
      _fallbackPhoneMic = null;
      fbMic.stop();
    }
    widget.connectionManager.removeListener(_onConnectionStateChanged);
    NativeMediaBridge.setWifiLowLatencyLock(false);
    NativeMediaBridge.setDisplayStreamCallbacks();
    NativeMediaBridge.setCallbacks(
      onDecodeError: null,
      onDecodeStats: null,
      onRequestIdr: null,
    );
    NativeMediaBridge.disposeH264Decoder();
    _transformController.dispose();
    _viewportZoomNotifier.dispose();
    _holdRingNotifier.dispose();
    _miniHudNotifier.dispose();
    _latencyStatsNotifier.dispose();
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
    final status = widget.connectionManager.status;
    final currentMode = status.mode;
    final currentOnline = status.isOnline;
    _refreshLatencyNotifier();
    final modeChanged = currentMode != _lastTransportMode;
    final onlineChanged = currentOnline != _lastConnOnline;
    if (modeChanged) {
      _lastTransportMode = currentMode;
      if (currentOnline) {
        final modeLabel = currentMode == TransportMode.usb ? 'USB' : 'LAN';
        _openStream(_selectedDisplay, transitionLabel: 'Connecting via $modeLabel...');
      }
    }
    if (onlineChanged) {
      _lastConnOnline = currentOnline;
    }
    // Only trigger full-page setState when transport mode or online status changed
    // (routine 1-2Hz ping updates stay isolated inside _latencyStatsNotifier!).
    if (modeChanged || onlineChanged) {
      setState(() {});
    }
  }

  void _handleH264DecodeError() {
    if (!mounted || _h264FallbackTriggered) return;
    _h264FallbackTriggered = true;
    _preferH264 = false;
    _h264Initializing = false;
    _h264InitGen++;
    _deferredReinitWidth = null;
    _deferredReinitHeight = null;
    _pendingInitH264Frames.clear();
    // Keep holding last valid frame until MJPEG replacement arrives (defer disposal)
    _pendingDisposeOldH264OnJpeg = true;
    setState(() {
      if (_hasRenderedFrame) {
        _transitionMessage = 'Switching to safe mode...';
      } else {
        _statusMessage = 'Switching to safe MJPEG mode...';
      }
    });
    _openStream(_selectedDisplay, transitionLabel: 'Switching to safe mode...');
  }

  void _scheduleToolbarAutoHide() {
    _toolbarAutoHideTimer?.cancel();
    if (!_showOverlay || _showKeyboard || _monitorMenuOpen || _rightUtilityOpen || _draggingToolbar) return;
    _toolbarAutoHideTimer = Timer(_toolbarAutoHideDuration, () {
      if (!mounted || !_showOverlay || _showKeyboard || _monitorMenuOpen || _rightUtilityOpen || _draggingToolbar) return;
      // Snap flush to nearest horizontal edge of the video display area as a flat edge tab
      if (_lastSafeVideoBounds != Rect.zero) {
        final b = _lastSafeVideoBounds;
        final tabW = AutoHideTabController.instance.width;
        final tabH = AutoHideTabController.instance.height;
        final snapLeft = (_toolbarPos.dx - b.left) < (b.right - _toolbarPos.dx);
        _toolbarPos = Offset(
          snapLeft ? b.left : (b.right - tabW).clamp(b.left, b.right),
          _toolbarPos.dy.clamp(b.top, (b.bottom - tabH).clamp(b.top, b.bottom)),
        );
      }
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
    await _openStream(
      _selectedDisplay,
      transitionLabel: next == DisplayGpuMode.turbo ? 'Mode Turbo...' : 'Mode Eco...',
    );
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

  void _onControlWsEvent(Map<String, dynamic> event) {
    if (!mounted) return;
    final type = (event['type'] ?? '').toString().trim().toLowerCase();
    if (type == 'sleep_timer_status') {
      _applySleepTimerStatus(SleepTimerStatus.fromJson(event));
    }
  }

  void _applySleepTimerStatus(SleepTimerStatus next) {
    if (!mounted) return;
    final normalized = (next.active && next.remainingSeconds > 0)
        ? next
        : SleepTimerStatus.inactive;
    setState(() => _sleepTimer = normalized);
    _sleepTimerTicker?.cancel();
    _sleepTimerTicker = null;
    if (normalized.active && normalized.remainingSeconds > 0) {
      _sleepTimerTicker = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        final cur = _sleepTimer;
        if (!cur.active || cur.remainingSeconds <= 1) {
          _sleepTimerTicker?.cancel();
          _sleepTimerTicker = null;
          setState(() => _sleepTimer = SleepTimerStatus.inactive);
        } else {
          setState(() {
            _sleepTimer = cur.copyWith(remainingSeconds: cur.remainingSeconds - 1);
          });
        }
      });
    }
  }

  Future<void> _refreshSleepTimerStatus() async {
    if (!mounted || !widget.connectionManager.status.isOnline) return;
    try {
      final status = await _deckService.getSleepTimerStatus();
      _applySleepTimerStatus(status);
    } catch (_) {}
  }

  Future<void> _cancelSleepTimer() async {
    if (_cancellingSleepTimer) return;
    HapticFeedback.lightImpact();
    setState(() => _cancellingSleepTimer = true);
    try {
      final status = await _deckService.cancelSleepTimer();
      _applySleepTimerStatus(status);
    } catch (_) {
      _applySleepTimerStatus(SleepTimerStatus.inactive);
    } finally {
      if (mounted) setState(() => _cancellingSleepTimer = false);
    }
  }

  Future<void> _toggleAutoHideCursor(bool enabled) async {
    HapticFeedback.selectionClick();
    await AutoHideTabController.instance.setAutoHideCursor(enabled);
    _sendStreamJson({'type': 'set_auto_hide_cursor', 'enabled': enabled});
  }

  void _onGamingPrefsChanged() {
    if (!mounted) return;
    _syncNativeGamingCapture();
    _reconcileMiniHudPolling();
  }

  void _syncNativeGamingCapture({bool forceOff = false}) {
    final prefs = AutoHideTabController.instance;
    final enableCapture = !forceOff && _appIsResumed && prefs.gamepadMode != 'off';
    unawaited(NativeMediaBridge.setGamepadCaptureEnabled(enableCapture));
    unawaited(NativeMediaBridge.setRumbleEnabled(prefs.rumbleEnabled));
    unawaited(NativeMediaBridge.setGyroAimConfig(
      mode: (forceOff || !_appIsResumed) ? 'off' : prefs.gyroAimMode,
      sensitivity: prefs.gyroSensitivity,
      invertX: prefs.gyroInvertX,
      invertY: prefs.gyroInvertY,
      deadzone: prefs.gyroDeadzone,
    ));
    if (forceOff || !_appIsResumed) {
      _sendDisplayBinary(VirtualGamepadPacketBuilder.neutral());
      _sendDisplayBinary(VirtualGamepadPacketBuilder.releaseAllDirectInput());
    }
  }

  Future<void> _refreshPhysicalGamepadStatus() async {
    final detected = await NativeMediaBridge.hasPhysicalGamepad();
    if (mounted && detected != _hasPhysicalGamepad) {
      setState(() => _hasPhysicalGamepad = detected);
    }
  }

  void _reconcileMiniHudPolling() {
    // Strictly D3cold-safe: ZERO HTTP telemetry requests when showMiniLiveHud == false!
    final shouldPoll =
        mounted && _appIsResumed && AutoHideTabController.instance.showMiniLiveHud;
    if (!shouldPoll) {
      _stopMiniHudPolling();
      return;
    }
    if (_miniHudPollTimer != null) return;
    unawaited(_pollMiniHudTelemetry());
    _miniHudPollTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(_pollMiniHudTelemetry()),
    );
  }

  void _stopMiniHudPolling() {
    _miniHudPollTimer?.cancel();
    _miniHudPollTimer = null;
  }

  Future<void> _pollMiniHudTelemetry() async {
    if (!mounted ||
        !_appIsResumed ||
        !AutoHideTabController.instance.showMiniLiveHud ||
        _miniHudFetching ||
        !widget.connectionManager.status.isOnline) {
      return;
    }
    _miniHudFetching = true;
    try {
      final snap = await _monitorService.getSnapshot(includeGpu: true);
      if (mounted && AutoHideTabController.instance.showMiniLiveHud) {
        _miniHudSnapshot = snap;
        _refreshMiniHudNotifier();
      }
    } catch (_) {
      // Best-effort HUD polling; never disrupt Monitor streaming.
    } finally {
      _miniHudFetching = false;
    }
  }

  void _sendClientRttIfOnline() {
    if (!mounted || !_hasActiveStream) return;
    final rtt = _udpPingMs ?? widget.connectionManager.status.latencyMs;
    if (rtt == null || rtt <= 0) return;
    _sendStreamJson({'type': 'client_rtt', 'rttMs': rtt});
  }

  Future<void> _toggleVirtualGamepad() async {
    HapticFeedback.selectionClick();
    final prefs = AutoHideTabController.instance;
    final next = !prefs.virtualGamepadEnabled;
    await prefs.setVirtualGamepadEnabled(next);
    if (next && prefs.gamepadMode == 'off') {
      await prefs.setGamepadMode('auto');
      _sendStreamJson({'type': 'set_gamepad_mode', 'mode': 'auto'});
    } else if (!next) {
      _sendDisplayBinary(VirtualGamepadPacketBuilder.neutral());
      _sendDisplayBinary(VirtualGamepadPacketBuilder.releaseAllDirectInput());
    }
    if (mounted) setState(() {});
  }

  Future<void> _cycleVirtualGamepadPreset() async {
    HapticFeedback.selectionClick();
    final layoutCtrl = VirtualGamepadLayoutController.instance;
    if (!layoutCtrl.isLoaded) await layoutCtrl.load();
    final presets = layoutCtrl.presets;
    if (presets.isNotEmpty) {
      final curIdx = presets.indexWhere((p) => p.id == layoutCtrl.activePresetId);
      final nextPreset = presets[(curIdx + 1) % presets.length];
      await layoutCtrl.selectPreset(nextPreset.id);
      await AutoHideTabController.instance.setVirtualGamepadPreset(nextPreset.id);
    }
    if (mounted) setState(() {});
  }

  Future<void> _cycleGamepadMode() async {
    HapticFeedback.selectionClick();
    final cur = AutoHideTabController.instance.gamepadMode;
    final next = switch (cur) {
      'auto' || 'xinput' => 'wasd',
      'wasd' => 'off',
      _ => 'auto',
    };
    await AutoHideTabController.instance.setGamepadMode(next);
    _sendStreamJson({'type': 'set_gamepad_mode', 'mode': next});
    final baseUrl = widget.connectionManager.status.activeBaseUrl;
    final creds = widget.connectionManager.credentials;
    if (baseUrl != null && creds != null && widget.connectionManager.status.isOnline) {
      unawaited(
        widget.connectionManager.apiClient
            .signedPost(
              baseUrl: baseUrl,
              pathAndQuery: '/api/v1/gamepad/mode',
              creds: creds,
              payload: {'mode': next},
              timeout: const Duration(seconds: 2),
            )
            .catchError((_) => <String, dynamic>{}),
      );
    }
  }

  Future<void> _cycleGyroAimMode() async {
    HapticFeedback.selectionClick();
    final cur = AutoHideTabController.instance.gyroAimMode;
    final next = switch (cur) {
      'off' => 'hold_lt',
      'hold_lt' => 'always',
      _ => 'off',
    };
    await AutoHideTabController.instance.setGyroAimMode(next);
  }

  Future<void> _toggleRumbleEnabled() async {
    HapticFeedback.selectionClick();
    await AutoHideTabController.instance
        .setRumbleEnabled(!AutoHideTabController.instance.rumbleEnabled);
  }

  Future<void> _toggleMiniLiveHud() async {
    HapticFeedback.selectionClick();
    final next = !AutoHideTabController.instance.showMiniLiveHud;
    await AutoHideTabController.instance.setShowMiniLiveHud(next);
    if (!next && mounted) {
      _miniHudSnapshot = null;
      _refreshMiniHudNotifier();
    }
  }

  Future<void> _loadAudioQuickState({bool showLoading = false}) async {
    if (showLoading && mounted) {
      setState(() => _loadingAudioSessions = true);
    }
    try {
      final snap = await _deckService.getAudioSnapshot();
      if (!mounted) return;
      setState(() {
        _pcVolumePercent = snap.masterVolumePercent.clamp(0, 100);
        _pcMasterMuted = snap.masterMuted;
        _lastVolumeHapticStep = _pcVolumePercent ~/ 5;
        _pcMicMuted = snap.micMuted;
        _audioSessions = snap.sessions;
        _loadingAudioSessions = false;
      });
    } catch (_) {
      if (mounted && _loadingAudioSessions) {
        setState(() => _loadingAudioSessions = false);
      }
    }
  }

  void _onAppVolumeChanged(AudioAppSession session, double rawPercent) {
    final pct = rawPercent.round().clamp(0, 100);
    final step = pct ~/ 5;
    if (_appHapticSteps[session.pid] != step) {
      _appHapticSteps[session.pid] = step;
      HapticFeedback.selectionClick();
    }
    setState(() {
      _audioSessions = [
        for (final s in _audioSessions)
          if (s.pid == session.pid)
            s.copyWith(volumePercent: pct, muted: pct == 0 ? true : false)
          else
            s,
      ];
    });
    _appVolumeDebounces[session.pid]?.cancel();
    _appVolumeDebounces[session.pid] = Timer(const Duration(milliseconds: 70), () {
      _deckService
          .setAppAudio(pid: session.pid, volumePercent: pct, mute: pct == 0 ? true : false)
          .catchError((_) {});
    });
  }

  Future<void> _toggleAppMute(AudioAppSession session) async {
    final nextMuted = !session.muted;
    HapticFeedback.selectionClick();
    setState(() {
      _audioSessions = [
        for (final s in _audioSessions)
          if (s.pid == session.pid) s.copyWith(muted: nextMuted) else s,
      ];
    });
    try {
      await _deckService.setAppAudio(pid: session.pid, mute: nextMuted);
    } catch (_) {}
  }

  void _onSideVolumeChanged(double rawPercent) {
    final pct = rawPercent.round().clamp(0, 100);
    final step = pct ~/ 5;
    if (step != _lastVolumeHapticStep) {
      _lastVolumeHapticStep = step;
      HapticFeedback.selectionClick();
    }
    setState(() {
      _pcVolumePercent = pct;
      _pcMasterMuted = pct == 0;
    });
    _volumeDebounce?.cancel();
    _volumeDebounce = Timer(const Duration(milliseconds: 70), () {
      _deckService.setMasterAudio(volumePercent: pct, mute: pct == 0).catchError((_) {});
    });
  }

  Future<void> _toggleSideMasterMute() async {
    final nextMuted = !_pcMasterMuted;
    HapticFeedback.lightImpact();
    setState(() => _pcMasterMuted = nextMuted);
    try {
      await _deckService.setMasterAudio(mute: nextMuted);
    } catch (_) {}
  }

  void _startMonitorAltTab(double globalX) {
    if (_altTabHoldActive) return;
    HapticFeedback.mediumImpact();
    setState(() {
      _altTabHoldActive = true;
      _altTabLastStepX = globalX;
    });
    _deckService.sendKeyboardKeyState('ALT', down: true);
    _deckService.sendKeyboardCombo(const ['TAB']);
  }

  void _updateMonitorAltTab(double globalX) {
    if (!_altTabHoldActive) return;
    double delta = globalX - _altTabLastStepX;
    while (delta >= _altTabStepThresholdPx) {
      HapticFeedback.selectionClick();
      _deckService.sendKeyboardCombo(const ['TAB']);
      _altTabLastStepX += _altTabStepThresholdPx;
      delta = globalX - _altTabLastStepX;
    }
    while (delta <= -_altTabStepThresholdPx) {
      HapticFeedback.selectionClick();
      _deckService.sendKeyboardCombo(const ['SHIFT', 'TAB']);
      _altTabLastStepX -= _altTabStepThresholdPx;
      delta = globalX - _altTabLastStepX;
    }
  }

  void _endMonitorAltTab() {
    if (!_altTabHoldActive) return;
    _deckService.sendKeyboardKeyState('ALT', down: false);
    if (mounted) {
      setState(() => _altTabHoldActive = false);
    } else {
      _altTabHoldActive = false;
    }
  }

  Future<void> _toggleSideMicMute() async {
    HapticFeedback.lightImpact();
    try {
      final muted = await _deckService.toggleMicMute(toggle: true);
      if (mounted) setState(() => _pcMicMuted = muted);
    } catch (_) {}
  }

  void _sendAppTextZoom(String key) {
    HapticFeedback.selectionClick();
    _deckService.sendKeyboardCombo(['CTRL', key]);
  }

  Future<void> _initPrefsAndConnect() async {
    if (!AutoHideTabController.instance.isLoaded) {
      await AutoHideTabController.instance.load();
    }
    unawaited(VirtualGamepadLayoutController.instance.load());
    unawaited(_refreshPhysicalGamepadStatus());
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

  ({int fps, int maxWidth, int quality, int bitrateKbps, String label}) _resolveStreamProfile() {
    final isUsb = widget.connectionManager.status.mode == TransportMode.usb;
    final useHigh60 = switch (_fpsOverride) {
      DisplayFpsOverride.fps60 => true,
      DisplayFpsOverride.fps30 => false,
      DisplayFpsOverride.auto => isUsb,
    };
    final resolved = SecondScreenPage.resolveStreamProfileFor(
      resolution: AutoHideTabController.instance.monitorResolution,
      fps: useHigh60 ? 60 : 30,
      isUsb: isUsb,
    );
    final fpsLabel = _fpsOverride == DisplayFpsOverride.auto
        ? 'Auto'
        : (useHigh60 ? '60' : '30');
    return (
      fps: resolved.fps,
      maxWidth: resolved.maxWidth,
      quality: resolved.quality,
      bitrateKbps: resolved.bitrateKbps,
      label: fpsLabel,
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

  Future<void> _sendKeyboardText({bool withEnter = false}) async {
    final text = _kbController.text;
    if (text.isNotEmpty) {
      _kbController.clear();
      await _deckService.sendKeyboardText(text);
    }
    if (withEnter) {
      _deckService.sendKeyboardCombo(const ['ENTER']);
    }
  }

  Future<void> _initAndConnect() async {
    try {
      final (displays, _) = await _mediaService.listDisplays();
      if (!mounted) return;
      // ALWAYS default to Monitor 1 (primary display) when opened; switching to Monitor 2 is manual!
      int primaryIdx = displays.indexWhere((d) => d.isPrimary);
      if (primaryIdx < 0) primaryIdx = 0;
      final defaultDisp = displays.isNotEmpty ? displays[primaryIdx] : null;
      setState(() {
        _displays = displays;
        _selectedDisplay = primaryIdx;
        if (defaultDisp != null) {
          _sourceSize = Size(defaultDisp.width.toDouble(), defaultDisp.height.toDouble());
        }
      });
      await _openStream(primaryIdx);
    } catch (e) {
      if (!mounted) return;
      setState(() => _statusMessage = 'Failed to load display list: $e');
    }
  }

  bool _containsH264Keyframe(Uint8List bytes) {
    final limit = bytes.length - 4;
    for (int i = 0; i <= limit; i++) {
      if (bytes[i] == 0 && bytes[i + 1] == 0) {
        int nalOffset = -1;
        if (bytes[i + 2] == 1) {
          nalOffset = i + 3;
        } else if (i + 4 < bytes.length && bytes[i + 2] == 0 && bytes[i + 3] == 1) {
          nalOffset = i + 4;
        }
        if (nalOffset >= 0 && nalOffset < bytes.length) {
          final nalType = bytes[nalOffset] & 0x1F;
          if (nalType == 7 || nalType == 5) return true;
          i = nalOffset;
        }
      }
    }
    return false;
  }

  Future<void> _ensureH264Decoder(
    int width,
    int height, {
    int? targetFps,
    bool deferUntilKeyframe = false,
  }) async {
    if (!_preferH264) return;
    final desiredFps = (targetFps ?? _resolveStreamProfile().fps).clamp(15, 120);
    if (_h264TextureId != null && _h264TexWidth == width && _h264TexHeight == height) {
      _deferredReinitWidth = null;
      _deferredReinitHeight = null;
      _pendingDisposeOldH264OnJpeg = false;
      unawaited(NativeMediaBridge.setH264TargetFps(desiredFps));
      if (_pendingInitH264Frames.isNotEmpty) {
        final buffered = List<Uint8List>.from(_pendingInitH264Frames);
        _pendingInitH264Frames.clear();
        for (final frame in buffered) {
          NativeMediaBridge.decodeH264Frame(frame);
        }
      }
      return;
    }

    // Anti White-Screen: when switching resolution while an existing Texture is visible,
    // keep displaying the old Texture until the first new H.264 keyframe arrives!
    if (deferUntilKeyframe && _h264TextureId != null && _pendingInitH264Frames.isEmpty) {
      _deferredReinitWidth = width;
      _deferredReinitHeight = height;
      return;
    }

    if (_h264Initializing && _h264TexWidth == width && _h264TexHeight == height) {
      return;
    }

    final gen = ++_h264InitGen;
    _h264Initializing = true;
    _deferredReinitWidth = null;
    _deferredReinitHeight = null;

    final texId = await NativeMediaBridge.createH264Decoder(
      width: width,
      height: height,
      fps: desiredFps,
    );
    if (!mounted || gen != _h264InitGen) return;
    _h264Initializing = false;
    if (texId != null) {
      final buffered = List<Uint8List>.from(_pendingInitH264Frames);
      _pendingInitH264Frames.clear();
      // Prime the new SurfaceProducer with buffered IDR/frames BEFORE swapping the Texture widget
      // so Impeller never renders an uninitialized blank/white surface!
      for (final frame in buffered) {
        await NativeMediaBridge.decodeH264Frame(frame);
      }
      if (buffered.isNotEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 24));
      }
      if (!mounted || gen != _h264InitGen) return;
      _awaitingFreshStreamFrame = false;
      _pendingDisposeOldH264OnJpeg = false;
      setState(() {
        _h264TextureId = texId;
        _h264TexWidth = width;
        _h264TexHeight = height;
        _currentJpegFrame = null;
        _statusMessage = null;
        _transitionMessage = null;
      });
    } else {
      _pendingInitH264Frames.clear();
      _handleH264DecodeError();
    }
  }

  Future<void> _openStream(int displayIndex, {String? transitionLabel}) async {
    await _closeStream();
    final profile = _resolveStreamProfile();
    final label = transitionLabel ?? 'Connecting Monitor ${displayIndex + 1}...';

    // Anti White-Screen: NEVER wipe _h264TextureId or _currentJpegFrame!
    // Hold the last valid rendered frame on screen with only a subtle corner pill.
    _awaitingFreshStreamFrame = true;
    _deferredReinitWidth = null;
    _deferredReinitHeight = null;
    _pendingDisposeOldH264OnJpeg = false;
    if (mounted) {
      setState(() {
        _pausedForGame = false;
        if (_hasRenderedFrame) {
          _transitionMessage = label;
          _statusMessage = null;
        } else {
          _statusMessage = 'Connecting Monitor ${displayIndex + 1} (${profile.fps} FPS)...';
        }
      });
    }

    try {
      final baseUrl = widget.connectionManager.status.activeBaseUrl;
      final creds = widget.connectionManager.credentials;
      if (baseUrl == null || creds == null || !widget.connectionManager.status.isOnline) {
        throw Exception('PC is offline.');
      }
      final resolvedTransport = widget.connectionManager.status.mode == TransportMode.usb
          ? 'usb'
          : (widget.connectionManager.isUsingTailscale ? 'tailscale' : 'lan');
      final codecParam = _preferH264 ? 'h264' : 'mjpeg';
      final engineParam = profile.fps >= 45 ? 'qsv' : 'auto';
      final autoHideCursor = AutoHideTabController.instance.autoHideCursor;
      final autoPauseGame = AutoHideTabController.instance.autoPauseOnGame;
      final streamPath =
          '/ws/display/stream?display=$displayIndex&maxWidth=${profile.maxWidth}&quality=${profile.quality}&fps=${profile.fps}&bitrate=${profile.bitrateKbps}&codec=$codecParam&engine=$engineParam&gpuMode=${_gpuMode.name}&autoPauseGame=$autoPauseGame&autoExtend=true&autoHideCursor=$autoHideCursor&transport=$resolvedTransport';

      // Preferred v0.20.0 zero-latency path: Native Kotlin TCP_NODELAY WebSocket feeding
      // H264SurfaceDecoder directly on an URGENT_DISPLAY thread (0 Dart/Main UI hops!).
      if (_preferH264) {
        final wsBase = baseUrl.replaceFirst('http://', 'ws://').replaceFirst('https://', 'wss://');
        final authHeaders = HmacSigner.buildAuthHeaders(
          clientId: creds.clientId,
          clientSecretBase64: creds.clientSecretBase64,
          method: 'GET',
          pathAndQuery: streamPath,
        );
        final nativeStarted = await NativeMediaBridge.startNativeDisplayStream(
          url: '$wsBase$streamPath',
          headers: authHeaders,
        );
        if (nativeStarted) {
          _usingNativeDisplayStream = true;
          _syncNativeGamingCapture();
          _sendStreamJson({
            'type': 'set_gamepad_mode',
            'mode': AutoHideTabController.instance.gamepadMode,
          });
          _sendClientRttIfOnline();
          return;
        }
      }

      // Seamless fallback: Dart TCP_NODELAY WebSocket -> h264_frame background TaskQueue
      final ws = await widget.connectionManager.apiClient.connectSignedSocket(
        baseUrl: baseUrl,
        pathAndQuery: streamPath,
        creds: creds,
      );
      _ws = ws;
      _wsSub = ws.stream.listen(
        (event) {
          if (event is Uint8List || event is List<int>) {
            final bytes = event is Uint8List ? event : Uint8List.fromList(event as List<int>);
            if (bytes.length < 4) return;
            _rxBytesWindow += bytes.length;

            final isJpeg = bytes[0] == 0xFF && bytes[1] == 0xD8;
            if (isJpeg) {
              _handleDisplayStreamJpeg(bytes);
            } else if (_deferredReinitWidth != null && _deferredReinitHeight != null) {
              // Hold last valid Texture while waiting for the first new IDR frame of the resized stream
              if (_containsH264Keyframe(bytes)) {
                _pendingInitH264Frames
                  ..clear()
                  ..add(bytes);
                final w = _deferredReinitWidth!;
                final h = _deferredReinitHeight!;
                _ensureH264Decoder(w, h, deferUntilKeyframe: false);
              } else {
                if (_pendingInitH264Frames.length >= 4) {
                  _pendingInitH264Frames.removeAt(0);
                }
                _pendingInitH264Frames.add(bytes);
              }
            } else if (_h264TextureId != null && !_h264Initializing) {
              NativeMediaBridge.decodeH264Frame(bytes);
              if (_statusMessage != null || _transitionMessage != null || _awaitingFreshStreamFrame) {
                _awaitingFreshStreamFrame = false;
                if (mounted) {
                  setState(() {
                    _statusMessage = null;
                    _transitionMessage = null;
                    _pausedForGame = false;
                  });
                }
              }
            } else if (_preferH264) {
              // Buffer initial H.264 frames while MediaCodec SurfaceProducer finishes async init
              if (_containsH264Keyframe(bytes)) {
                _pendingInitH264Frames.clear();
              } else if (_pendingInitH264Frames.length >= 6) {
                _pendingInitH264Frames.removeAt(0);
              }
              _pendingInitH264Frames.add(bytes);
            }
          } else {
            _handleDisplayStreamText(event.toString());
          }
        },
        onError: (_) {
          if (!mounted) return;
          setState(() {
            if (_hasRenderedFrame) {
              _transitionMessage = 'Reconnecting...';
            } else {
              _statusMessage = 'Display stream disconnected.';
            }
          });
        },
        onDone: () {
          if (!mounted) return;
          setState(() {
            if (_hasRenderedFrame) {
              _transitionMessage = 'Stream paused, reconnecting...';
            } else {
              _statusMessage = 'Display stream stopped.';
            }
          });
        },
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        if (_hasRenderedFrame) {
          _transitionMessage = 'Reconnecting...';
        } else {
          _statusMessage = 'Failed to connect stream: $e';
        }
      });
    }
  }

  void _handleDisplayStreamJpeg(Uint8List bytes) {
    final shouldDisposeOldH264 = _h264TextureId != null || _pendingDisposeOldH264OnJpeg;
    _pendingDisposeOldH264OnJpeg = false;
    _awaitingFreshStreamFrame = false;
    final nowUs = DateTime.now().microsecondsSinceEpoch;
    _mjpegFrameTimestampsUs.add(nowUs);
    final mjpegFps = DisplayTouchMapper.computeRollingFps(_mjpegFrameTimestampsUs, nowUs);
    if (mjpegFps != null) {
      _lastDecodedFps = mjpegFps;
      _refreshMiniHudNotifier();
    }
    if (mounted) {
      setState(() {
        _h264TextureId = null;
        _currentJpegFrame = bytes;
        _statusMessage = null;
        _transitionMessage = null;
        _pausedForGame = false;
      });
    }
    if (shouldDisposeOldH264) {
      // Only dispose old H.264 decoder AFTER replacement JPEG frame is on screen
      NativeMediaBridge.disposeH264Decoder();
    }
  }

  void _handleDisplayStreamText(String raw) {
    try {
      final map = jsonDecode(raw);
      if (map is! Map<String, dynamic>) return;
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
          _recomputeAndPushVideoBounds(forceNotify: true);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _recomputeAndPushVideoBounds(forceNotify: true);
          });
        }
        if (codec == 'h264') {
          final reportedFps = (map['fps'] is num) ? (map['fps'] as num).round() : _resolveStreamProfile().fps;
          final sizeChanged = _h264TextureId != null &&
              (_h264TexWidth != sw || _h264TexHeight != sh);
          // In native stream mode, H.264 frames are buffered/fed directly in Kotlin without Dart visibility
          _ensureH264Decoder(
            sw,
            sh,
            targetFps: reportedFps,
            deferUntilKeyframe: sizeChanged && !_usingNativeDisplayStream,
          );
        } else {
          // Anti White-Screen: keep holding old H.264 texture until first JPEG arrives
          _h264Initializing = false;
          _h264InitGen++;
          _deferredReinitWidth = null;
          _deferredReinitHeight = null;
          _pendingInitH264Frames.clear();
          _pendingDisposeOldH264OnJpeg = _h264TextureId != null;
        }
      } else if (type == 'udp_rtt') {
        final rawPing = (map['pingMs'] is num) ? (map['pingMs'] as num).round() : -1;
        _udpPingMs = rawPing >= 0 ? rawPing : null;
        _refreshLatencyNotifier();
      } else if (type == 'stream_stats') {
        final capMs = (map['avgCaptureMs'] is num) ? (map['avgCaptureMs'] as num).toDouble() : 0.0;
        final qMs = (map['avgQueueMs'] is num) ? (map['avgQueueMs'] as num).toDouble() : 0.0;
        final sendMs = (map['avgSendMs'] is num) ? (map['avgSendMs'] as num).toDouble() : 0.0;
        final drop = (map['droppedFrames'] is int) ? map['droppedFrames'] as int : 0;
        final decPart = _lastDecodeMs != null ? ' · dec ${_lastDecodeMs!.toStringAsFixed(1)}ms' : '';
        final summary =
            'cap ${capMs.toStringAsFixed(0)}ms · q ${qMs.toStringAsFixed(1)}ms · '
            'send ${sendMs.toStringAsFixed(1)}ms$decPart · drop ${drop + _lastDecodeDrop}';
        debugPrint('[CoreDeck Monitor Perf] $_activeEngineName | $summary');
        _perfSummary = summary;
      } else if (DisplayTouchMapper.shouldAutoShowKeyboard(map)) {
        // Ignore stale events right after user manually dismissed the keyboard
        if (DateTime.now().difference(_lastManualKeyboardClose).inMilliseconds > 350) {
          _openSoftKeyboard();
        }
      } else if (type == 'display_paused') {
        if (mounted) {
          setState(() {
            _pausedForGame = true;
            _transitionMessage = null;
            _statusMessage = 'Auto-paused while fullscreen game is active (saves GPU/FPS).';
          });
        }
      } else if (type == 'display_resumed') {
        if (mounted) setState(() => _pausedForGame = false);
      }
    } catch (_) {}
  }

  void _sendStreamJson(Map<String, dynamic> payload) {
    final encoded = jsonEncode(payload);
    if (_usingNativeDisplayStream) {
      unawaited(NativeMediaBridge.sendNativeDisplayStreamText(encoded));
      return;
    }
    final ws = _ws;
    if (ws == null) return;
    try {
      ws.sink.add(encoded);
    } catch (_) {}
  }

  /// Sends binary input packets (`0x47` gamepad, `0x4B` direct key/mouse, `0x4D` camera/mouse delta)
  /// via Native Kotlin WebSocket when active, falling back cleanly to Dart `_ws` so packets are
  /// NEVER silently dropped.
  void _sendDisplayBinary(Uint8List packet) {
    if (packet.isEmpty) return;
    if (_usingNativeDisplayStream) {
      unawaited(NativeMediaBridge.sendDisplayBinaryPacket(packet));
      return;
    }
    final ws = _ws;
    if (ws == null) return;
    try {
      ws.sink.add(packet);
    } catch (_) {}
  }

  bool get _hasActiveStream => _usingNativeDisplayStream || _ws != null;

  Future<void> _closeStream() async {
    _pendingInitH264Frames.clear();
    if (_usingNativeDisplayStream) {
      _usingNativeDisplayStream = false;
      await NativeMediaBridge.stopNativeDisplayStream();
    }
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
    // Anti White-Screen: never wipe _h264TextureId or _currentJpegFrame during display switch!
    _awaitingFreshStreamFrame = true;
    setState(() {
      _selectedDisplay = index;
      if (_hasRenderedFrame) {
        _transitionMessage = 'Connecting Monitor ${index + 1}...';
      }
      if (disp != null && disp.width > 0 && disp.height > 0) {
        _sourceSize = Size(disp.width.toDouble(), disp.height.toDouble());
      }
    });
    _recomputeAndPushVideoBounds(forceNotify: true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _recomputeAndPushVideoBounds(forceNotify: true);
    });
    _sendStreamJson({'type': 'select_display', 'displayIndex': index});
  }

  RenderBox? _getVideoRenderBox() {
    final ro = _videoViewportKey.currentContext?.findRenderObject();
    return (ro is RenderBox && ro.hasSize) ? ro : null;
  }

  void _sendTouchGlobal(String action, Offset globalPos, {int dy = 0, int dx = 0}) {
    final box = _getVideoRenderBox();
    if (!_hasActiveStream || box == null) return;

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

    _sendStreamJson({
      'type': 'touch',
      'action': action,
      'x': norm.dx,
      'y': norm.dy,
      if (dy != 0) 'dy': dy,
      if (dx != 0) 'dx': dx,
    });
  }

  void _sendCursorAction(String action, {int dx = 0, int dy = 0}) {
    if (!_hasActiveStream) return;
    if (action == 'move') {
      final now = DateTime.now();
      if (now.difference(_lastMoveSent).inMilliseconds < 12) return;
      _lastMoveSent = now;
    }
    _sendStreamJson({
      'type': 'cursor',
      'action': action,
      if (dx != 0) 'dx': dx,
      if (dy != 0) 'dy': dy,
    });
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
    _sendStreamJson({
      'type': 'cursor',
      'action': 'move',
      'dx': dx.clamp(-220, 220),
      'dy': dy.clamp(-220, 220),
    });
  }

  void _handleDoubleTapZoomAt(Offset globalPos) {
    if (_inputMode == DisplayInputMode.cursor) return;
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

  static const Color _matteSurfaceFill = _kMatteSurface;
  static const Cubic _emilEaseOut = Cubic(0.23, 1.0, 0.32, 1.0);

  Future<void> _setFitMode(DisplayFitMode next) async {
    if (_fitMode == next) return;
    HapticFeedback.selectionClick();
    _resetZoom();
    setState(() => _fitMode = next);
    _recomputeAndPushVideoBounds(forceNotify: true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _recomputeAndPushVideoBounds(forceNotify: true);
    });
    _scheduleToolbarAutoHide();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefFitModeKey, next.name);
  }

  Future<void> _setFpsOverride(DisplayFpsOverride next) async {
    if (_fpsOverride == next) return;
    HapticFeedback.selectionClick();
    setState(() => _fpsOverride = next);
    _scheduleToolbarAutoHide();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefFpsOverrideKey, next.name);
    final nextProfile = _resolveStreamProfile();
    await _openStream(
      _selectedDisplay,
      transitionLabel: 'Setting ${nextProfile.fps} FPS...',
    );
  }

  Future<void> _setMonitorResolution(String next) async {
    final normalized = AutoHideTabController.normalizeMonitorResolution(next);
    if (AutoHideTabController.instance.monitorResolution == normalized) return;
    HapticFeedback.selectionClick();
    await AutoHideTabController.instance.setMonitorResolution(normalized);
    if (mounted) setState(() {});
    _scheduleToolbarAutoHide();
    await _openStream(
      _selectedDisplay,
      transitionLabel: 'Switching to $normalized...',
    );
  }

  Future<T?> _showFrostedAnchoredMenu<T>({
    required BuildContext triggerContext,
    required double menuWidth,
    required List<({T value, String title, String? subtitle, bool selected})> items,
    required Color accent,
  }) async {
    final box = triggerContext.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return null;
    final mq = MediaQuery.of(context);
    final origin = box.localToGlobal(Offset.zero);
    final size = box.size;
    final double left = origin.dx
        .clamp(12.0, math.max(12.0, mq.size.width - menuWidth - 12.0))
        .toDouble();
    final double estHeight = items.length * 46.0 + 16.0;
    final double belowTop = origin.dy + size.height + 6.0;
    final double top = (belowTop + estHeight <= mq.size.height - 12.0)
        ? belowTop
        : math.max(12.0, origin.dy - estHeight - 6.0);

    _monitorMenuOpen = true;
    _toolbarAutoHideTimer?.cancel();
    final result = await showGeneralDialog<T>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Close menu',
      barrierColor: Colors.black.withValues(alpha: 0.24),
      transitionDuration: const Duration(milliseconds: 170),
      pageBuilder: (ctx, _, __) {
        return Stack(
          children: [
            Positioned(
              left: left,
              top: top,
              width: menuWidth,
              child: RepaintBoundary(
                child: Material(
                  color: Colors.transparent,
                  child: Container(
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: _kMatteSurface,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: _kMatteHairlineMed,
                        width: 1,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.48),
                          blurRadius: 20,
                          offset: const Offset(0, 8),
                        ),
                      ],
                    ),
                    child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final item in items)
                            TactilePress(
                              pressedScale: 0.97,
                              haptic: TactileHaptic.selection,
                              onTap: () => Navigator.of(ctx).pop(item.value),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 8,
                                ),
                                margin: const EdgeInsets.symmetric(vertical: 2),
                                decoration: BoxDecoration(
                                  color: item.selected
                                      ? _kMatteElevated
                                      : Colors.transparent,
                                  borderRadius: BorderRadius.circular(9),
                                  border: Border.all(
                                    color: item.selected
                                        ? accent.withValues(alpha: 0.42)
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
                                            item.title,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: item.selected ? accent : _kMatteText,
                                              fontSize: 12.5,
                                              fontWeight: item.selected
                                                  ? FontWeight.w600
                                                  : FontWeight.w500,
                                            ),
                                          ),
                                          if (item.subtitle != null &&
                                              item.subtitle!.isNotEmpty) ...[
                                            const SizedBox(height: 1),
                                            Text(
                                              item.subtitle!,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                color: _kMatteMuted,
                                                fontSize: 10.5,
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                    ),
                                    if (item.selected) ...[
                                      const SizedBox(width: 6),
                                      Icon(Icons.check_rounded, size: 15, color: accent),
                                    ],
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
          ],
        );
      },
      transitionBuilder: (ctx, anim, _, child) {
        final curved = CurvedAnimation(parent: anim, curve: _emilEaseOut);
        return FadeTransition(
          opacity: curved,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.95, end: 1.0).animate(curved),
            alignment: Alignment.topLeft,
            child: child,
          ),
        );
      },
    );
    _monitorMenuOpen = false;
    _scheduleToolbarAutoHide();
    return result;
  }

  Future<void> _confirmExitSecondScreen() async {
    if (!mounted) return;
    _toolbarAutoHideTimer?.cancel();
    final shouldExit = await showGlassConfirmDialog(
      context: context,
      title: 'Exit Monitor?',
      message:
          'Display streaming to your phone will stop and PC display mode will be restored.',
      icon: Icons.cast_connected_rounded,
      cancelLabel: 'Cancel',
      confirmLabel: 'Exit',
    );
    if (shouldExit == true && mounted) {
      Navigator.of(context).pop();
    } else if (mounted) {
      _scheduleToolbarAutoHide();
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
          if (_inputMode == DisplayInputMode.cursor) {
            // Cursor Mode: 0ms instant left-click (skip double-tap zoom & 195ms wait timer so
            // rapid taps dispatch native Windows double-clicks cleanly).
            _singleTapTimer?.cancel();
            _lastTapAt = DateTime.fromMillisecondsSinceEpoch(0);
            HapticFeedback.selectionClick();
            _sendCursorAction('tap');
            break;
          }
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
            _singleTapTimer?.cancel();
            _singleTapTimer = Timer(_doubleTapWindow, () {
              if (!mounted) return;
              HapticFeedback.selectionClick();
              _sendTouchGlobal('tap', tapPos);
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
      return ColoredBox(
        color: Colors.black,
        child: Center(
          child: Text(
            _statusMessage ?? 'Waiting for frames...',
            style: const TextStyle(color: Colors.white70, fontSize: 13),
          ),
        ),
      );
    }

    // Strictly isolate the live hardware video Texture in its own RepaintBoundary so HUD,
    // Virtual Gamepad, and latency badges NEVER trigger texture rebuilds (FilterQuality.low
    // avoids Vulkan mipmap overhead on Impeller / MediaTek HyperOS).
    final Widget mediaChild = RepaintBoundary(
      key: const ValueKey('monitor_video_repaint_boundary'),
      child: _h264TextureId != null
          ? Texture(
              key: ValueKey<int>(_h264TextureId!),
              textureId: _h264TextureId!,
              filterQuality: FilterQuality.low,
            )
          : Image.memory(
              _currentJpegFrame!,
              fit: BoxFit.fill,
              gaplessPlayback: true,
              filterQuality: FilterQuality.low,
            ),
    );

    final baseFitFrame = _fitMode == DisplayFitMode.fit
        ? DisplayTouchMapper.computeRenderRect(
            boxSize: boxSize,
            sourceSize: _sourceSize,
            fitMode: DisplayFitMode.fit,
          )
        : null;

    // Strictly opaque black canvas behind Texture (ZERO Opacity, ColorFilter, or light scrim),
    // and direct screen-space Positioned.fromRect layout (ZERO Transform matrix layer) so Android
    // Impeller composites the hardware SurfaceProducer texture accurately with crisp true blacks.
    // In Fit mode, ClipRect clips strictly to the 16:9 frame so letterbox margins stay punch-hole safe!
    return ColoredBox(
      color: Colors.black,
      child: ClipRect(
        clipper: baseFitFrame != null ? _RectFrameClipper(baseFitFrame) : null,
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
      ),
    );
  }

  Widget _buildMonitorPicker(Color accent) {
    final safeIdx = _selectedDisplay.clamp(0, _displays.length - 1);
    final active = _displays[safeIdx];
    final shortTag = 'Mon ${active.index + 1}';

    return Builder(
      builder: (triggerCtx) => Tooltip(
        message: 'Select Monitor',
        child: TactilePress(
          pressedScale: 0.95,
          haptic: TactileHaptic.selection,
          onTap: () async {
            final selected = await _showFrostedAnchoredMenu<int>(
              triggerContext: triggerCtx,
              menuWidth: 214,
              accent: accent,
              items: [
                for (final d in _displays)
                  (
                    value: d.index,
                    title:
                        'Monitor ${d.index + 1} (${d.isPrimary ? "Primary" : (d.isVirtualLikely ? "Virtual" : "External")})',
                    subtitle: '${d.width}x${d.height}',
                    selected: d.index == safeIdx,
                  ),
              ],
            );
            if (selected != null && mounted) {
              _switchDisplay(selected);
            }
          },
          child: Container(
            height: 28,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            decoration: BoxDecoration(
              color: Colors.transparent,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  shortTag,
                  style: const TextStyle(
                    color: _kMatteText,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 2),
                const Icon(
                  Icons.keyboard_arrow_down_rounded,
                  size: 15,
                  color: _kMatteMuted,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFitPicker(Color accent) {
    return Builder(
      builder: (triggerCtx) => _CompactToolbarChip(
        label: DisplayTouchMapper.labelForFit(_fitMode),
        highlighted: false,
        accent: accent,
        onTap: () async {
          final picked = await _showFrostedAnchoredMenu<DisplayFitMode>(
            triggerContext: triggerCtx,
            menuWidth: 168,
            accent: accent,
            items: [
              (
                value: DisplayFitMode.fit,
                title: 'Fit',
                subtitle: 'Full 16:9',
                selected: _fitMode == DisplayFitMode.fit,
              ),
              (
                value: DisplayFitMode.fill,
                title: 'Fill',
                subtitle: 'Fill screen',
                selected: _fitMode == DisplayFitMode.fill,
              ),
              (
                value: DisplayFitMode.stretch,
                title: 'Stretch',
                subtitle: 'Full stretch',
                selected: _fitMode == DisplayFitMode.stretch,
              ),
            ],
          );
          if (picked != null && mounted) {
            await _setFitMode(picked);
          }
        },
      ),
    );
  }

  Widget _buildFpsPicker(String label, Color accent) {
    return Builder(
      builder: (triggerCtx) => Tooltip(
        message: _perfSummary.isNotEmpty
            ? '$_activeEngineName ($_activeCodecLabel) | $_perfSummary'
            : (_activeEngineName.isEmpty
                ? 'FPS & Codec ($_activeCodecLabel)'
                : 'Engine: $_activeEngineName ($_activeCodecLabel)'),
        child: _CompactToolbarChip(
          label: label,
          highlighted: false,
          accent: accent,
          onTap: () async {
            final picked = await _showFrostedAnchoredMenu<DisplayFpsOverride>(
              triggerContext: triggerCtx,
              menuWidth: 176,
              accent: accent,
              items: [
                (
                  value: DisplayFpsOverride.auto,
                  title: 'Auto',
                  subtitle: 'USB 60 / LAN 30',
                  selected: _fpsOverride == DisplayFpsOverride.auto,
                ),
                (
                  value: DisplayFpsOverride.fps30,
                  title: '30 FPS',
                  subtitle: 'Battery saver',
                  selected: _fpsOverride == DisplayFpsOverride.fps30,
                ),
                (
                  value: DisplayFpsOverride.fps60,
                  title: '60 FPS',
                  subtitle: 'Full smoothness',
                  selected: _fpsOverride == DisplayFpsOverride.fps60,
                ),
              ],
            );
            if (picked != null && mounted) {
              await _setFpsOverride(picked);
            }
          },
        ),
      ),
    );
  }

  Widget _buildResolutionPicker(Color accent) {
    final currentRes = AutoHideTabController.instance.monitorResolution;
    return Builder(
      builder: (triggerCtx) => Tooltip(
        message: 'Stream Resolution ($currentRes)',
        child: _CompactToolbarChip(
          key: const ValueKey('monitor_resolution_picker'),
          label: currentRes,
          highlighted: false,
          accent: accent,
          onTap: () async {
            final picked = await _showFrostedAnchoredMenu<String>(
              triggerContext: triggerCtx,
              menuWidth: 176,
              accent: accent,
              items: [
                (
                  value: '480p',
                  title: '480p',
                  subtitle: '854×480',
                  selected: currentRes == '480p',
                ),
                (
                  value: '720p',
                  title: '720p',
                  subtitle: '1280×720',
                  selected: currentRes == '720p',
                ),
                (
                  value: '900p',
                  title: '900p',
                  subtitle: '1600×900',
                  selected: currentRes == '900p',
                ),
                (
                  value: '1080p',
                  title: '1080p',
                  subtitle: '1920×1080',
                  selected: currentRes == '1080p',
                ),
              ],
            );
            if (picked != null && mounted) {
              await _setMonitorResolution(picked);
            }
          },
        ),
      ),
    );
  }

  /// Computes safe floating-control bounds strictly inside the rendered video display area
  /// AND respecting horizontal/vertical SafeArea + displayCutout (punch-hole safe in both landscape sides!).
  Rect _computeSafeVideoBounds(Size boxSize, EdgeInsets pad) {
    return DisplayTouchMapper.computeSafeVideoBounds(
      boxSize: boxSize,
      sourceSize: _sourceSize,
      fitMode: _fitMode,
      safePadding: pad,
    );
  }

  /// Right black bar vertical cluster: `+` (Ctrl+), 3-dot vertical `More` handle,
  /// `bolt` Smart Actions, and `−` (Ctrl-). Unified Double-Bezel Warm Charcoal Matte.
  Widget _buildRightBlackBarControls({
    required double scale,
    required double opacity,
    required Color accent,
  }) {
    final btnSize = (28.0 * scale).clamp(24.0, 38.0);
    final handleW = (26.0 * scale).clamp(22.0, 36.0);
    final handleH = (48.0 * scale).clamp(38.0, 64.0);
    final gap = (7.0 * scale).clamp(5.0, 11.0);
    final dotSize = (3.8 * scale).clamp(3.0, 5.2);

    Widget wrapControlBezel({
      Key? key,
      required double width,
      required double height,
      required double outerRadius,
      required bool active,
      required Widget child,
    }) {
      const double inset = 1.8;
      final innerRadius = math.max(4.0, outerRadius - inset);
      return AnimatedContainer(
        key: key,
        duration: const Duration(milliseconds: 160),
        curve: _emilEaseOut,
        width: width,
        height: height,
        padding: const EdgeInsets.all(inset),
        decoration: BoxDecoration(
          color: _kMatteBezelWell,
          borderRadius: BorderRadius.circular(outerRadius),
          border: Border.all(
            color: active ? accent.withValues(alpha: 0.45) : _kMatteHairline,
            width: 0.85,
          ),
        ),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: _emilEaseOut,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active
                ? Color.alphaBlend(accent.withValues(alpha: 0.12), _kMatteSurface)
                : null,
            gradient: active
                ? null
                : const LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [_kMatteSurfaceTop, _kMatteSurface, _kMatteSurfaceBot],
                    stops: [0.0, 0.48, 1.0],
                  ),
            borderRadius: BorderRadius.circular(innerRadius),
            border: Border.all(
              color: active ? accent : _kMatteCatchLight,
              width: active ? 1.1 : 0.8,
            ),
          ),
          child: child,
        ),
      );
    }

    Widget zoomBtn({
      required String symbol,
      required String tooltip,
      required VoidCallback onTap,
    }) {
      return Tooltip(
        message: tooltip,
        child: TactilePress(
          pressedScale: 0.92,
          haptic: TactileHaptic.selection,
          onTap: onTap,
          child: wrapControlBezel(
            width: btnSize,
            height: btnSize,
            outerRadius: 9,
            active: false,
            child: Text(
              symbol,
              style: TextStyle(
                color: _kMatteText,
                fontSize: (13.5 * scale).clamp(11.0, 18.0),
                fontFamily: 'monospace',
                fontWeight: FontWeight.w600,
                height: 1.0,
              ),
            ),
          ),
        ),
      );
    }

    return Opacity(
      opacity: opacity.clamp(0.25, 1.0),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          zoomBtn(
            symbol: '+',
            tooltip: 'Zoom In Text (Ctrl +)',
            onTap: () => _sendAppTextZoom('PLUS'),
          ),
          SizedBox(height: gap),
          Tooltip(
            message: _rightUtilityOpen ? 'Close Quick Controls' : 'Open Quick Controls',
            child: TactilePress(
              pressedScale: 0.94,
              haptic: TactileHaptic.selection,
              onTap: () {
                _toolbarAutoHideTimer?.cancel();
                final willOpen = !_rightUtilityOpen;
                if (!willOpen) {
                  _endMonitorAltTab();
                }
                setState(() {
                  _rightUtilityOpen = willOpen;
                  if (willOpen) _smartActionsOpen = false;
                  if (!willOpen) _audioSectionExpanded = false;
                });
                if (willOpen) {
                  _loadAudioQuickState();
                  unawaited(_refreshSleepTimerStatus());
                } else {
                  _scheduleToolbarAutoHide();
                }
              },
              child: wrapControlBezel(
                key: const ValueKey('monitor_quick_controls_btn'),
                width: handleW,
                height: handleH,
                outerRadius: 999,
                active: _rightUtilityOpen,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    for (int i = 0; i < 3; i++)
                      Container(
                        width: dotSize,
                        height: dotSize,
                        margin: EdgeInsets.symmetric(vertical: (2.0 * scale).clamp(1.5, 3.0)),
                        decoration: BoxDecoration(
                          color: _rightUtilityOpen ? accent : _kMatteText,
                          shape: BoxShape.circle,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          SizedBox(height: gap),
          Tooltip(
            message: _smartActionsOpen ? 'Close Smart Actions' : 'Open Smart Actions',
            child: TactilePress(
              pressedScale: 0.94,
              haptic: TactileHaptic.selection,
              onTap: () {
                _toolbarAutoHideTimer?.cancel();
                final willOpen = !_smartActionsOpen;
                if (willOpen) {
                  _endMonitorAltTab();
                }
                setState(() {
                  _smartActionsOpen = willOpen;
                  if (willOpen) {
                    _rightUtilityOpen = false;
                    _audioSectionExpanded = false;
                  }
                });
              },
              child: wrapControlBezel(
                key: const ValueKey('monitor_smart_actions_btn'),
                width: btnSize,
                height: btnSize,
                outerRadius: 9,
                active: _smartActionsOpen,
                child: Icon(
                  Icons.bolt_rounded,
                  size: (15.0 * scale).clamp(12.5, 19.5),
                  color: _smartActionsOpen ? accent : _kMatteText,
                ),
              ),
            ),
          ),
          SizedBox(height: gap),
          zoomBtn(
            symbol: '−',
            tooltip: 'Zoom Out Text (Ctrl -)',
            onTap: () => _sendAppTextZoom('MINUS'),
          ),
        ],
      ),
    );
  }

  Widget _buildToolbarDivider() {
    return Container(
      width: 1,
      height: 14,
      margin: const EdgeInsets.symmetric(horizontal: 4),
      color: _kMatteHairlineMed,
    );
  }

  BoxDecoration _exitDecorationFor(MonitorIconStyle style, double size) {
    return switch (style) {
      MonitorIconStyle.plain => const BoxDecoration(color: Colors.transparent),
      MonitorIconStyle.glassOutline => BoxDecoration(
          color: _kMatteSurface,
          borderRadius: BorderRadius.circular((size * 0.32).clamp(8.0, 14.0)),
          border: Border.all(
            color: _kMatteHairlineMed,
            width: 1,
          ),
        ),
      MonitorIconStyle.solidPill => BoxDecoration(
          color: _kMatteSurface,
          borderRadius: BorderRadius.circular(size / 2),
          border: Border.all(
            color: _kMatteHairline,
            width: 1,
          ),
        ),
    };
  }

  BorderRadius _toolbarBorderRadiusFor(MonitorIconStyle style) {
    return switch (style) {
      MonitorIconStyle.plain => BorderRadius.circular(13),
      MonitorIconStyle.glassOutline => BorderRadius.circular(14),
      MonitorIconStyle.solidPill => BorderRadius.circular(999),
    };
  }

  /// Compact, vertically centered `More` Drawer matching `monitor_drawer_preview.html`:
  /// - Zero emoji, strictly monochrome Material Icons
  /// - NO scroll wheel and NO +/- zoom inside the drawer
  /// - Row 1: Output cycle pill (`PC` / `HP` / `PC+HP` via real AudioRoutingController)
  ///          + `Mic` pill (via real PhoneMicController)
  /// - Row 2: Thin Volume slider with integrated monochrome Mute button (real DeckService)
  /// - Row 3: Mini media controls (Prev / Play-Pause / Next) + `Hold Alt+Tab` (LiquidHoldButton)
  AudioRoutingController _ensureAudioRouting() {
    final existing = widget.audioRoutingController ?? _fallbackAudioRouting;
    if (existing != null) return existing;
    final created = AudioRoutingController(widget.connectionManager);
    _fallbackAudioRouting = created;
    return created;
  }

  PhoneMicController _ensurePhoneMic() {
    final existing = widget.phoneMicController ?? _fallbackPhoneMic;
    if (existing != null) return existing;
    final created = PhoneMicController(widget.connectionManager);
    _fallbackPhoneMic = created;
    return created;
  }

  /// Persistent Smart Actions / Media Drawer (dark frosted glass matching Quick Controls).
  /// NEVER auto-dismisses when tapping the Monitor display — only closes via its own `×` button
  /// (or toggling the black bar Smart Actions button).
  Widget _buildSmartActionsDrawer(
    Rect safeVideo,
    Size boxSize,
    Color accent, {
    required bool dockOnLeft,
  }) {
    final actions = <({String label, IconData icon, VoidCallback onTap})>[
      (
        label: 'Skip Ad',
        icon: Icons.fast_forward_rounded,
        onTap: () => unawaited(
          _deckService.sendBrowserPlayerControl('skip_ad').catchError((_) => (ok: false, message: '')),
        ),
      ),
      (
        label: '-10s',
        icon: Icons.replay_10_rounded,
        onTap: () => _deckService.sendKeyboardCombo(const ['J']),
      ),
      (
        label: '+10s',
        icon: Icons.forward_10_rounded,
        onTap: () => _deckService.sendKeyboardCombo(const ['L']),
      ),
      (
        label: 'Theater',
        icon: Icons.crop_16_9_rounded,
        onTap: () => _deckService.sendKeyboardCombo(const ['T']),
      ),
      (
        label: 'Next Ep',
        icon: Icons.skip_next_rounded,
        onTap: () => unawaited(
          _deckService.sendBrowserPlayerControl('next').catchError((_) => (ok: false, message: '')),
        ),
      ),
      (
        label: 'Fullscreen',
        icon: Icons.fullscreen_rounded,
        onTap: () => _deckService.sendKeyboardCombo(const ['F']),
      ),
    ];

    final extraActions = _smartContextKind == 'vscode'
        ? <({String label, IconData icon, VoidCallback onTap})>[
            (
              label: 'Save',
              icon: Icons.save_outlined,
              onTap: () => _deckService.sendKeyboardCombo(const ['CTRL', 'S']),
            ),
            (
              label: 'Run',
              icon: Icons.play_arrow_rounded,
              onTap: () => _deckService.sendKeyboardCombo(const ['F5']),
            ),
          ]
        : <({String label, IconData icon, VoidCallback onTap})>[
            (
              label: 'Play/Pause',
              icon: Icons.play_arrow_rounded,
              onTap: () => unawaited(
                _deckService.sendBrowserPlayerControl('toggle_play').catchError((_) => (ok: false, message: '')),
              ),
            ),
            (
              label: 'Numbers',
              icon: Icons.pin_outlined,
              onTap: () => unawaited(
                _deckService.showScreenNumbers().catchError((_) => (ok: false, message: '')),
              ),
            ),
          ];

    final allActions = [...actions, ...extraActions];
    final double panelW = 248.0.clamp(196.0, math.max(196.0, safeVideo.width - 16.0));
    final double panelLeft = dockOnLeft
        ? (safeVideo.left + 8.0).clamp(
            safeVideo.left + 4.0,
            math.max(safeVideo.left + 4.0, safeVideo.right - panelW - 4.0),
          )
        : (safeVideo.right - 8.0 - panelW).clamp(safeVideo.left + 4.0, safeVideo.right);
    final double panelMaxH = (safeVideo.height - 16.0).clamp(172.0, 320.0);
    final double panelH = math.min(panelMaxH, 232.0);
    final double panelTop = (safeVideo.top + (safeVideo.height - panelH) / 2.0).clamp(
      safeVideo.top + 6.0,
      math.max(safeVideo.top + 6.0, safeVideo.bottom - panelH - 6.0),
    );

    return AnimatedPositioned(
      key: const ValueKey('monitor_smart_actions_drawer'),
      duration: const Duration(milliseconds: 180),
      curve: _emilEaseOut,
      left: panelLeft,
      top: panelTop,
      width: panelW,
      height: panelH,
      child: RepaintBoundary(
        child: Material(
          color: Colors.transparent,
          child: Container(
            padding: const EdgeInsets.all(2.5),
            decoration: BoxDecoration(
              color: _kMatteBezelWell,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: _kMatteHairline,
                width: 0.9,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.44),
                  blurRadius: 18,
                  offset: const Offset(0, 6),
                ),
              ],
            ),
            child: Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [_kMatteSurfaceTop, _kMatteSurface, _kMatteSurfaceBot],
                  stops: [0.0, 0.46, 1.0],
                ),
                borderRadius: BorderRadius.circular(15.5),
                border: Border.all(
                  color: _kMatteCatchLight,
                  width: 0.85,
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 6,
                        height: 6,
                        margin: const EdgeInsets.only(right: 7),
                        decoration: BoxDecoration(
                          color: accent,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const Expanded(
                        child: Text(
                          'Smart Actions',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: _kMatteText,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.1,
                          ),
                        ),
                      ),
                      Tooltip(
                        message: 'Close Smart Actions',
                        child: TactilePress(
                          pressedScale: 0.90,
                          haptic: TactileHaptic.selection,
                          onTap: () => setState(() => _smartActionsOpen = false),
                          child: Container(
                            key: const ValueKey('monitor_smart_actions_close_btn'),
                            width: 28,
                            height: 28,
                            decoration: BoxDecoration(
                              color: _kMatteElevated,
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(color: _kMatteHairline),
                            ),
                            child: const Icon(
                              Icons.close_rounded,
                              size: 15,
                              color: _kMatteText,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 9),
                  Expanded(
                    child: SingleChildScrollView(
                      physics: const ClampingScrollPhysics(),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (int row = 0; row < allActions.length; row += 2) ...[
                            if (row > 0) const SizedBox(height: 6),
                            Row(
                              children: [
                                Expanded(
                                  child: _buildSmartActionTile(allActions[row], accent),
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: row + 1 < allActions.length
                                      ? _buildSmartActionTile(allActions[row + 1], accent)
                                      : const SizedBox.shrink(),
                                ),
                              ],
                            ),
                          ],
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
    );
  }

  Widget _buildSmartActionTile(
    ({String label, IconData icon, VoidCallback onTap}) action,
    Color accent,
  ) {
    return TactilePress(
      pressedScale: 0.95,
      haptic: TactileHaptic.light,
      onTap: action.onTap,
      child: Container(
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          color: _kMatteElevated,
          borderRadius: BorderRadius.circular(11),
          border: Border.all(color: _kMatteHairline),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(action.icon, size: 14.5, color: _kMatteText),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                action.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: _kMatteText,
                  letterSpacing: -0.1,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildUnifiedRightPopover(
    Rect safeVideo,
    Size boxSize,
    Color accent, {
    required bool dockOnLeft,
  }) {
    final routingCtrl = widget.audioRoutingController ?? _fallbackAudioRouting;
    final phoneMicCtrl = widget.phoneMicController ?? _fallbackPhoneMic;
    const Color amber = _kMatteAmber;
    const Color terracotta = _kMatteRed;

    final double targetW = _audioSectionExpanded ? 268.0 : 258.0;
    final double panelW = targetW.clamp(200.0, math.max(200.0, safeVideo.width - 16.0));
    final double panelLeft = dockOnLeft
        ? (safeVideo.left + 8.0).clamp(
            safeVideo.left + 4.0,
            math.max(safeVideo.left + 4.0, safeVideo.right - panelW - 4.0),
          )
        : (safeVideo.right - 8.0 - panelW).clamp(safeVideo.left + 4.0, safeVideo.right);
    final double panelMaxH = (safeVideo.height - 12.0).clamp(180.0, 420.0);
    final bool sleepTimerVisible = _sleepTimer.active && _sleepTimer.remainingSeconds > 0;
    final bool isEffectiveMuted = _pcMasterMuted || _pcVolumePercent == 0;
    final Color speakerStateColor = isEffectiveMuted ? terracotta : amber;
    final Color speakerFill = Color.alphaBlend(
      speakerStateColor.withValues(alpha: isEffectiveMuted ? 0.12 : 0.11),
      _kMatteSurface,
    );

    return Positioned(
      key: const ValueKey('monitor_quick_controls_drawer'),
      left: panelLeft,
      top: safeVideo.top + 6.0,
      bottom: (boxSize.height - safeVideo.bottom + 6.0).clamp(0.0, boxSize.height),
      width: panelW,
      child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: panelMaxH),
          child: RepaintBoundary(
            child: Material(
              color: Colors.transparent,
              child: Container(
                padding: const EdgeInsets.all(2.5),
                decoration: BoxDecoration(
                  color: _kMatteBezelWell,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(
                    color: _kMatteHairline,
                    width: 0.9,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.44),
                      blurRadius: 18,
                      offset: const Offset(0, 6),
                    ),
                  ],
                ),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  curve: _emilEaseOut,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [_kMatteSurfaceTop, _kMatteSurface, _kMatteSurfaceBot],
                      stops: [0.0, 0.46, 1.0],
                    ),
                    borderRadius: BorderRadius.circular(15.5),
                    border: Border.all(
                      color: _kMatteCatchLight,
                      width: 0.85,
                    ),
                  ),
                  child: SingleChildScrollView(
                    physics: const ClampingScrollPhysics(),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // Mini Header (NO Tutup button: tap display outside drawer to dismiss smoothly)
                        Row(
                          children: [
                            Container(
                              width: 6,
                              height: 6,
                              margin: const EdgeInsets.only(right: 7),
                              decoration: const BoxDecoration(
                                color: amber,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const Expanded(
                              child: Text(
                                'Quick Controls',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: _kMatteText,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  letterSpacing: -0.1,
                                ),
                              ),
                            ),
                            Tooltip(
                              message: 'Per-App Mixer',
                              child: TactilePress(
                                pressedScale: 0.94,
                                haptic: TactileHaptic.selection,
                                onTap: () {
                                  final willExpand = !_audioSectionExpanded;
                                  setState(() => _audioSectionExpanded = willExpand);
                                  if (willExpand) {
                                    _loadAudioQuickState(showLoading: _audioSessions.isEmpty);
                                  }
                                },
                                child: AnimatedContainer(
                                  duration: const Duration(milliseconds: 160),
                                  curve: _emilEaseOut,
                                  constraints: const BoxConstraints(minWidth: 36, minHeight: 26),
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                  decoration: BoxDecoration(
                                    color: _audioSectionExpanded
                                        ? Color.alphaBlend(
                                            amber.withValues(alpha: 0.11),
                                            _kMatteSurface,
                                          )
                                        : _kMatteElevated,
                                    borderRadius: BorderRadius.circular(9),
                                    border: Border.all(
                                      color: _audioSectionExpanded
                                          ? amber
                                          : GlassDialogTokens.hairline,
                                      width: _audioSectionExpanded ? 1.2 : 1.0,
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.tune_rounded,
                                        size: 13.5,
                                        color: _audioSectionExpanded ? amber : _kMatteText,
                                      ),
                                      const SizedBox(width: 4),
                                      Text(
                                        'Mixer',
                                        style: TextStyle(
                                          fontSize: 10.5,
                                          fontWeight: FontWeight.w600,
                                          color: _audioSectionExpanded ? amber : _kMatteText,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),

                        const SizedBox(height: 6),

                        // Slim Sleep Timer countdown chip (ONLY when active && remainingSeconds > 0)
                        if (sleepTimerVisible) ...[
                          Container(
                            key: const ValueKey('quick_controls_sleep_timer_chip'),
                            height: 28,
                            padding: const EdgeInsets.fromLTRB(9, 0, 4, 0),
                            decoration: BoxDecoration(
                              color: Color.alphaBlend(
                                amber.withValues(alpha: 0.11),
                                _kMatteSurface,
                              ),
                              borderRadius: BorderRadius.circular(9),
                              border: Border.all(
                                color: amber.withValues(alpha: 0.50),
                                width: 1,
                              ),
                            ),
                            child: Row(
                              children: [
                                const Icon(Icons.bedtime_outlined, size: 13, color: amber),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    'Sleep ${_sleepTimer.formattedRemaining}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: _kMatteText,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      fontFeatures: [FontFeature.tabularFigures()],
                                    ),
                                  ),
                                ),
                                Tooltip(
                                  message: 'Cancel Sleep Timer',
                                  child: InkWell(
                                    key: const ValueKey('quick_controls_sleep_timer_cancel'),
                                    borderRadius: BorderRadius.circular(999),
                                    onTap: _cancellingSleepTimer ? null : _cancelSleepTimer,
                                    child: Padding(
                                      padding: const EdgeInsets.all(4),
                                      child: _cancellingSleepTimer
                                          ? const SizedBox(
                                              width: 11,
                                              height: 11,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 1.5,
                                                color: amber,
                                              ),
                                            )
                                          : const Icon(
                                              Icons.close_rounded,
                                              size: 14,
                                              color: _kMatteText,
                                            ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 6),
                        ],

                        // Row 1: Output cycle pill (PC / HP / PC+HP) + Mic pill (unified pad style)
                        Row(
                          children: [
                            Expanded(
                              child: routingCtrl != null
                                  ? AnimatedBuilder(
                                      animation: routingCtrl,
                                      builder: (_, __) {
                                        final mode = routingCtrl.mode;
                                        final active = mode != AudioRoutingMode.pc;
                                        final label = switch (mode) {
                                          AudioRoutingMode.pc => 'PC',
                                          AudioRoutingMode.phone => 'Phone',
                                          AudioRoutingMode.both => 'PC+Phone',
                                        };
                                        final icon = switch (mode) {
                                          AudioRoutingMode.pc => Icons.desktop_windows_rounded,
                                          AudioRoutingMode.phone => Icons.smartphone_rounded,
                                          AudioRoutingMode.both => Icons.devices_rounded,
                                        };
                                        return _buildQuickTogglePill(
                                          icon: icon,
                                          label: label,
                                          active: active,
                                          busy: routingCtrl.isBusy,
                                          activeColor: amber,
                                          tooltip: 'Switch Output: PC / Phone / Both',
                                          onTap: routingCtrl.isBusy
                                              ? null
                                              : () => routingCtrl.cycleMode(),
                                        );
                                      },
                                    )
                                  : _buildQuickTogglePill(
                                      icon: Icons.desktop_windows_rounded,
                                      label: 'PC',
                                      active: false,
                                      busy: false,
                                      activeColor: amber,
                                      tooltip: 'Switch Output: PC / Phone / Both',
                                      onTap: () {
                                        final ctrl = _ensureAudioRouting();
                                        setState(() {});
                                        ctrl.cycleMode();
                                      },
                                    ),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: phoneMicCtrl != null
                                  ? AnimatedBuilder(
                                      animation: phoneMicCtrl,
                                      builder: (_, __) {
                                        final active = phoneMicCtrl.isActive;
                                        final busy = phoneMicCtrl.isConnecting;
                                        return _buildQuickTogglePill(
                                          icon: active
                                              ? Icons.mic_rounded
                                              : Icons.mic_off_rounded,
                                          label: active ? 'Mic On' : 'Mic Off',
                                          active: active || busy,
                                          busy: busy,
                                          activeColor: amber,
                                          offDanger: true,
                                          tooltip: active
                                              ? 'Disable Phone Mic'
                                              : 'Enable Phone Mic to PC',
                                          onTap: () => phoneMicCtrl.toggle(),
                                        );
                                      },
                                    )
                                  : _buildQuickTogglePill(
                                      icon: Icons.mic_off_rounded,
                                      label: 'Mic Off',
                                      active: false,
                                      busy: false,
                                      activeColor: amber,
                                      offDanger: true,
                                      tooltip: 'Enable Phone Mic to PC',
                                      onTap: () {
                                        final ctrl = _ensurePhoneMic();
                                        setState(() {});
                                        ctrl.toggle();
                                      },
                                    ),
                            ),
                          ],
                        ),

                        // Subtle Phone Mic Loopback indicator/toggle (ONLY when Phone Mic is active)
                        if (phoneMicCtrl != null)
                          AnimatedBuilder(
                            animation: phoneMicCtrl,
                            builder: (_, __) {
                              if (!phoneMicCtrl.isActive) {
                                return const SizedBox.shrink();
                              }
                              final loopbackOn = phoneMicCtrl.loopbackEnabled;
                              return Padding(
                                padding: const EdgeInsets.only(top: 6),
                                child: TactilePress(
                                  enabled: !phoneMicCtrl.isLoopbackBusy,
                                  pressedScale: 0.97,
                                  haptic: TactileHaptic.selection,
                                  onTap: () => phoneMicCtrl.setLoopback(!loopbackOn),
                                  child: AnimatedContainer(
                                    duration: const Duration(milliseconds: 160),
                                    curve: _emilEaseOut,
                                    height: 28,
                                    padding: const EdgeInsets.symmetric(horizontal: 10),
                                    decoration: BoxDecoration(
                                      color: loopbackOn
                                          ? Color.alphaBlend(
                                              amber.withValues(alpha: 0.11),
                                              _kMatteSurface,
                                            )
                                          : _kMatteField,
                                      borderRadius: BorderRadius.circular(9),
                                      border: Border.all(
                                        color: loopbackOn
                                            ? amber.withValues(alpha: 0.65)
                                            : _kMatteHairlineMed,
                                        width: 1,
                                      ),
                                    ),
                                    child: Row(
                                      children: [
                                        Icon(
                                          Icons.hearing_rounded,
                                          size: 13.5,
                                          color: loopbackOn ? amber : _kMatteMuted,
                                        ),
                                        const SizedBox(width: 6),
                                        const Expanded(
                                          child: Text(
                                            'Loopback',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: _kMatteText,
                                              fontSize: 11,
                                              fontWeight: FontWeight.w500,
                                            ),
                                          ),
                                        ),
                                        Text(
                                          loopbackOn ? 'On' : 'Off',
                                          style: TextStyle(
                                            color: loopbackOn ? amber : _kMatteMuted,
                                            fontSize: 10.5,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),

                        const SizedBox(height: 6),

                        // Row 2: Unified Speaker Mute pad + Champagne Amber Volume slider (Audio Mixer matched)
                        Row(
                          children: [
                            Tooltip(
                              message: isEffectiveMuted ? 'Unmute PC' : 'Mute PC',
                              child: TactilePress(
                                pressedScale: 0.94,
                                haptic: TactileHaptic.selection,
                                onTap: _toggleSideMasterMute,
                                child: AnimatedContainer(
                                  key: const ValueKey('quick_controls_speaker_mute_btn'),
                                  duration: const Duration(milliseconds: 160),
                                  curve: _emilEaseOut,
                                  width: 32,
                                  height: 32,
                                  decoration: BoxDecoration(
                                    color: speakerFill,
                                    borderRadius: BorderRadius.circular(9),
                                    border: Border.all(
                                      color: isEffectiveMuted
                                          ? terracotta.withValues(alpha: 0.85)
                                          : amber,
                                      width: 1.2,
                                    ),
                                  ),
                                  child: Center(
                                    child: Icon(
                                      isEffectiveMuted
                                          ? Icons.volume_off_rounded
                                          : Icons.volume_up_rounded,
                                      size: 16,
                                      color: speakerStateColor,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            Expanded(
                              child: SizedBox(
                                height: 32,
                                child: SliderTheme(
                                  data: SliderTheme.of(context).copyWith(
                                    trackHeight: 4,
                                    thumbShape: const RoundSliderThumbShape(
                                      enabledThumbRadius: 6,
                                    ),
                                    overlayShape: const RoundSliderOverlayShape(
                                      overlayRadius: 11,
                                    ),
                                    activeTrackColor: isEffectiveMuted
                                        ? const Color(0xFF4A4743)
                                        : amber,
                                    inactiveTrackColor: const Color(0xFF3A3835),
                                    thumbColor: isEffectiveMuted ? _kMatteMuted : amber,
                                    overlayColor: amber.withValues(alpha: 0.16),
                                  ),
                                  child: Slider(
                                    value: (isEffectiveMuted ? 0 : _pcVolumePercent).toDouble(),
                                    min: 0,
                                    max: 100,
                                    onChangeStart: (_) => HapticFeedback.selectionClick(),
                                    onChanged: _onSideVolumeChanged,
                                  ),
                                ),
                              ),
                            ),
                            SizedBox(
                              width: 32,
                              child: Text(
                                isEffectiveMuted ? '0%' : '$_pcVolumePercent%',
                                textAlign: TextAlign.right,
                                style: TextStyle(
                                  color: isEffectiveMuted ? terracotta : _kMatteText,
                                  fontSize: 10.5,
                                  fontFamily: 'monospace',
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                ),
                              ),
                            ),
                          ],
                        ),

                        if (_audioSectionExpanded) ...[
                          const SizedBox(height: 6),
                          _buildExpandablePerAppMixer(amber, terracotta),
                        ],

                        const SizedBox(height: 6),
                        const Divider(height: 1, color: _kMatteHairline),
                        const SizedBox(height: 6),

                        // Row 3: Mini Media Controls (Prev / Play-Pause / Next) + Hold Alt+Tab (LiquidHoldButton)
                        Row(
                          children: [
                            Container(
                              height: 34,
                              padding: const EdgeInsets.all(3),
                              decoration: BoxDecoration(
                                color: _kMatteField,
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: _kMatteHairline,
                                  width: 1,
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  _buildMiniMediaIcon(
                                    tooltip: 'Previous',
                                    icon: Icons.skip_previous_rounded,
                                    onTap: () =>
                                        _deckService.sendKeyboardCombo(const ['MEDIA_PREV']),
                                  ),
                                  _buildMiniMediaIcon(
                                    tooltip: 'Play / Pause',
                                    icon: _mediaIsPlaying
                                        ? Icons.pause_rounded
                                        : Icons.play_arrow_rounded,
                                    highlighted: true,
                                    onTap: () {
                                      setState(() => _mediaIsPlaying = !_mediaIsPlaying);
                                      _deckService.sendKeyboardCombo(
                                        const ['MEDIA_PLAY_PAUSE'],
                                      );
                                    },
                                  ),
                                  _buildMiniMediaIcon(
                                    tooltip: 'Next',
                                    icon: Icons.skip_next_rounded,
                                    onTap: () =>
                                        _deckService.sendKeyboardCombo(const ['MEDIA_NEXT']),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 7),
                            Expanded(
                              child: LiquidHoldButton(
                                borderRadius: BorderRadius.circular(10),
                                liquidColor: amber,
                                holdScale: 1.035,
                                cancelOnHorizontalDrag: false,
                                haptic: TactileHaptic.selection,
                                onTap: () =>
                                    _deckService.sendKeyboardCombo(const ['ALT', 'TAB']),
                                onLongPressStart: (details) =>
                                    _startMonitorAltTab(details.globalPosition.dx),
                                onLongPressMoveUpdate: (details) =>
                                    _updateMonitorAltTab(details.globalPosition.dx),
                                onLongPressEnd: (_) => _endMonitorAltTab(),
                                onLongPressCancel: _endMonitorAltTab,
                                child: AnimatedContainer(
                                  duration: const Duration(milliseconds: 150),
                                  curve: _emilEaseOut,
                                  height: 34,
                                  padding: const EdgeInsets.symmetric(horizontal: 8),
                                  decoration: BoxDecoration(
                                    color: _altTabHoldActive
                                        ? Color.alphaBlend(
                                            amber.withValues(alpha: 0.14),
                                            _kMatteSurface,
                                          )
                                        : _kMatteElevated,
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                      color: _altTabHoldActive
                                          ? amber
                                          : amber.withValues(alpha: 0.44),
                                      width: _altTabHoldActive ? 1.25 : 1.0,
                                    ),
                                  ),
                                  alignment: Alignment.center,
                                  child: Text(
                                    _altTabHoldActive ? 'Slide Left/Right' : 'Hold Alt+Tab',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: _altTabHoldActive ? amber : _kMatteText,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),

                        const SizedBox(height: 6),

                        // Subtle optional Auto-Hide Cursor & Gaming Companion Quick Controls
                        AnimatedBuilder(
                          animation: AutoHideTabController.instance,
                          builder: (_, __) {
                            final prefs = AutoHideTabController.instance;
                            final autoHideOn = prefs.autoHideCursor;
                            final gpLabel = switch (prefs.gamepadMode) {
                              'wasd' => 'WASD+Mouse',
                              'off' => 'Off',
                              _ => 'Auto XInput',
                            };
                            final gpOn = prefs.gamepadMode != 'off';
                            final gyroLabel = switch (prefs.gyroAimMode) {
                              'hold_lt' => 'Hold LT',
                              'always' => 'Always',
                              _ => 'Off',
                            };
                            final gyroOn = prefs.gyroAimMode != 'off';
                            final rumbleOn = prefs.rumbleEnabled;
                            final hudOn = prefs.showMiniLiveHud;
                            final vpadOn = prefs.virtualGamepadEnabled;

                            return Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                TactilePress(
                                  pressedScale: 0.97,
                                  haptic: TactileHaptic.selection,
                                  onTap: () => _toggleAutoHideCursor(!autoHideOn),
                                  child: AnimatedContainer(
                                    key: const ValueKey('quick_controls_auto_hide_cursor_toggle'),
                                    duration: const Duration(milliseconds: 150),
                                    curve: _emilEaseOut,
                                    height: 28,
                                    padding: const EdgeInsets.symmetric(horizontal: 9),
                                    decoration: BoxDecoration(
                                      color: autoHideOn
                                          ? Color.alphaBlend(
                                              amber.withValues(alpha: 0.11),
                                              _kMatteSurface,
                                            )
                                          : _kMatteField,
                                      borderRadius: BorderRadius.circular(9),
                                      border: Border.all(
                                        color: autoHideOn
                                            ? amber.withValues(alpha: 0.55)
                                            : _kMatteHairlineMed,
                                        width: 1,
                                      ),
                                    ),
                                    child: Row(
                                      children: [
                                        Icon(
                                          Icons.near_me_outlined,
                                          size: 13,
                                          color: autoHideOn ? amber : _kMatteMuted,
                                        ),
                                        const SizedBox(width: 6),
                                        const Expanded(
                                          child: Text(
                                            'Auto-Hide Cursor',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: _kMatteText,
                                              fontSize: 11,
                                              fontWeight: FontWeight.w500,
                                            ),
                                          ),
                                        ),
                                        Text(
                                          autoHideOn ? 'On' : 'Off',
                                          style: TextStyle(
                                            color: autoHideOn ? amber : _kMatteMuted,
                                            fontSize: 10.5,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 5),
                                TactilePress(
                                  pressedScale: 0.97,
                                  haptic: TactileHaptic.selection,
                                  onTap: _cycleGamepadMode,
                                  child: AnimatedContainer(
                                    key: const ValueKey('quick_controls_gamepad_mode_toggle'),
                                    duration: const Duration(milliseconds: 150),
                                    curve: _emilEaseOut,
                                    height: 28,
                                    padding: const EdgeInsets.symmetric(horizontal: 9),
                                    decoration: BoxDecoration(
                                      color: gpOn
                                          ? Color.alphaBlend(
                                              amber.withValues(alpha: 0.11),
                                              _kMatteSurface,
                                            )
                                          : _kMatteField,
                                      borderRadius: BorderRadius.circular(9),
                                      border: Border.all(
                                        color: gpOn
                                            ? amber.withValues(alpha: 0.55)
                                            : _kMatteHairlineMed,
                                        width: 1,
                                      ),
                                    ),
                                    child: Row(
                                      children: [
                                        Icon(
                                          Icons.sports_esports_rounded,
                                          size: 13,
                                          color: gpOn ? amber : _kMatteMuted,
                                        ),
                                        const SizedBox(width: 6),
                                        const Expanded(
                                          child: Text(
                                            'Gamepad',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: _kMatteText,
                                              fontSize: 11,
                                              fontWeight: FontWeight.w500,
                                            ),
                                          ),
                                        ),
                                        Text(
                                          gpLabel,
                                          style: TextStyle(
                                            color: gpOn ? amber : _kMatteMuted,
                                            fontSize: 10.5,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 5),
                                Row(
                                  children: [
                                    Expanded(
                                      child: TactilePress(
                                        pressedScale: 0.97,
                                        haptic: TactileHaptic.selection,
                                        onTap: _toggleVirtualGamepad,
                                        child: AnimatedContainer(
                                          key: const ValueKey('quick_controls_virtual_gamepad_toggle'),
                                          duration: const Duration(milliseconds: 150),
                                          curve: _emilEaseOut,
                                          height: 28,
                                          padding: const EdgeInsets.symmetric(horizontal: 9),
                                          decoration: BoxDecoration(
                                            color: vpadOn
                                                ? Color.alphaBlend(
                                                    amber.withValues(alpha: 0.11),
                                                    _kMatteSurface,
                                                  )
                                                : _kMatteField,
                                            borderRadius: BorderRadius.circular(9),
                                            border: Border.all(
                                              color: vpadOn
                                                  ? amber.withValues(alpha: 0.55)
                                                  : _kMatteHairlineMed,
                                              width: 1,
                                            ),
                                          ),
                                          child: Row(
                                            children: [
                                              Icon(
                                                Icons.gamepad_rounded,
                                                size: 13,
                                                color: vpadOn ? amber : _kMatteMuted,
                                              ),
                                              const SizedBox(width: 6),
                                              const Expanded(
                                                child: Text(
                                                  'Virtual Stick',
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    color: _kMatteText,
                                                    fontSize: 11,
                                                    fontWeight: FontWeight.w500,
                                                  ),
                                                ),
                                              ),
                                              Text(
                                                vpadOn ? 'On' : 'Off',
                                                style: TextStyle(
                                                  color: vpadOn ? amber : _kMatteMuted,
                                                  fontSize: 10.5,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                    if (vpadOn) ...[
                                      const SizedBox(width: 6),
                                      TactilePress(
                                        pressedScale: 0.96,
                                        haptic: TactileHaptic.selection,
                                        onTap: _cycleVirtualGamepadPreset,
                                        child: Container(
                                          key: const ValueKey('quick_controls_virtual_gamepad_preset'),
                                          height: 28,
                                          padding: const EdgeInsets.symmetric(horizontal: 8),
                                          alignment: Alignment.center,
                                          decoration: BoxDecoration(
                                            color: _kMatteElevated,
                                            borderRadius: BorderRadius.circular(9),
                                            border: Border.all(
                                              color: amber.withValues(alpha: 0.45),
                                              width: 1,
                                            ),
                                          ),
                                          child: Text(
                                            VirtualGamepadLayoutController.instance.isLoaded
                                                ? VirtualGamepadLayoutController.instance.activePreset.name
                                                : 'Default',
                                            style: const TextStyle(
                                              color: amber,
                                              fontSize: 10.5,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                                const SizedBox(height: 5),
                                TactilePress(
                                  pressedScale: 0.97,
                                  haptic: TactileHaptic.selection,
                                  onTap: _cycleGyroAimMode,
                                  child: AnimatedContainer(
                                    key: const ValueKey('quick_controls_gyro_mode_toggle'),
                                    duration: const Duration(milliseconds: 150),
                                    curve: _emilEaseOut,
                                    height: 28,
                                    padding: const EdgeInsets.symmetric(horizontal: 9),
                                    decoration: BoxDecoration(
                                      color: gyroOn
                                          ? Color.alphaBlend(
                                              amber.withValues(alpha: 0.11),
                                              _kMatteSurface,
                                            )
                                          : _kMatteField,
                                      borderRadius: BorderRadius.circular(9),
                                      border: Border.all(
                                        color: gyroOn
                                            ? amber.withValues(alpha: 0.55)
                                            : _kMatteHairlineMed,
                                        width: 1,
                                      ),
                                    ),
                                    child: Row(
                                      children: [
                                        Icon(
                                          Icons.screen_rotation_alt_rounded,
                                          size: 13,
                                          color: gyroOn ? amber : _kMatteMuted,
                                        ),
                                        const SizedBox(width: 6),
                                        const Expanded(
                                          child: Text(
                                            'Gyro Aim',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: _kMatteText,
                                              fontSize: 11,
                                              fontWeight: FontWeight.w500,
                                            ),
                                          ),
                                        ),
                                        Text(
                                          gyroLabel,
                                          style: TextStyle(
                                            color: gyroOn ? amber : _kMatteMuted,
                                            fontSize: 10.5,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 5),
                                Row(
                                  children: [
                                    Expanded(
                                      child: TactilePress(
                                        pressedScale: 0.96,
                                        haptic: TactileHaptic.selection,
                                        onTap: _toggleRumbleEnabled,
                                        child: AnimatedContainer(
                                          key: const ValueKey('quick_controls_rumble_toggle'),
                                          duration: const Duration(milliseconds: 150),
                                          curve: _emilEaseOut,
                                          height: 28,
                                          padding: const EdgeInsets.symmetric(horizontal: 8),
                                          decoration: BoxDecoration(
                                            color: rumbleOn
                                                ? Color.alphaBlend(
                                                    amber.withValues(alpha: 0.11),
                                                    _kMatteSurface,
                                                  )
                                                : _kMatteField,
                                            borderRadius: BorderRadius.circular(9),
                                            border: Border.all(
                                              color: rumbleOn
                                                  ? amber.withValues(alpha: 0.55)
                                                  : _kMatteHairlineMed,
                                              width: 1,
                                            ),
                                          ),
                                          child: Row(
                                            children: [
                                              Icon(
                                                Icons.vibration_rounded,
                                                size: 13,
                                                color: rumbleOn ? amber : _kMatteMuted,
                                              ),
                                              const SizedBox(width: 5),
                                              const Expanded(
                                                child: Text(
                                                  'Rumble',
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    color: _kMatteText,
                                                    fontSize: 10.5,
                                                    fontWeight: FontWeight.w500,
                                                  ),
                                                ),
                                              ),
                                              Text(
                                                rumbleOn ? 'On' : 'Off',
                                                style: TextStyle(
                                                  color: rumbleOn ? amber : _kMatteMuted,
                                                  fontSize: 10,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Expanded(
                                      child: TactilePress(
                                        pressedScale: 0.96,
                                        haptic: TactileHaptic.selection,
                                        onTap: _toggleMiniLiveHud,
                                        child: AnimatedContainer(
                                          key: const ValueKey('quick_controls_mini_hud_toggle'),
                                          duration: const Duration(milliseconds: 150),
                                          curve: _emilEaseOut,
                                          height: 28,
                                          padding: const EdgeInsets.symmetric(horizontal: 8),
                                          decoration: BoxDecoration(
                                            color: hudOn
                                                ? Color.alphaBlend(
                                                    amber.withValues(alpha: 0.11),
                                                    _kMatteSurface,
                                                  )
                                                : _kMatteField,
                                            borderRadius: BorderRadius.circular(9),
                                            border: Border.all(
                                              color: hudOn
                                                  ? amber.withValues(alpha: 0.55)
                                                  : _kMatteHairlineMed,
                                              width: 1,
                                            ),
                                          ),
                                          child: Row(
                                            children: [
                                              Icon(
                                                Icons.monitor_heart_outlined,
                                                size: 13,
                                                color: hudOn ? amber : _kMatteMuted,
                                              ),
                                              const SizedBox(width: 5),
                                              const Expanded(
                                                child: Text(
                                                  'HUD',
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    color: _kMatteText,
                                                    fontSize: 10.5,
                                                    fontWeight: FontWeight.w500,
                                                  ),
                                                ),
                                              ),
                                              Text(
                                                hudOn ? 'On' : 'Off',
                                                style: TextStyle(
                                                  color: hudOn ? amber : _kMatteMuted,
                                                  fontSize: 10,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            );
                          },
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
    );
  }

  Widget _buildMiniMediaIcon({
    required String tooltip,
    required IconData icon,
    bool highlighted = false,
    required VoidCallback onTap,
  }) {
    return Tooltip(
      message: tooltip,
      child: TactilePress(
        pressedScale: 0.92,
        onTap: onTap,
        child: Container(
          width: 26,
          height: 28,
          decoration: BoxDecoration(
            color: highlighted ? _kMatteElevated : Colors.transparent,
            borderRadius: BorderRadius.circular(7),
          ),
          child: Center(
            child: Icon(
              icon,
              size: 16,
              color: highlighted ? _kMatteText : _kMatteMuted,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildQuickTogglePill({
    required IconData icon,
    required String label,
    required bool active,
    required bool busy,
    required Color activeColor,
    required String tooltip,
    required VoidCallback? onTap,
    VoidCallback? onLongPress,
    bool offDanger = false,
  }) {
    final bool enabled = onTap != null;
    final bool showTerracottaOff = offDanger && !active && !busy;
    final Color fg = active
        ? activeColor
        : (showTerracottaOff
            ? _kMatteRed
            : (enabled ? _kMatteText : _kMatteMuted));
    final Color bg = active
        ? Color.alphaBlend(activeColor.withValues(alpha: 0.11), _kMatteSurface)
        : (showTerracottaOff
            ? Color.alphaBlend(_kMatteRed.withValues(alpha: 0.12), _kMatteSurface)
            : _kMatteElevated);
    final Color border = active
        ? activeColor
        : (showTerracottaOff
            ? _kMatteRed.withValues(alpha: 0.85)
            : GlassDialogTokens.hairline);
    return Tooltip(
      message: tooltip,
      child: TactilePress(
        enabled: enabled,
        pressedScale: 0.96,
        haptic: TactileHaptic.selection,
        onTap: onTap,
        onLongPress: onLongPress,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: _emilEaseOut,
          height: 34,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: border,
              width: (active || showTerracottaOff) ? 1.2 : 1.0,
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (busy)
                SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(strokeWidth: 1.7, color: activeColor),
                )
              else
                Icon(icon, size: 14, color: fg),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: fg,
                    fontSize: 10.5,
                    fontWeight: (active || showTerracottaOff)
                        ? FontWeight.w600
                        : FontWeight.w500,
                    letterSpacing: -0.1,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildExpandablePerAppMixer(Color accent, Color mutedRed) {
    final Color pcMicColor = _pcMicMuted ? mutedRed : accent;
    final Color pcMicBg = Color.alphaBlend(
      pcMicColor.withValues(alpha: _pcMicMuted ? 0.12 : 0.11),
      _kMatteSurface,
    );
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: _kMatteCanvas,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: _kMatteHairline, width: 1),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Per-App Mixer',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: _kMatteMuted,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (_loadingAudioSessions)
                SizedBox(
                  width: 11,
                  height: 11,
                  child: CircularProgressIndicator(strokeWidth: 1.6, color: accent),
                )
              else ...[
                Tooltip(
                  message: _pcMicMuted ? 'Unmute Mic PC' : 'Mute Mic PC',
                  child: TactilePress(
                    pressedScale: 0.94,
                    haptic: TactileHaptic.selection,
                    onTap: _toggleSideMicMute,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 160),
                      curve: _emilEaseOut,
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                      decoration: BoxDecoration(
                        color: pcMicBg,
                        borderRadius: BorderRadius.circular(7),
                        border: Border.all(
                          color: _pcMicMuted
                              ? mutedRed.withValues(alpha: 0.85)
                              : accent,
                          width: 1.0,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _pcMicMuted ? Icons.mic_off_rounded : Icons.mic_rounded,
                            size: 12,
                            color: pcMicColor,
                          ),
                          const SizedBox(width: 3),
                          Text(
                            _pcMicMuted ? 'Mic Off' : 'Mic On',
                            style: TextStyle(
                              fontSize: 9.5,
                              fontWeight: FontWeight.w600,
                              color: pcMicColor,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Tooltip(
                  message: 'Reload audio sessions',
                  child: TactilePress(
                    pressedScale: 0.92,
                    onTap: () => _loadAudioQuickState(showLoading: true),
                    child: const Padding(
                      padding: EdgeInsets.all(2),
                      child: Icon(Icons.refresh_rounded, size: 13, color: _kMatteMuted),
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 6),
          if (_audioSessions.isEmpty)
            Text(
              _loadingAudioSessions ? 'Loading audio sessions...' : 'No active apps.',
              style: const TextStyle(color: _kMatteMuted, fontSize: 10.5),
            )
          else
            for (final session in _audioSessions)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        TactilePress(
                          pressedScale: 0.92,
                          haptic: TactileHaptic.selection,
                          onTap: () => _toggleAppMute(session),
                          child: Container(
                            width: 22,
                            height: 22,
                            decoration: BoxDecoration(
                              color: Color.alphaBlend(
                                ((session.muted || session.volumePercent == 0)
                                        ? mutedRed
                                        : accent)
                                    .withValues(alpha: 0.12),
                                _kMatteSurface,
                              ),
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(
                                color: (session.muted || session.volumePercent == 0)
                                    ? mutedRed.withValues(alpha: 0.8)
                                    : accent.withValues(alpha: 0.85),
                                width: 0.9,
                              ),
                            ),
                            child: Center(
                              child: Icon(
                                session.muted || session.volumePercent == 0
                                    ? Icons.volume_off_rounded
                                    : Icons.volume_up_rounded,
                                size: 12,
                                color: session.muted || session.volumePercent == 0
                                    ? mutedRed
                                    : accent,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            session.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: session.muted ? _kMatteMuted : _kMatteText,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          session.muted ? 'Off' : '${session.volumePercent}%',
                          style: TextStyle(
                            color: session.muted ? mutedRed : _kMatteMuted,
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                    SizedBox(
                      height: 22,
                      child: SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 2.8,
                          thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
                          overlayShape: const RoundSliderOverlayShape(overlayRadius: 9),
                          activeTrackColor:
                              session.muted ? const Color(0xFF4A4743) : accent,
                          inactiveTrackColor: _kMatteElevated,
                          thumbColor: session.muted ? _kMatteMuted : accent,
                          overlayColor: accent.withValues(alpha: 0.14),
                        ),
                        child: Slider(
                          value: session.volumePercent.clamp(0, 100).toDouble(),
                          min: 0,
                          max: 100,
                          onChangeStart: (_) => HapticFeedback.selectionClick(),
                          onChanged: (v) => _onAppVolumeChanged(session, v),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final profile = _resolveStreamProfile();

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        // Global Back closes open popovers/keyboard first before prompting to exit Monitor!
        if (_showKeyboard) {
          _closeSoftKeyboard();
          _scheduleToolbarAutoHide();
          return;
        }
        if (_rightUtilityOpen) {
          _endMonitorAltTab();
          setState(() {
            _rightUtilityOpen = false;
            _audioSectionExpanded = false;
          });
          _scheduleToolbarAutoHide();
          return;
        }
        if (_smartActionsOpen) {
          setState(() => _smartActionsOpen = false);
          return;
        }
        if (widget.jarvisController?.isActive == true) {
          widget.jarvisController?.cancel();
          return;
        }
        _confirmExitSecondScreen();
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
                        Positioned.fill(
                          child: IgnorePointer(
                            child: ValueListenableBuilder<Offset?>(
                              valueListenable: _holdRingNotifier,
                              builder: (_, ringPos, __) {
                                if (ringPos == null) return const SizedBox.shrink();
                                return Stack(
                                  children: [
                                    Positioned(
                                      left: ringPos.dx - 22,
                                      top: ringPos.dy - 22,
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
                                  ],
                                );
                              },
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),

          // Floating Controls Layer — strictly constrained INSIDE the rendered video display area
          // (plus Fit 1.0x black-bar latency badge & theme-matched scroll handle, always punch-hole safe!)
          Positioned.fill(
            child: AnimatedBuilder(
              animation: AutoHideTabController.instance,
              builder: (ctx, _) => LayoutBuilder(
                builder: (ctx, constraints) {
                  final tabPrefs = AutoHideTabController.instance;
                  final double miniStripW = tabPrefs.width;
                  final double miniStripH = tabPrefs.height;
                  final double miniStripOpacity = tabPrefs.opacity;
                  final double exitSize = tabPrefs.exitBtnSize;
                  final double exitOpacity = tabPrefs.exitBtnOpacity;
                  final MonitorIconStyle exitStyle = tabPrefs.exitIconStyle;
                  final MonitorIconStyle toolbarStyle = tabPrefs.toolbarIconStyle;

                  final boxSize = Size(constraints.maxWidth, constraints.maxHeight);
                  final pad = DisplayTouchMapper.effectiveSafePadding(MediaQuery.of(ctx));
                  final safeVideo = _computeSafeVideoBounds(boxSize, pad);
                  // Exit '×' bounds: top-right black bar clear of curved corner (22px top)
                  final exitBounds = Rect.fromLTRB(
                    12.0,
                    22.0,
                    (boxSize.width - 12.0).clamp(72.0, boxSize.width),
                    (boxSize.height - 26.0).clamp(72.0, boxSize.height),
                  );
                  // Bottom-left latency pill bounds: ignore horizontal punch-hole inset,
                  // nudged UP (bottom: 28px) so it NEVER clips on Xiaomi 15T's curved corner!
                  final latencyBounds = Rect.fromLTRB(
                    12.0,
                    12.0,
                    (boxSize.width - 12.0).clamp(72.0, boxSize.width),
                    (boxSize.height - 28.0).clamp(72.0, boxSize.height),
                  );

                  if (_lastSafeVideoBounds != safeVideo ||
                      _lastMediaPadding != pad ||
                      _lastMediaSize != boxSize) {
                    final oldBounds = _lastSafeVideoBounds;
                    _lastSafeVideoBounds = safeVideo;
                    _lastMediaPadding = pad;
                    _lastMediaSize = boxSize;
                    if (_toolbarPosInitialized) {
                      final bMinX = safeVideo.left;
                      final bMaxX = (safeVideo.right - miniStripW).clamp(bMinX, boxSize.width);
                      final bMinY = safeVideo.top;
                      final bMaxY = (safeVideo.bottom - miniStripH).clamp(bMinY, boxSize.height);
                      if (!_showOverlay && oldBounds != Rect.zero) {
                        final wasLeft = (_toolbarPos.dx - oldBounds.left) < (oldBounds.right - _toolbarPos.dx);
                        _toolbarPos = Offset(wasLeft ? bMinX : bMaxX, _toolbarPos.dy.clamp(bMinY, bMaxY));
                      } else {
                        _toolbarPos = Offset(
                          _toolbarPos.dx.clamp(bMinX, bMaxX),
                          _toolbarPos.dy.clamp(bMinY, bMaxY),
                        );
                      }
                    }
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted) {
                        _pushVideoBoundsToNara(safeVideo);
                      }
                    });
                  }

                  const bubbleSize = 44.0;
                  final savedToolbarNorm = tabPrefs.customToolbarNormPos;
                  if (!_toolbarPosInitialized ||
                      (_lastAppliedToolbarNormPos - savedToolbarNorm).distance > 0.001) {
                    _toolbarPosInitialized = true;
                    _lastAppliedToolbarNormPos = savedToolbarNorm;
                    final initAvailW = (safeVideo.width - 260.0).clamp(0.0, safeVideo.width);
                    final initAvailH = (safeVideo.height - 44.0).clamp(0.0, safeVideo.height);
                    _toolbarPos = Offset(
                      safeVideo.left + savedToolbarNorm.dx * initAvailW,
                      safeVideo.top + savedToolbarNorm.dy * initAvailH,
                    );
                  }

                  final minX = safeVideo.left;
                  final maxX = (safeVideo.right - (_draggingToolbar ? bubbleSize : miniStripW))
                      .clamp(minX, boxSize.width);
                  final minY = safeVideo.top;
                  final maxY = (safeVideo.bottom - (_draggingToolbar ? bubbleSize : miniStripH))
                      .clamp(minY, boxSize.height);

                  final clampedX = _toolbarPos.dx.clamp(minX, maxX);
                  final clampedY = _toolbarPos.dy.clamp(minY, maxY);

                  final bool showFullBar = _showOverlay && !_draggingToolbar;
                  final bool collapsedLeftEdge = (clampedX - minX) <= (maxX - clampedX);
                  final double maxBarLeft = (safeVideo.right - 220.0)
                      .clamp(safeVideo.left + 4.0, safeVideo.right);
                  final double barLeft = showFullBar
                      ? clampedX.clamp(safeVideo.left + 4.0, maxBarLeft)
                      : (_draggingToolbar
                          ? clampedX
                          : (collapsedLeftEdge
                              ? safeVideo.left
                              : (safeVideo.right - miniStripW).clamp(safeVideo.left, boxSize.width)));
                  final double barTop = showFullBar
                      ? clampedY.clamp(
                          safeVideo.top + 4.0,
                          (safeVideo.bottom - 44.0).clamp(safeVideo.top + 4.0, boxSize.height),
                        )
                      : clampedY;
                  final double expandedBarMaxW = (safeVideo.right - barLeft - 4.0)
                      .clamp(120.0, safeVideo.width);

                  // Compute raw 16:9 video rect & auto-flip non-notch black bar dock (landscapeLeft <-> landscapeRight)
                  final rawVideoRect = DisplayTouchMapper.computeRenderRect(
                    boxSize: boxSize,
                    sourceSize: _sourceSize,
                    fitMode: _fitMode,
                  );
                  // When punch-hole/notch is on the RIGHT (landscapeRight), flip dock + drawers to the LEFT
                  // non-notch black bar and move the latency badge to the opposite (RIGHT) black bar!
                  final bool dockOnLeft = pad.right > pad.left + 2.0;
                  final double rScale = tabPrefs.rightBarScale;
                  final double rightGroupW = (32.0 * rScale).clamp(24.0, 44.0);
                  final double rightGroupH = (164.0 * rScale).clamp(124.0, 220.0);
                  final double leftBlackBarW = rawVideoRect.left.clamp(0.0, boxSize.width);
                  final double rightBlackBarW = (boxSize.width - rawVideoRect.right).clamp(0.0, boxSize.width);
                  final double dockBarW = dockOnLeft ? leftBlackBarW : rightBlackBarW;
                  final double oppBarW = dockOnLeft ? rightBlackBarW : leftBlackBarW;
                  final double rightControlsLeft = dockOnLeft
                      ? (dockBarW >= rightGroupW
                          ? (dockBarW - rightGroupW) / 2.0
                          : 6.0)
                      : (dockBarW >= rightGroupW
                          ? rawVideoRect.right + (dockBarW - rightGroupW) / 2.0
                          : (boxSize.width - rightGroupW - 6.0).clamp(0.0, boxSize.width));
                  final double rightControlsTop =
                      (tabPrefs.rightBarNormY * boxSize.height - rightGroupH / 2.0).clamp(
                    exitSize + 26.0,
                    math.max(exitSize + 26.0, boxSize.height - rightGroupH - 18.0),
                  );

                  // Custom drag-mapped Exit '×' position (auto-flips with non-notch black bar when at default)
                  final exitAvailW = (exitBounds.width - exitSize).clamp(0.0, exitBounds.width);
                  final exitAvailH = (exitBounds.height - exitSize).clamp(0.0, exitBounds.height);
                  final bool exitAtDefault =
                      (tabPrefs.customExitNormPos - AutoHideTabController.defaultExitNormPos)
                              .distance <
                          0.005;
                  final double exitLeft = (exitAtDefault && dockBarW >= exitSize + 4.0)
                      ? (dockOnLeft
                          ? (dockBarW - exitSize) / 2.0
                          : rawVideoRect.right + (dockBarW - exitSize) / 2.0)
                      : (exitAtDefault && dockOnLeft
                          ? 12.0
                          : exitBounds.left + tabPrefs.customExitNormPos.dx * exitAvailW);
                  final double exitTop =
                      exitBounds.top + tabPrefs.customExitNormPos.dy * exitAvailH;

                  // Unified RTSS & Ping Overlay width: fits strictly inside the opposite black bar
                  // and keeps BOTH cards 100% width-matched.
                  final double latScale = tabPrefs.latencyScale;
                  final double maxBarFitW = oppBarW > 12.0 ? (oppBarW - 6.0) : 78.0;
                  final double unifiedHudCardW = (oppBarW >= 118.0 ? 104.0 : maxBarFitW)
                      .clamp(62.0, 112.0);
                  final double estBadgeW = (unifiedHudCardW * latScale)
                      .clamp(56.0, math.max(56.0, maxBarFitW));
                  final double estBadgeH =
                      ((tabPrefs.showVideoLatency ? 34.0 : 22.0) * latScale)
                          .clamp(18.0, 44.0);
                  final latAvailW = (latencyBounds.width - estBadgeW).clamp(0.0, latencyBounds.width);
                  final latAvailH = (latencyBounds.height - estBadgeH).clamp(0.0, latencyBounds.height);
                  final bool latAtDefault =
                      (tabPrefs.customLatencyNormPos - AutoHideTabController.defaultLatencyNormPos)
                              .distance <
                          0.005;
                  final double latLeft = latAtDefault
                      ? (dockOnLeft
                          ? (oppBarW >= estBadgeW + 4.0
                              ? rawVideoRect.right + (oppBarW - estBadgeW) / 2.0
                              : (boxSize.width - estBadgeW - 4.0).clamp(4.0, boxSize.width))
                          : (oppBarW >= estBadgeW + 4.0
                              ? (oppBarW - estBadgeW) / 2.0
                              : 4.0))
                      : latencyBounds.left + tabPrefs.customLatencyNormPos.dx * latAvailW;
                  final double latTop =
                      latencyBounds.top + tabPrefs.customLatencyNormPos.dy * latAvailH;

                  return Stack(
                    children: [
                      // Static Exit '×' button in top-right black bar (outside 16:9 display)
                      Positioned(
                        left: exitLeft,
                        top: exitTop,
                        child: ValueListenableBuilder<({double scale, Offset pan})>(
                          valueListenable: _viewportZoomNotifier,
                          builder: (_, viewport, __) {
                            final showExit = !_showKeyboard && !_pausedForGame;
                            return IgnorePointer(
                              ignoring: !showExit,
                              child: AnimatedOpacity(
                                duration: const Duration(milliseconds: 180),
                                opacity: showExit ? exitOpacity : 0.0,
                                child: Tooltip(
                                  message: 'Exit to Deck',
                                  child: Material(
                                    color: Colors.transparent,
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(
                                        exitStyle == MonitorIconStyle.solidPill
                                            ? exitSize / 2
                                            : (exitSize * 0.32).clamp(8.0, 14.0),
                                      ),
                                      onTap: () {
                                        HapticFeedback.selectionClick();
                                        _confirmExitSecondScreen();
                                      },
                                      child: Container(
                                        width: exitSize,
                                        height: exitSize,
                                        decoration: _exitDecorationFor(exitStyle, exitSize),
                                        child: Icon(
                                          Icons.close_rounded,
                                          size: (exitSize * 0.52).clamp(15.0, 26.0),
                                          color: exitStyle == MonitorIconStyle.plain
                                              ? _kMatteText.withValues(alpha: 0.92)
                                              : _kMatteText,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      ),

                      // RTSS Editorial Mini Card & Ping Overlay (Bottom-Left):
                      // Exact width match, Double-Bezel Warm Charcoal Matte surface, zero neon green.
                      // Isolated via ValueNotifiers + RepaintBoundary so 1-2Hz updates NEVER rebuild Scaffold!
                      if (tabPrefs.showLatencyBadge || tabPrefs.showMiniLiveHud)
                        Positioned(
                          key: const ValueKey('monitor_latency_badge'),
                          left: latLeft,
                          bottom: (boxSize.height - (latTop + estBadgeH))
                              .clamp(8.0, math.max(8.0, boxSize.height - 20.0)),
                          child: RepaintBoundary(
                            child: AnimatedBuilder(
                              animation: Listenable.merge([
                                _viewportZoomNotifier,
                                _miniHudNotifier,
                                _latencyStatsNotifier,
                              ]),
                              builder: (_, __) {
                                final viewport = _viewportZoomNotifier.value;
                                final latStats = _latencyStatsNotifier.value;
                                final hudState = _miniHudNotifier.value;
                                final Color latDotColor = latStats.pingMs != null
                                    ? StatusBadge.latencyColorFor(latStats.pingMs!)
                                    : _kMatteSage;
                                final showBadge = _fitMode == DisplayFitMode.fit &&
                                    viewport.scale <= 1.05 &&
                                    !_showKeyboard &&
                                    !_pausedForGame;
                                final String pingValText = latStats.pingMs != null
                                    ? '${latStats.pingMs}ms'
                                    : latStats.compactModeLabel;
                                final String? videoValText =
                                    (tabPrefs.showVideoLatency && latStats.decodeMs != null)
                                        ? '${latStats.decodeMs!.toStringAsFixed(0)}ms'
                                        : null;
                                final Color vidValColor = latStats.decodeMs == null
                                    ? _kMatteMuted
                                    : (latStats.decodeMs! > 33.0
                                        ? _kMatteRed
                                        : (latStats.decodeMs! > 16.0
                                            ? _kMatteAmber
                                            : _kMatteText));

                                final snap = hudState.snapshot;
                                final String cpuTempText = snap?.cpuTempC != null
                                    ? '${snap!.cpuTempC!.round()}°'
                                    : '--';
                                final String cpuLoadText = snap != null
                                    ? '${snap.cpuLoadPercent.round()}%'
                                    : '--';
                                final String gpuTempText =
                                    (snap != null && snap.gpuPolled && snap.gpuTempC != null)
                                        ? '${snap.gpuTempC!.round()}°'
                                        : '--';
                                final String vramText =
                                    (snap != null && snap.gpuPolled && snap.vramUsedMb != null)
                                        ? '${(snap.vramUsedMb! / 1024.0).toStringAsFixed(1)}G'
                                        : '--';
                                final String fpsNumText = hudState.fps != null
                                    ? '${hudState.fps!.round()}'
                                    : '--';

                                Widget wrapDoubleBezelHud({
                                  Key? key,
                                  required EdgeInsets padding,
                                  required Widget child,
                                }) {
                                  return Container(
                                    key: key,
                                    width: unifiedHudCardW,
                                    padding: const EdgeInsets.all(1.8),
                                    decoration: BoxDecoration(
                                      color: _kMatteBezelWell,
                                      borderRadius: BorderRadius.circular(9.0),
                                      border: Border.all(
                                        color: _kMatteHairline,
                                        width: 0.75,
                                      ),
                                      boxShadow: [
                                        BoxShadow(
                                          color: Colors.black.withValues(alpha: 0.34),
                                          blurRadius: 8,
                                          offset: const Offset(0, 3),
                                        ),
                                      ],
                                    ),
                                    child: Container(
                                      padding: padding,
                                      decoration: BoxDecoration(
                                        gradient: const LinearGradient(
                                          begin: Alignment.topCenter,
                                          end: Alignment.bottomCenter,
                                          colors: [
                                            _kMatteSurfaceTop,
                                            _kMatteSurface,
                                            _kMatteSurfaceBot,
                                          ],
                                          stops: [0.0, 0.48, 1.0],
                                        ),
                                        borderRadius: BorderRadius.circular(7.2),
                                        border: Border.all(
                                          color: _kMatteCatchLight,
                                          width: 0.75,
                                        ),
                                      ),
                                      child: child,
                                    ),
                                  );
                                }

                                Widget rtssRow(
                                  String label,
                                  String value, {
                                  Color valueColor = _kMatteText,
                                  double valueSize = 7.8,
                                  FontWeight valueWeight = FontWeight.w600,
                                }) {
                                  return Row(
                                    children: [
                                      Text(
                                        label,
                                        style: const TextStyle(
                                          color: _kMatteMuted,
                                          fontSize: 7.2,
                                          fontWeight: FontWeight.w600,
                                          letterSpacing: 0.1,
                                        ),
                                      ),
                                      const SizedBox(width: 4),
                                      Expanded(
                                        child: FittedBox(
                                          fit: BoxFit.scaleDown,
                                          alignment: Alignment.centerRight,
                                          child: Text(
                                            value,
                                            maxLines: 1,
                                            style: TextStyle(
                                              color: valueColor,
                                              fontSize: valueSize,
                                              fontWeight: valueWeight,
                                              fontFeatures: const [
                                                FontFeature.tabularFigures(),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  );
                                }

                                return IgnorePointer(
                                  ignoring: !showBadge,
                                  child: AnimatedOpacity(
                                    duration: const Duration(milliseconds: 200),
                                    opacity: showBadge ? tabPrefs.latencyOpacity : 0.0,
                                    child: Transform.scale(
                                      scale: latScale,
                                      alignment: dockOnLeft
                                          ? Alignment.bottomRight
                                          : Alignment.bottomLeft,
                                      child: Column(
                                        mainAxisSize: MainAxisSize.min,
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          if (tabPrefs.showMiniLiveHud) ...[
                                            wrapDoubleBezelHud(
                                              key: const ValueKey('monitor_mini_live_hud'),
                                              padding: const EdgeInsets.symmetric(
                                                horizontal: 6.0,
                                                vertical: 4.5,
                                              ),
                                              child: Column(
                                                mainAxisSize: MainAxisSize.min,
                                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                                children: [
                                                  rtssRow('CPU', '$cpuTempText $cpuLoadText'),
                                                  const SizedBox(height: 2.0),
                                                  rtssRow('GPU', '$gpuTempText $vramText'),
                                                  const Padding(
                                                    padding: EdgeInsets.symmetric(vertical: 3.0),
                                                    child: Divider(
                                                      height: 1,
                                                      thickness: 0.75,
                                                      color: _kMatteHairlineMed,
                                                    ),
                                                  ),
                                                  rtssRow(
                                                    'FPS',
                                                    fpsNumText,
                                                    valueColor: _kMatteAmber,
                                                    valueSize: 9.2,
                                                    valueWeight: FontWeight.w700,
                                                  ),
                                                ],
                                              ),
                                            ),
                                            if (tabPrefs.showLatencyBadge)
                                              const SizedBox(height: 4),
                                          ],
                                          if (tabPrefs.showLatencyBadge)
                                            wrapDoubleBezelHud(
                                              key: const ValueKey('monitor_ping_card'),
                                              padding: const EdgeInsets.symmetric(
                                                horizontal: 6.0,
                                                vertical: 4.0,
                                              ),
                                              child: Column(
                                                mainAxisSize: MainAxisSize.min,
                                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                                children: [
                                                  Row(
                                                    children: [
                                                      Container(
                                                        width: 5.0,
                                                        height: 5.0,
                                                        decoration: BoxDecoration(
                                                          color: latDotColor,
                                                          shape: BoxShape.circle,
                                                        ),
                                                      ),
                                                      const SizedBox(width: 4),
                                                      Text(
                                                        latStats.pingMs != null ? 'Ping' : 'Net',
                                                        style: const TextStyle(
                                                          color: _kMatteMuted,
                                                          fontSize: 7.4,
                                                          fontWeight: FontWeight.w600,
                                                        ),
                                                      ),
                                                      const SizedBox(width: 4),
                                                      Expanded(
                                                        child: FittedBox(
                                                          fit: BoxFit.scaleDown,
                                                          alignment: Alignment.centerRight,
                                                          child: Text(
                                                            pingValText,
                                                            maxLines: 1,
                                                            style: const TextStyle(
                                                              color: _kMatteText,
                                                              fontSize: 8.0,
                                                              fontWeight: FontWeight.w700,
                                                              fontFeatures: [
                                                                FontFeature.tabularFigures(),
                                                              ],
                                                            ),
                                                          ),
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                  if (videoValText != null) ...[
                                                    const Padding(
                                                      padding: EdgeInsets.symmetric(vertical: 2.5),
                                                      child: Divider(
                                                        height: 1,
                                                        thickness: 0.75,
                                                        color: _kMatteHairline,
                                                      ),
                                                    ),
                                                    rtssRow(
                                                      'Vid',
                                                      videoValText,
                                                      valueColor: vidValColor,
                                                      valueSize: 7.8,
                                                    ),
                                                  ],
                                                ],
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
                          ),
                        ),

                      // Right black bar: centered vertically (+ / 3-dot More handle / -)
                      Positioned(
                        left: rightControlsLeft,
                        top: rightControlsTop,
                        child: ValueListenableBuilder<({double scale, Offset pan})>(
                          valueListenable: _viewportZoomNotifier,
                          builder: (_, viewport, __) {
                            final showHandle = _fitMode == DisplayFitMode.fit &&
                                viewport.scale <= 1.05 &&
                                !_showKeyboard &&
                                !_pausedForGame;
                            return IgnorePointer(
                              ignoring: !showHandle,
                              child: AnimatedOpacity(
                                duration: const Duration(milliseconds: 200),
                                opacity: showHandle ? 1.0 : 0.0,
                                child: _buildRightBlackBarControls(
                                  scale: rScale,
                                  opacity: tabPrefs.rightBarOpacity,
                                  accent: accent,
                                ),
                              ),
                            );
                          },
                        ),
                      ),

                      // On-Screen Virtual Touch Gamepad Overlay (multi-touch independent, isolated RepaintBoundary)
                      if (tabPrefs.virtualGamepadEnabled && !_showKeyboard && !_pausedForGame)
                        Positioned.fill(
                          child: VirtualGamepadOverlay(
                            safeVideoRect: safeVideo,
                            accent: accent,
                            preset: tabPrefs.virtualGamepadPreset,
                            layoutController: VirtualGamepadLayoutController.instance,
                            physicalGamepadConnected: _hasPhysicalGamepad,
                            forceFullDefaultMode: tabPrefs.defaultFullVpadMode,
                            onSendPacket: _sendDisplayBinary,
                          ),
                        ),

                      // Subtle dark translucent corner pill during display switch / reconnect / FPS / Eco↔Turbo
                      // while holding the last valid rendered frame (Anti White-Screen, ZERO Vulkan blur!)
                      if (_transitionMessage != null && _hasRenderedFrame && !_pausedForGame)
                        Positioned(
                          left: safeVideo.left + 8,
                          bottom: (boxSize.height - safeVideo.bottom) + 8,
                          child: IgnorePointer(
                            child: RepaintBoundary(
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 6,
                                ),
                                decoration: BoxDecoration(
                                  color: _matteSurfaceFill,
                                  borderRadius: BorderRadius.circular(999),
                                  border: Border.all(
                                    color: _kMatteHairline,
                                    width: 1,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    SizedBox(
                                      width: 10,
                                      height: 10,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 1.6,
                                        color: accent,
                                      ),
                                    ),
                                    const SizedBox(width: 7),
                                    ConstrainedBox(
                                      constraints: const BoxConstraints(maxWidth: 220),
                                      child: Text(
                                        _transitionMessage!,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          color: _kMatteText,
                                          fontSize: 11,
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

                      // Dismiss scrim ONLY for Quick Controls popover (Smart Actions stays open on display tap!)
                      if (_rightUtilityOpen)
                        Positioned.fill(
                          child: GestureDetector(
                            behavior: HitTestBehavior.translucent,
                            onTap: () {
                              _endMonitorAltTab();
                              setState(() {
                                _rightUtilityOpen = false;
                                _audioSectionExpanded = false;
                              });
                              _scheduleToolbarAutoHide();
                            },
                            child: const SizedBox.expand(),
                          ),
                        ),

                      if (_smartActionsOpen)
                        _buildSmartActionsDrawer(
                          safeVideo,
                          boxSize,
                          accent,
                          dockOnLeft: dockOnLeft,
                        ),

                      if (_rightUtilityOpen)
                        _buildUnifiedRightPopover(
                          safeVideo,
                          boxSize,
                          accent,
                          dockOnLeft: dockOnLeft,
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
                                  _statusMessage ?? 'Auto-paused for gaming.',
                                  style: const TextStyle(color: _kMatteText, fontWeight: FontWeight.w600),
                                ),
                              ],
                            ),
                          ),
                        ),

                      // Compact Monitor Toolbar (flat collapsed edge tab with ZERO glow; crisp dividers)
                      AnimatedPositioned(
                        duration: _draggingToolbar
                            ? Duration.zero
                            : const Duration(milliseconds: 220),
                        curve: const Cubic(0.23, 1.0, 0.32, 1.0),
                        left: barLeft,
                        top: barTop,
                        width: showFullBar
                            ? expandedBarMaxW
                            : (_draggingToolbar ? bubbleSize : miniStripW),
                        child: GestureDetector(
                          onPanStart: (_) {
                            HapticFeedback.lightImpact();
                            _toolbarAutoHideTimer?.cancel();
                            setState(() {
                              _draggingToolbar = true;
                              _rightUtilityOpen = false;
                              _audioSectionExpanded = false;
                            });
                          },
                          onPanUpdate: (details) {
                            setState(() {
                              _toolbarPos = Offset(
                                (_toolbarPos.dx + details.delta.dx).clamp(minX, maxX),
                                (_toolbarPos.dy + details.delta.dy).clamp(minY, maxY),
                              );
                            });
                          },
                          onPanEnd: (_) {
                            HapticFeedback.selectionClick();
                            final snapLeft = (_toolbarPos.dx - minX) < (maxX - _toolbarPos.dx);
                            setState(() {
                              _draggingToolbar = false;
                              if (!_showOverlay) {
                                _toolbarPos = Offset(
                                  snapLeft ? minX : maxX,
                                  _toolbarPos.dy.clamp(minY, maxY),
                                );
                              }
                            });
                            if (_showOverlay) {
                              final availW = (safeVideo.width - 260.0).clamp(1.0, safeVideo.width);
                              final availH = (safeVideo.height - 44.0).clamp(1.0, safeVideo.height);
                              final norm = Offset(
                                ((_toolbarPos.dx - safeVideo.left) / availW).clamp(0.0, 1.0),
                                ((_toolbarPos.dy - safeVideo.top) / availH).clamp(0.0, 1.0),
                              );
                              _lastAppliedToolbarNormPos = norm;
                              tabPrefs.setCustomToolbarNormPos(norm);
                            }
                            _scheduleToolbarAutoHide();
                          },
                          child: AnimatedSwitcher(
                            duration: const Duration(milliseconds: 180),
                            switchInCurve: Curves.easeOutCubic,
                            switchOutCurve: Curves.easeOutCubic,
                            child: _draggingToolbar
                                ? Container(
                                    key: const ValueKey('toolbar_drag_bubble'),
                                    width: bubbleSize,
                                    height: bubbleSize,
                                    padding: const EdgeInsets.all(2.5),
                                    decoration: BoxDecoration(
                                      color: _kMatteBezelWell,
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color: accent.withValues(alpha: 0.45),
                                        width: 0.9,
                                      ),
                                      boxShadow: [
                                        BoxShadow(
                                          color: Colors.black.withValues(alpha: 0.36),
                                          blurRadius: 10,
                                          offset: const Offset(0, 3),
                                        ),
                                      ],
                                    ),
                                    child: Container(
                                      decoration: BoxDecoration(
                                        gradient: const LinearGradient(
                                          begin: Alignment.topCenter,
                                          end: Alignment.bottomCenter,
                                          colors: [
                                            _kMatteSurfaceTop,
                                            _kMatteSurface,
                                            _kMatteSurfaceBot,
                                          ],
                                          stops: [0.0, 0.48, 1.0],
                                        ),
                                        shape: BoxShape.circle,
                                        border: Border.all(
                                          color: accent,
                                          width: 1.15,
                                        ),
                                      ),
                                      child: Icon(Icons.open_with_rounded, size: 18, color: accent),
                                    ),
                                  )
                                : (!showFullBar
                                    ? GestureDetector(
                                        key: const ValueKey('toolbar_mini_strip'),
                                        behavior: HitTestBehavior.opaque,
                                        onTap: () {
                                          HapticFeedback.selectionClick();
                                          _revealToolbar();
                                        },
                                        child: AnimatedOpacity(
                                          duration: const Duration(milliseconds: 180),
                                          opacity: miniStripOpacity,
                                          child: Container(
                                            width: miniStripW,
                                            height: miniStripH,
                                            padding: EdgeInsets.fromLTRB(
                                              collapsedLeftEdge ? 0.0 : 2.0,
                                              2.0,
                                              collapsedLeftEdge ? 2.0 : 0.0,
                                              2.0,
                                            ),
                                            decoration: BoxDecoration(
                                              color: _kMatteBezelWell,
                                              borderRadius: collapsedLeftEdge
                                                  ? BorderRadius.horizontal(
                                                      right: Radius.circular(miniStripW),
                                                    )
                                                  : BorderRadius.horizontal(
                                                      left: Radius.circular(miniStripW),
                                                    ),
                                              border: Border.all(
                                                color: _kMatteHairline,
                                                width: 0.85,
                                              ),
                                              boxShadow: [
                                                BoxShadow(
                                                  color: Colors.black.withValues(alpha: 0.32),
                                                  blurRadius: 8,
                                                  offset: const Offset(0, 2),
                                                ),
                                              ],
                                            ),
                                            child: Container(
                                              decoration: BoxDecoration(
                                                gradient: const LinearGradient(
                                                  begin: Alignment.topCenter,
                                                  end: Alignment.bottomCenter,
                                                  colors: [
                                                    _kMatteSurfaceTop,
                                                    _kMatteSurface,
                                                    _kMatteSurfaceBot,
                                                  ],
                                                  stops: [0.0, 0.48, 1.0],
                                                ),
                                                borderRadius: collapsedLeftEdge
                                                    ? BorderRadius.horizontal(
                                                        right: Radius.circular(
                                                          math.max(4.0, miniStripW - 2.0),
                                                        ),
                                                      )
                                                    : BorderRadius.horizontal(
                                                        left: Radius.circular(
                                                          math.max(4.0, miniStripW - 2.0),
                                                        ),
                                                      ),
                                                border: Border.all(
                                                  color: _kMatteCatchLight,
                                                  width: 0.75,
                                                ),
                                              ),
                                              child: Center(
                                                child: Container(
                                                  width: (miniStripW * 0.24).clamp(2.4, 3.4),
                                                  height: (miniStripH * 0.42).clamp(14.0, 30.0),
                                                  decoration: BoxDecoration(
                                                    color: _kMatteAmber,
                                                    borderRadius: BorderRadius.circular(999),
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      )
                                    : Align(
                                        key: const ValueKey('toolbar_full_bar'),
                                        alignment: Alignment.centerLeft,
                                        child: Opacity(
                                          opacity: tabPrefs.toolbarOpacity,
                                          child: Transform.scale(
                                            scale: tabPrefs.toolbarScale,
                                            alignment: Alignment.topLeft,
                                            child: Container(
                                              padding: const EdgeInsets.all(2.2),
                                              decoration: BoxDecoration(
                                                color: _kMatteBezelWell,
                                                borderRadius: _toolbarBorderRadiusFor(toolbarStyle),
                                                border: Border.all(
                                                  color: _kMatteHairline,
                                                  width: 0.85,
                                                ),
                                                boxShadow: [
                                                  BoxShadow(
                                                    color: Colors.black.withValues(alpha: 0.36),
                                                    blurRadius: 12,
                                                    offset: const Offset(0, 4),
                                                  ),
                                                ],
                                              ),
                                              child: Container(
                                                padding: const EdgeInsets.symmetric(
                                                  horizontal: 6,
                                                  vertical: 4,
                                                ),
                                                decoration: BoxDecoration(
                                                  gradient: const LinearGradient(
                                                    begin: Alignment.topCenter,
                                                    end: Alignment.bottomCenter,
                                                    colors: [
                                                      _kMatteSurfaceTop,
                                                      _kMatteSurface,
                                                      _kMatteSurfaceBot,
                                                    ],
                                                    stops: [0.0, 0.48, 1.0],
                                                  ),
                                                  borderRadius: toolbarStyle == MonitorIconStyle.solidPill
                                                      ? BorderRadius.circular(999)
                                                      : BorderRadius.circular(11.5),
                                                  border: Border.all(
                                                    color: _kMatteCatchLight,
                                                    width: 0.8,
                                                  ),
                                                ),
                                                child: SingleChildScrollView(
                                                  scrollDirection: Axis.horizontal,
                                                  physics: const BouncingScrollPhysics(),
                                                  child: Row(
                                                    mainAxisSize: MainAxisSize.min,
                                                    children: [
                                                      // Left collapse control -> collapses toolbar flush to edge tab
                                                      Tooltip(
                                                        message: 'Collapse Toolbar to Edge',
                                                        child: InkWell(
                                                          borderRadius: BorderRadius.circular(8),
                                                          onTap: () {
                                                            HapticFeedback.selectionClick();
                                                            _toolbarAutoHideTimer?.cancel();
                                                            final snapLeft =
                                                                (_toolbarPos.dx - minX) < (maxX - _toolbarPos.dx);
                                                            setState(() {
                                                              _rightUtilityOpen = false;
                                                              _audioSectionExpanded = false;
                                                              _showOverlay = false;
                                                              _toolbarPos = Offset(
                                                                snapLeft
                                                                    ? minX
                                                                    : (safeVideo.right - miniStripW)
                                                                        .clamp(minX, maxX),
                                                                clampedY,
                                                              );
                                                            });
                                                          },
                                                          child: Container(
                                                            width: 28,
                                                            height: 28,
                                                            decoration: BoxDecoration(
                                                              color: toolbarStyle == MonitorIconStyle.plain
                                                                  ? Colors.transparent
                                                                  : Color.alphaBlend(
                                                                      accent.withValues(alpha: 0.11),
                                                                      _kMatteSurface,
                                                                    ),
                                                              borderRadius: BorderRadius.circular(8),
                                                              border: toolbarStyle == MonitorIconStyle.plain
                                                                  ? null
                                                                  : Border.all(
                                                                      color: accent.withValues(alpha: 0.65),
                                                                      width: 1,
                                                                    ),
                                                            ),
                                                            child: Center(
                                                              child: Icon(
                                                                collapsedLeftEdge
                                                                    ? Icons.chevron_left_rounded
                                                                    : Icons.chevron_right_rounded,
                                                                size: 16,
                                                                color: accent,
                                                              ),
                                                            ),
                                                          ),
                                                        ),
                                                      ),
                                                      _buildToolbarDivider(),
                                                      if (_displays.isNotEmpty) ...[
                                                        _buildMonitorPicker(accent),
                                                        _buildToolbarDivider(),
                                                      ],
                                                      // Icon-only Cursor / Touch toggle (zero text label!)
                                                      _CompactToolbarIconBtn(
                                                        tooltip: _inputMode == DisplayInputMode.cursor
                                                            ? 'Cursor Mode (Trackpad)'
                                                            : 'Touch Mode (Direct Touch)',
                                                        icon: _inputMode == DisplayInputMode.cursor
                                                            ? Icons.mouse_rounded
                                                            : Icons.touch_app_rounded,
                                                        color: _inputMode == DisplayInputMode.cursor
                                                            ? _kMatteBlue
                                                            : accent,
                                                        highlighted: toolbarStyle != MonitorIconStyle.plain,
                                                        onTap: _toggleInputMode,
                                                      ),
                                                      _buildToolbarDivider(),
                                                      _buildFitPicker(accent),
                                                      _buildToolbarDivider(),
                                                      Tooltip(
                                                        message: _gpuMode == DisplayGpuMode.eco
                                                            ? 'Eco Mode: Intel UHD (power saving)'
                                                            : 'Turbo Mode: Discrete GPU 60 FPS Low-Latency',
                                                        child: _CompactToolbarChip(
                                                          label: _gpuMode == DisplayGpuMode.eco
                                                              ? 'Eco'
                                                              : 'Turbo',
                                                          highlighted: _gpuMode == DisplayGpuMode.turbo,
                                                          accent: _gpuMode == DisplayGpuMode.eco
                                                              ? _kMatteSage
                                                              : _kMatteAmber,
                                                          onTap: _toggleGpuMode,
                                                        ),
                                                      ),
                                                      _buildToolbarDivider(),
                                                      _buildFpsPicker(profile.label, accent),
                                                      _buildToolbarDivider(),
                                                      _buildResolutionPicker(accent),
                                                      _buildToolbarDivider(),
                                                      _CompactToolbarIconBtn(
                                                        tooltip: _showKeyboard
                                                            ? 'Close Keyboard'
                                                            : 'Open Keyboard',
                                                        icon: _showKeyboard
                                                            ? Icons.keyboard_hide_rounded
                                                            : Icons.keyboard_rounded,
                                                        color: _showKeyboard
                                                            ? accent
                                                            : _kMatteText,
                                                        highlighted: _showKeyboard,
                                                        onTap: () {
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
                                                    ],
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      )),
                          ),
                        ),
                      ),

                      // Zoom Reset Indicator strictly inside video display bottom-right (punch-hole safe!)
                      Positioned(
                        right: (boxSize.width - safeVideo.right) + 4,
                        bottom: (boxSize.height - safeVideo.bottom) + 4,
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
                    ],
                  );
                },
              ),
            ),
          ),

          // Ultra-Slim 4-Button Keyboard Overlay — Warm Charcoal Matte, anti-sink in landscape!
          if (_showKeyboard)
            Builder(
              builder: (kbCtx) {
                final safePad = DisplayTouchMapper.effectiveSafePadding(MediaQuery.of(kbCtx));
                final horizInset = math.max(safePad.left, safePad.right) + 12.0;
                final bottomInset = MediaQuery.viewInsetsOf(kbCtx).bottom + 6.0;
                return Positioned(
                  left: horizInset,
                  right: horizInset,
                  top: safePad.top + 4.0,
                  bottom: bottomInset,
                  child: Align(
                    alignment: Alignment.bottomCenter,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 560),
                      child: RepaintBoundary(
                        child: Container(
                          padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
                          decoration: BoxDecoration(
                            color: _kMatteSurface,
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(
                              color: _kMatteHairlineMed,
                              width: 1,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.42),
                                blurRadius: 16,
                                offset: const Offset(0, 4),
                              ),
                            ],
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
                                    child: _HoldRepeatKeyButton(
                                      label: 'Back',
                                      icon: Icons.backspace_outlined,
                                      onTrigger: () {
                                        _deckService.sendKeyboardCombo(const ['BACKSPACE']);
                                      },
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: _QuickKeyButton(
                                      label: 'Enter',
                                      icon: Icons.keyboard_return_rounded,
                                      onTap: () {
                                        HapticFeedback.selectionClick();
                                        _deckService.sendKeyboardCombo(const ['ENTER']);
                                      },
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.center,
                                children: [
                                  Expanded(
                                    child: TextField(
                                      controller: _kbController,
                                      focusNode: _kbFocusNode,
                                      autofocus: true,
                                      maxLength: null,
                                      minLines: 1,
                                      maxLines: 2,
                                      expands: false,
                                      scrollPhysics: const ClampingScrollPhysics(),
                                      style: const TextStyle(color: _kMatteText, fontSize: 13),
                                      cursorColor: accent,
                                      textInputAction: TextInputAction.send,
                                      decoration: InputDecoration(
                                        hintText: 'Type message to send to PC...',
                                        hintStyle: const TextStyle(color: _kMatteMuted, fontSize: 12),
                                        filled: true,
                                        fillColor: _kMatteCanvas,
                                        isDense: true,
                                        contentPadding: const EdgeInsets.symmetric(
                                          horizontal: 11,
                                          vertical: 8,
                                        ),
                                        border: OutlineInputBorder(
                                          borderRadius: BorderRadius.circular(10),
                                          borderSide: const BorderSide(color: _kMatteHairlineMed),
                                        ),
                                        enabledBorder: OutlineInputBorder(
                                          borderRadius: BorderRadius.circular(10),
                                          borderSide: const BorderSide(color: _kMatteHairlineMed),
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
                                      backgroundColor: accent,
                                      foregroundColor: _kMatteCanvas,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 14,
                                        vertical: 9,
                                      ),
                                      minimumSize: Size.zero,
                                      shape: RoundedRectangleBorder(
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                    ),
                                    onPressed: () {
                                      HapticFeedback.selectionClick();
                                      _sendKeyboardText(withEnter: true);
                                    },
                                    child: const Text(
                                      'Send',
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 2),
                                  IconButton(
                                    tooltip: 'Close Keyboard',
                                    visualDensity: VisualDensity.compact,
                                    color: _kMatteMuted,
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
                  ),
                );
              },
            ),
              ],
            ),
          ),
        );
      }
    }

class _CompactToolbarIconBtn extends StatelessWidget {
  final String tooltip;
  final IconData icon;
  final Color color;
  final bool highlighted;
  final VoidCallback onTap;

  const _CompactToolbarIconBtn({
    required this.tooltip,
    required this.icon,
    required this.color,
    this.highlighted = false,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Container(
          width: 28,
          height: 28,
          decoration: highlighted
              ? BoxDecoration(
                  color: color.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: color.withValues(alpha: 0.36), width: 1),
                )
              : null,
          child: Center(child: Icon(icon, size: 16, color: color)),
        ),
      ),
    );
  }
}

class _CompactToolbarChip extends StatelessWidget {
  final String label;
  final bool highlighted;
  final Color accent;
  final VoidCallback onTap;

  const _CompactToolbarChip({
    super.key,
    required this.label,
    required this.highlighted,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        height: 28,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: highlighted ? accent.withValues(alpha: 0.14) : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: highlighted ? accent.withValues(alpha: 0.35) : Colors.transparent,
            width: 1,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: highlighted ? accent : const Color(0xFFEDE6DA),
            fontSize: 11.5,
            fontWeight: highlighted ? FontWeight.w600 : FontWeight.w500,
          ),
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
          color: _kMatteSurface,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: accent.withValues(alpha: 0.42)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: accent),
            const SizedBox(width: 4),
            Text(
              label,
              style: const TextStyle(
                color: _kMatteText,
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
  final IconData icon;
  final VoidCallback onTap;

  const _QuickKeyButton({
    this.label,
    required this.icon,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return TactilePress(
      pressedScale: 0.96,
      haptic: TactileHaptic.none,
      onTap: onTap,
      child: Container(
        height: 30,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: _kMatteElevated,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: _kMatteHairlineMed),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: _kMatteText),
            if (label != null) ...[
              const SizedBox(width: 5),
              Text(
                label!,
                style: const TextStyle(
                  color: _kMatteText,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _HoldRepeatKeyButton extends StatefulWidget {
  final String label;
  final IconData icon;
  final VoidCallback onTrigger;

  const _HoldRepeatKeyButton({
    required this.label,
    required this.icon,
    required this.onTrigger,
  });

  @override
  State<_HoldRepeatKeyButton> createState() => _HoldRepeatKeyButtonState();
}

class _HoldRepeatKeyButtonState extends State<_HoldRepeatKeyButton> {
  static const Duration _initialDelay = Duration(milliseconds: 280);
  static const Duration _repeatInterval = Duration(milliseconds: 55);

  Timer? _delayTimer;
  Timer? _repeatTimer;
  int? _activePointer;
  bool _pressed = false;

  void _cancelTimers() {
    _delayTimer?.cancel();
    _delayTimer = null;
    _repeatTimer?.cancel();
    _repeatTimer = null;
  }

  void _handlePointerDown(PointerDownEvent event) {
    if (_activePointer != null) return;
    _activePointer = event.pointer;
    if (!_pressed) {
      setState(() => _pressed = true);
    }
    HapticFeedback.selectionClick();
    widget.onTrigger();
    _cancelTimers();
    _delayTimer = Timer(_initialDelay, () {
      if (!mounted || _activePointer == null) return;
      _repeatTimer = Timer.periodic(_repeatInterval, (_) {
        if (!mounted || _activePointer == null) {
          _cancelTimers();
          return;
        }
        HapticFeedback.selectionClick();
        widget.onTrigger();
      });
    });
  }

  void _handlePointerRelease(int pointer) {
    if (_activePointer != pointer) return;
    _activePointer = null;
    _cancelTimers();
    if (mounted && _pressed) {
      setState(() => _pressed = false);
    }
  }

  @override
  void dispose() {
    _activePointer = null;
    _cancelTimers();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _handlePointerDown,
      onPointerUp: (e) => _handlePointerRelease(e.pointer),
      onPointerCancel: (e) => _handlePointerRelease(e.pointer),
      child: AnimatedScale(
        scale: _pressed ? 0.96 : 1.0,
        duration: const Duration(milliseconds: 110),
        curve: const Cubic(0.23, 1.0, 0.32, 1.0),
        child: Container(
          height: 30,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: _pressed ? _kMatteCanvas : _kMatteElevated,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: _pressed
                  ? _kMatteAmber.withValues(alpha: 0.45)
                  : _kMatteHairlineMed,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                widget.icon,
                size: 14,
                color: _pressed ? _kMatteAmber : _kMatteText,
              ),
              const SizedBox(width: 5),
              Text(
                widget.label,
                style: TextStyle(
                  color: _pressed ? _kMatteAmber : _kMatteText,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RectFrameClipper extends CustomClipper<Rect> {
  final Rect frame;
  const _RectFrameClipper(this.frame);

  @override
  Rect getClip(Size size) => frame;

  @override
  bool shouldReclip(covariant _RectFrameClipper oldClipper) => oldClipper.frame != frame;
}
