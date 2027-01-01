import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';

import '../core/wallpaper_prefs.dart';
import '../theme/coredeck_theme.dart';
import 'tactile_press.dart';

/// Opens the gallery picker (`FileType.image`), then presents an interactive
/// Crop/Pan/Zoom editor locked to the device's exact screen aspect ratio
/// (e.g. 20:9 on Xiaomi 15T) with a Bento + Navbar safe-zone guide and
/// scrim opacity slider. Saves HD JPEG to
/// `<appDocs>/coredeck_wallpaper.jpg`, updates [WallpaperPrefs], and returns `true`.
Future<bool> showWallpaperCropSheet(BuildContext context) async {
  final pickedBytes = await _pickWallpaperImageBytes();
  if (pickedBytes == null || !context.mounted) return false;

  final result = await Navigator.of(context).push<bool>(
    PageRouteBuilder<bool>(
      opaque: true,
      transitionDuration: const Duration(milliseconds: 240),
      reverseTransitionDuration: const Duration(milliseconds: 190),
      pageBuilder: (_, __, ___) => _WallpaperCropScreen(
        initialBytes: pickedBytes,
        initialScrimOpacity: WallpaperPrefs.notifier.value.scrimOpacity,
      ),
      transitionsBuilder: (_, animation, __, child) {
        final curved = CurvedAnimation(
          parent: animation,
          curve: const Cubic(0.23, 1.0, 0.32, 1.0),
          reverseCurve: Curves.easeOutCubic,
        );
        return FadeTransition(
          opacity: curved,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0, 0.04),
              end: Offset.zero,
            ).animate(curved),
            child: child,
          ),
        );
      },
    ),
  );

  return result == true;
}

Future<Uint8List?> _pickWallpaperImageBytes() async {
  try {
    final res = await FilePicker.platform.pickFiles(
      type: FileType.image,
      allowMultiple: false,
      withData: false,
    );
    if (res == null || res.files.isEmpty) return null;
    final picked = res.files.first;
    if (picked.bytes != null && picked.bytes!.isNotEmpty) {
      return picked.bytes;
    }
    if (picked.path != null && picked.path!.isNotEmpty) {
      return await File(picked.path!).readAsBytes();
    }
  } catch (_) {}
  return null;
}

class _CropEncodeRequest {
  final Uint8List sourceBytes;
  final double cropNormX;
  final double cropNormY;
  final double cropNormW;
  final double cropNormH;
  final int maxTargetHeight;

  const _CropEncodeRequest({
    required this.sourceBytes,
    required this.cropNormX,
    required this.cropNormY,
    required this.cropNormW,
    required this.cropNormH,
    required this.maxTargetHeight,
  });
}

/// Runs off the UI thread so cropping/encoding HD photos never drops frames.
Uint8List _cropAndEncodeWallpaper(_CropEncodeRequest req) {
  final decoded = img.decodeImage(req.sourceBytes);
  if (decoded == null) {
    throw StateError('Unsupported image format.');
  }

  final oriented = img.bakeOrientation(decoded);
  final srcW = oriented.width;
  final srcH = oriented.height;

  final x = (req.cropNormX * srcW).round().clamp(0, srcW - 1);
  final y = (req.cropNormY * srcH).round().clamp(0, srcH - 1);
  final w = (req.cropNormW * srcW).round().clamp(1, srcW - x);
  final h = (req.cropNormH * srcH).round().clamp(1, srcH - y);

  img.Image output = img.copyCrop(oriented, x: x, y: y, width: w, height: h);

  // Downscale gently only if larger than native HD target so sharpness stays crisp.
  if (output.height > req.maxTargetHeight) {
    final targetW =
        (output.width * (req.maxTargetHeight / output.height)).round().clamp(1, 4096);
    output = img.copyResize(
      output,
      width: targetW,
      height: req.maxTargetHeight,
      interpolation: img.Interpolation.cubic,
    );
  }

  return Uint8List.fromList(img.encodeJpg(output, quality: 92));
}

class _WallpaperCropScreen extends StatefulWidget {
  final Uint8List initialBytes;
  final double initialScrimOpacity;

  const _WallpaperCropScreen({
    required this.initialBytes,
    required this.initialScrimOpacity,
  });

  @override
  State<_WallpaperCropScreen> createState() => _WallpaperCropScreenState();
}

class _WallpaperCropScreenState extends State<_WallpaperCropScreen> {
  final TransformationController _transformCtrl = TransformationController();
  late Uint8List _imageBytes;
  Size? _imageSize;
  Size _lastFrameSize = Size.zero;
  double _baseCoverScale = 1.0;
  double _scrimOpacity = 0.25;
  bool _showGuides = true;
  bool _saving = false;
  bool _loadingImage = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _imageBytes = widget.initialBytes;
    _scrimOpacity = widget.initialScrimOpacity.clamp(0.0, 0.75);
    _decodeImageDimensions(_imageBytes);
  }

  @override
  void dispose() {
    _transformCtrl.dispose();
    super.dispose();
  }

  Future<void> _decodeImageDimensions(Uint8List bytes) async {
    setState(() {
      _loadingImage = true;
      _error = null;
    });
    try {
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      final imgUi = frame.image;
      final size = Size(imgUi.width.toDouble(), imgUi.height.toDouble());
      imgUi.dispose();
      codec.dispose();
      if (!mounted) return;
      setState(() {
        _imageSize = size;
        _lastFrameSize = Size.zero; // Force re-centering on next layout
        _loadingImage = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Unable to read image.';
        _loadingImage = false;
      });
    }
  }

  void _centerImageInFrame(Size frameSize) {
    final src = _imageSize;
    if (src == null || src.isEmpty || frameSize.isEmpty) return;

    final coverScale = math.max(
      frameSize.width / src.width,
      frameSize.height / src.height,
    );
    _baseCoverScale = coverScale;
    final childW = src.width * coverScale;
    final childH = src.height * coverScale;
    final dx = (frameSize.width - childW) * 0.5;
    final dy = (frameSize.height - childH) * 0.5;

    _transformCtrl.value = Matrix4.translationValues(dx, dy, 0.0);
  }

  Future<void> _pickAnotherPhoto() async {
    if (_saving) return;
    HapticFeedback.selectionClick();
    final bytes = await _pickWallpaperImageBytes();
    if (bytes == null || !mounted) return;
    _imageBytes = bytes;
    await _decodeImageDimensions(bytes);
  }

  void _resetCrop() {
    if (_saving || _lastFrameSize.isEmpty) return;
    HapticFeedback.selectionClick();
    setState(() {
      _centerImageInFrame(_lastFrameSize);
    });
  }

  Future<void> _applyWallpaper() async {
    if (_saving || _imageSize == null || _lastFrameSize.isEmpty) return;
    HapticFeedback.mediumImpact();
    setState(() => _saving = true);

    try {
      final src = _imageSize!;
      final frame = _lastFrameSize;
      final matrix = _transformCtrl.value;
      final scale = matrix.getMaxScaleOnAxis().clamp(0.5, 10.0);
      final tx = matrix.storage[12];
      final ty = matrix.storage[13];

      final childW = src.width * _baseCoverScale;
      final childH = src.height * _baseCoverScale;

      final visLeft = (-tx / scale).clamp(0.0, childW);
      final visTop = (-ty / scale).clamp(0.0, childH);
      final visWidth = (frame.width / scale).clamp(1.0, childW - visLeft);
      final visHeight = (frame.height / scale).clamp(1.0, childH - visTop);

      final normX = (visLeft / childW).clamp(0.0, 1.0);
      final normY = (visTop / childH).clamp(0.0, 1.0);
      final normW = (visWidth / childW).clamp(0.01, 1.0 - normX);
      final normH = (visHeight / childH).clamp(0.01, 1.0 - normY);

      final mq = MediaQuery.of(context);
      final physicalHeight = (mq.size.height * mq.devicePixelRatio).round();
      final maxTargetHeight = physicalHeight.clamp(1600, 2600);

      final encodedBytes = await compute(
        _cropAndEncodeWallpaper,
        _CropEncodeRequest(
          sourceBytes: _imageBytes,
          cropNormX: normX,
          cropNormY: normY,
          cropNormW: normW,
          cropNormH: normH,
          maxTargetHeight: maxTargetHeight,
        ),
      );

      final docsDir = await getApplicationDocumentsDirectory();
      final targetPath = '${docsDir.path}${Platform.pathSeparator}coredeck_wallpaper.jpg';
      final targetFile = File(targetPath);
      await targetFile.writeAsBytes(encodedBytes, flush: true);

      await WallpaperPrefs.setWallpaper(
        targetPath,
        scrimOpacity: _scrimOpacity,
      );

      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Failed to save wallpaper: $e'),
          duration: const Duration(seconds: 3),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final accent = theme.colorScheme.primary;
    final screenSize = MediaQuery.sizeOf(context);
    final screenAspect =
        (screenSize.width / math.max(1.0, screenSize.height)).clamp(0.38, 0.85);
    final scrimBase = isDark ? Colors.black : const Color(0xFFF4F7FB);

    return Scaffold(
      backgroundColor: CoreDeckTheme.charcoalBg,
      body: SafeArea(
        child: Column(
          children: [
            // Top bar
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 6, 12, 6),
              child: Row(
                children: [
                  IconButton(
                    tooltip: 'Close',
                    onPressed: _saving ? null : () => Navigator.of(context).pop(false),
                    icon: const Icon(
                      Icons.close_rounded,
                      color: Colors.white,
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: 4),
                  const Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Set Wallpaper',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.2,
                          ),
                        ),
                        Text(
                          'Pinch to zoom, drag to position',
                          style: TextStyle(
                            color: CoreDeckTheme.charcoalMuted,
                            fontSize: 11.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: _showGuides ? 'Hide Bento guide' : 'Show Bento guide',
                    onPressed: () {
                      HapticFeedback.selectionClick();
                      setState(() => _showGuides = !_showGuides);
                    },
                    icon: Icon(
                      _showGuides
                          ? Icons.grid_on_rounded
                          : Icons.grid_off_rounded,
                      color: _showGuides ? accent : CoreDeckTheme.charcoalMuted,
                      size: 20,
                    ),
                  ),
                  IconButton(
                    tooltip: 'Reset position',
                    onPressed: _saving ? null : _resetCrop,
                    icon: const Icon(
                      Icons.center_focus_strong_rounded,
                      color: Colors.white70,
                      size: 20,
                    ),
                  ),
                ],
              ),
            ),

            // Interactive phone-aspect crop canvas
            Expanded(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                  child: AspectRatio(
                    aspectRatio: screenAspect,
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        final frameSize = Size(
                          constraints.maxWidth,
                          constraints.maxHeight,
                        );
                        if (_imageSize != null &&
                            (_lastFrameSize.width - frameSize.width).abs() > 0.5) {
                          _lastFrameSize = frameSize;
                          WidgetsBinding.instance.addPostFrameCallback((_) {
                            if (mounted) {
                              _centerImageInFrame(frameSize);
                            }
                          });
                        }

                        final src = _imageSize;
                        final coverScale = src != null
                            ? math.max(
                                frameSize.width / src.width,
                                frameSize.height / src.height,
                              )
                            : 1.0;
                        final childW = src != null ? src.width * coverScale : frameSize.width;
                        final childH = src != null ? src.height * coverScale : frameSize.height;

                        return Container(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(28),
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.24),
                              width: 1.2,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.55),
                                blurRadius: 28,
                                offset: const Offset(0, 12),
                              ),
                            ],
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(27),
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                const ColoredBox(color: Color(0xFF0A0D14)),
                                if (_loadingImage)
                                  Center(
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2.2,
                                      color: accent,
                                    ),
                                  )
                                else if (_error != null)
                                  Center(
                                    child: Padding(
                                      padding: const EdgeInsets.all(20),
                                      child: Text(
                                        _error!,
                                        textAlign: TextAlign.center,
                                        style: const TextStyle(
                                          color: Colors.white70,
                                          fontSize: 13,
                                        ),
                                      ),
                                    ),
                                  )
                                else
                                  InteractiveViewer(
                                    transformationController: _transformCtrl,
                                    constrained: false,
                                    minScale: 1.0,
                                    maxScale: 5.0,
                                    boundaryMargin: EdgeInsets.zero,
                                    panEnabled: !_saving,
                                    scaleEnabled: !_saving,
                                    child: SizedBox(
                                      width: childW,
                                      height: childH,
                                      child: Image.memory(
                                        _imageBytes,
                                        width: childW,
                                        height: childH,
                                        fit: BoxFit.fill,
                                        filterQuality: FilterQuality.high,
                                      ),
                                    ),
                                  ),

                                // Live scrim preview overlay
                                if (_scrimOpacity > 0.001)
                                  IgnorePointer(
                                    child: ColoredBox(
                                      color: scrimBase.withValues(alpha: _scrimOpacity),
                                    ),
                                  ),

                                // Bento + Floating Navbar Safe-Zone Overlay Guide
                                if (_showGuides && !_loadingImage && _error == null)
                                  const Positioned.fill(
                                    child: IgnorePointer(
                                      child: _BentoSafeZoneGuide(),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),

            // Bottom scrim slider & action bar
            Container(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 16),
              decoration: const BoxDecoration(
                color: CoreDeckTheme.charcoalSurface,
                border: Border(
                  top: BorderSide(
                    color: CoreDeckTheme.charcoalBorder,
                    width: 0.9,
                  ),
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      const Icon(
                        Icons.contrast_rounded,
                        size: 16,
                        color: CoreDeckTheme.charcoalMuted,
                      ),
                      const SizedBox(width: 8),
                      const Text(
                        'Dim wallpaper',
                        style: TextStyle(
                          color: CoreDeckTheme.charcoalText,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      const Spacer(),
                      Text(
                        '${(_scrimOpacity * 100).round()}%',
                        style: TextStyle(
                          color: accent,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                  SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 3.5,
                      activeTrackColor: accent,
                      inactiveTrackColor: CoreDeckTheme.charcoalSurfaceElevated,
                      thumbColor: accent,
                      overlayColor: accent.withValues(alpha: 0.16),
                    ),
                    child: Slider(
                      value: _scrimOpacity,
                      min: 0.0,
                      max: 0.75,
                      divisions: 15,
                      onChangeStart: _saving ? null : (_) => HapticFeedback.selectionClick(),
                      onChanged: _saving
                          ? null
                          : (v) {
                              if ((v * 20).round() != (_scrimOpacity * 20).round()) {
                                HapticFeedback.selectionClick();
                              }
                              setState(() => _scrimOpacity = v);
                            },
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        flex: 4,
                        child: TactilePress(
                          enabled: !_saving,
                          onTap: _pickAnotherPhoto,
                          pressedScale: 0.96,
                          child: Container(
                            height: 44,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.08),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.14),
                              ),
                            ),
                            child: const Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(
                                  Icons.photo_library_outlined,
                                  size: 16,
                                  color: Colors.white,
                                ),
                                SizedBox(width: 6),
                                Text(
                                  'Change photo',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        flex: 6,
                        child: TactilePress(
                          enabled: !_saving && !_loadingImage && _error == null,
                          onTap: _applyWallpaper,
                          pressedScale: 0.96,
                          haptic: TactileHaptic.medium,
                          child: Container(
                            height: 44,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: accent,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: _saving
                                ? SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2.2,
                                      color: theme.colorScheme.onPrimary,
                                    ),
                                  )
                                : Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      Icon(
                                        Icons.check_rounded,
                                        size: 18,
                                        color: theme.colorScheme.onPrimary,
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        'Apply wallpaper',
                                        style: TextStyle(
                                          color: theme.colorScheme.onPrimary,
                                          fontSize: 13,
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
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Subtle translucent wireframe overlay showing where the AppBar, Top Bento
/// cluster, Shortcut Pad, and Floating Pill Navbar sit on the screen.
class _BentoSafeZoneGuide extends StatelessWidget {
  const _BentoSafeZoneGuide();

  @override
  Widget build(BuildContext context) {
    final border = Colors.white.withValues(alpha: 0.24);
    final fill = Colors.white.withValues(alpha: 0.06);

    Widget box(double radius, {double? height}) {
      return Container(
        height: height,
        decoration: BoxDecoration(
          color: fill,
          borderRadius: BorderRadius.circular(radius),
          border: Border.all(color: border, width: 0.8),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 16, 12, 10),
      child: Column(
        children: [
          // AppBar zone
          box(8, height: 18),
          const SizedBox(height: 12),
          // Top Bento cluster
          SizedBox(
            height: 76,
            child: Row(
              children: [
                Expanded(flex: 10, child: box(14)),
                const SizedBox(width: 6),
                Expanded(
                  flex: 11,
                  child: Column(
                    children: [
                      Expanded(child: box(11)),
                      const SizedBox(height: 6),
                      Expanded(
                        child: Row(
                          children: [
                            Expanded(child: box(10)),
                            const SizedBox(width: 6),
                            Expanded(child: box(10)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          // Power capsule
          box(10, height: 22),
          const Spacer(),
          // Shortcut pad 3x2 hint
          for (int r = 0; r < 2; r++) ...[
            if (r > 0) const SizedBox(height: 6),
            Row(
              children: [
                Expanded(child: box(10, height: 34)),
                const SizedBox(width: 6),
                Expanded(child: box(10, height: 34)),
                const SizedBox(width: 6),
                Expanded(child: box(10, height: 34)),
              ],
            ),
          ],
          const Spacer(),
          // Floating pill navbar safe zone
          box(16, height: 24),
        ],
      ),
    );
  }
}
