import 'dart:async';
import 'dart:io';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/clipdrop_service.dart';
import '../../core/download_manager.dart';
import '../../core/native_media_bridge.dart';
import '../../theme/coredeck_theme.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/tactile_press.dart';

/// Fullscreen 0ms swipe gallery (`PageView.builder`) for photos & videos inside a Browse PC folder.
/// - Persistent memory + disk LRU cache (`qove_photo_cache`) keyed by `path + modifiedAtUtc`
/// - Active-First Priority Scheduling: finishes fetching visible photo FIRST, then schedules
///   `index + 1` and `index - 1` background preloads after a 150ms delay (cancelled on swipe)
/// - Instant Blur-Up Thumbnail (`ImageFiltered` soft upscale, zero blocking spinner) with smooth
///   180ms ease-out crossfade into crisp preview
/// - 100% Solid Warm Charcoal Matte + Double-Bezel + Champagne Amber `#D9A773` (ZERO BackdropFilter)
class BrowseGalleryScreen extends StatefulWidget {
  final ClipDropService service;
  final String rootId;
  final List<BrowseFileEntry> mediaEntries;
  final int initialIndex;

  const BrowseGalleryScreen({
    super.key,
    required this.service,
    required this.rootId,
    required this.mediaEntries,
    required this.initialIndex,
  });

  @override
  State<BrowseGalleryScreen> createState() => _BrowseGalleryScreenState();
}

class _BrowseGalleryScreenState extends State<BrowseGalleryScreen> {
  static const Duration _neighborPreloadDelay = Duration(milliseconds: 150);

  late final PageController _pageController;
  final Map<String, Uint8List> _imageCache = {};
  final Map<String, String> _imageErrors = {};
  final Set<String> _loadingKeys = {};

  Timer? _neighborPreloadTimer;
  int _navigationGeneration = 0;

  late int _currentIndex;
  bool _showChrome = true;
  bool _isZoomed = false;
  bool _saving = false;
  bool _launchingVideo = false;

  @override
  void initState() {
    super.initState();
    _currentIndex =
        widget.initialIndex.clamp(0, widget.mediaEntries.length - 1);
    _pageController = PageController(initialPage: _currentIndex);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _seedSyncCacheAround(_currentIndex);
    unawaited(_scheduleActiveAndNeighbors(_currentIndex));
  }

  @override
  void dispose() {
    _neighborPreloadTimer?.cancel();
    _navigationGeneration++;
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _pageController.dispose();
    super.dispose();
  }

  BrowseFileEntry get _activeEntry => widget.mediaEntries[_currentIndex];

  String _entryCacheKey(BrowseFileEntry entry) =>
      ClipDropService.photoCacheKey(
        widget.rootId,
        entry.relativePath,
        entry.modifiedAtUtc,
      );

  /// Hydrates any already-cached memory hits synchronously so frame 0 renders at 0ms.
  void _seedSyncCacheAround(int index) {
    for (final idx in [index, index + 1, index - 1]) {
      if (idx < 0 || idx >= widget.mediaEntries.length) continue;
      final item = widget.mediaEntries[idx];
      if (item.category != 'image') continue;
      final key = _entryCacheKey(item);
      if (_imageCache.containsKey(key)) continue;
      final hit = widget.service.getCachedPhotoPreviewSync(
        root: widget.rootId,
        path: item.relativePath,
        modifiedAtUtc: item.modifiedAtUtc,
      );
      if (hit != null) {
        _imageCache[key] = hit;
      }
    }
  }

  /// Active-First Priority Scheduling:
  /// 1. Cancel any pending neighbor preload timer immediately.
  /// 2. Load the active visible photo (`index`) to completion FIRST.
  /// 3. Only after a 150ms idle dwell (cancelled if user swipes away), preload `index + 1` then `index - 1`.
  Future<void> _scheduleActiveAndNeighbors(int index) async {
    _neighborPreloadTimer?.cancel();
    final gen = ++_navigationGeneration;

    if (index >= 0 && index < widget.mediaEntries.length) {
      final active = widget.mediaEntries[index];
      if (active.category == 'image') {
        await _ensureImageLoaded(active);
      }
    }

    if (!mounted || gen != _navigationGeneration) return;

    _neighborPreloadTimer = Timer(_neighborPreloadDelay, () {
      if (!mounted || gen != _navigationGeneration) return;
      unawaited(_preloadNeighbors(index, gen));
    });
  }

  Future<void> _preloadNeighbors(int index, int gen) async {
    for (final idx in [index + 1, index - 1]) {
      if (!mounted || gen != _navigationGeneration) return;
      if (idx < 0 || idx >= widget.mediaEntries.length) continue;
      final item = widget.mediaEntries[idx];
      if (item.category != 'image') continue;
      await _ensureImageLoaded(item);
    }
  }

  Future<void> _ensureImageLoaded(BrowseFileEntry entry) async {
    final key = _entryCacheKey(entry);
    if (_imageCache.containsKey(key) || _loadingKeys.contains(key)) return;

    final syncHit = widget.service.getCachedPhotoPreviewSync(
      root: widget.rootId,
      path: entry.relativePath,
      modifiedAtUtc: entry.modifiedAtUtc,
    );
    if (syncHit != null) {
      if (mounted) {
        setState(() {
          _imageCache[key] = syncHit;
          _imageErrors.remove(key);
        });
      }
      return;
    }

    _loadingKeys.add(key);
    try {
      final bytes = await widget.service.fetchBrowseImagePreviewBytes(
        root: widget.rootId,
        path: entry.relativePath,
        modifiedAtUtc: entry.modifiedAtUtc,
        maxWidth: 1440,
        quality: 80,
      );
      if (!mounted) return;
      if (_imageCache.length >= 16) {
        _imageCache.remove(_imageCache.keys.first);
      }
      setState(() {
        _imageCache[key] = bytes;
        _imageErrors.remove(key);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _imageErrors[key] = 'Gagal memuat gambar: $e');
    } finally {
      _loadingKeys.remove(key);
    }
  }

  Future<void> _playVideoEntry(BrowseFileEntry entry) async {
    if (_launchingVideo) return;
    HapticFeedback.lightImpact();
    setState(() => _launchingVideo = true);
    try {
      final cachedThumb = widget.service
          .getCachedBrowseThumbnail(widget.rootId, entry.relativePath);
      final videoEntries = widget.mediaEntries
          .where((e) => !e.isDirectory && e.category == 'video')
          .toList();
      final playlist = videoEntries
          .map((v) => widget.service.buildVideoPlaylistItem(
                rootId: widget.rootId,
                entry: v,
              ))
          .toList();
      final tappedIdx = videoEntries
          .indexWhere((v) => v.relativePath == entry.relativePath);

      final itemPayload = widget.service.buildVideoPlaylistItem(
        rootId: widget.rootId,
        entry: entry,
      );
      final effectiveUrl = (itemPayload['url'] ?? '').toString();
      final originalUrl = itemPayload['originalUrl'] as String?;
      final hlsBaseUrl = itemPayload['hlsBaseUrl'] as String?;
      final subtitleUrl = itemPayload['subtitleUrl'] as String?;
      final defaultQuality =
          (itemPayload['defaultQuality'] ?? '720p').toString();
      final filePath = (itemPayload['filePath'] ?? '').toString();

      final ok = await NativeMediaBridge.openVideoStream(
        url: effectiveUrl,
        originalUrl: originalUrl,
        hlsBaseUrl: hlsBaseUrl,
        subtitleUrl: subtitleUrl,
        defaultQuality: defaultQuality,
        title: entry.name,
        filePath: filePath,
        thumbnailBytes: cachedThumb,
        playlist: playlist.isNotEmpty ? playlist : null,
        currentIndex: tappedIdx >= 0 ? tappedIdx : 0,
      );
      if (!ok) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Gagal membuka player video.')),
          );
        }
        return;
      }
      if (effectiveUrl.isEmpty) {
        final stream = await widget.service.createBrowseVideoStreamUrl(
          root: widget.rootId,
          path: entry.relativePath,
        );
        await NativeMediaBridge.attachVideoStreamUrl(stream.streamUrl);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Gagal memulai stream video: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _launchingVideo = false);
    }
  }

  Future<void> _saveCurrentImage() async {
    final entry = _activeEntry;
    if (entry.category != 'image' || _saving) return;
    setState(() => _saving = true);
    try {
      HapticFeedback.lightImpact();
      // Always fetch the original full-resolution file for Save to Gallery
      final bytes = await widget.service.fetchBrowseFileBytes(
        root: widget.rootId,
        path: entry.relativePath,
        timeout: const Duration(seconds: 60),
      );
      final saved = await NativeMediaBridge.saveJpegToGallery(
        bytes: bytes,
        fileName: entry.name,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Tersimpan di Galeri ($saved)')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Gagal simpan ke Galeri: $e')),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _downloadCurrent() async {
    final entry = _activeEntry;
    HapticFeedback.lightImpact();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Mengunduh ${entry.name} di latar belakang...'),
        duration: const Duration(milliseconds: 1600),
      ),
    );
    try {
      final rec = await DownloadManager.instance.downloadFile(
        connectionManager: widget.service.connectionManager,
        root: widget.rootId,
        relativePath: entry.relativePath,
        fileName: entry.name,
        expectedBytes: entry.sizeBytes,
        mimeType: entry.mimeType,
      );
      if (!mounted) return;
      if (rec != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Tersimpan di ${DownloadManager.instance.shortFolderName}',
            ),
            duration: const Duration(milliseconds: 1800),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Gagal mengunduh: $e')),
      );
    }
  }

  Future<void> _shareCurrent() async {
    final entry = _activeEntry;
    try {
      HapticFeedback.selectionClick();
      // Always share the original full-resolution file (never the downscaled preview)
      final bytes = await widget.service.fetchBrowseFileBytes(
        root: widget.rootId,
        path: entry.relativePath,
        timeout: const Duration(seconds: 60),
      );
      final dir = await getTemporaryDirectory();
      final safeName = entry.name.replaceAll(RegExp(r'[/\\:*?"<>|]'), '_');
      final file = File('${dir.path}/$safeName');
      await file.writeAsBytes(bytes, flush: true);
      await Share.shareXFiles([XFile(file.path)], text: entry.name);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Gagal share file: $e')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final entry = _activeEntry;
    final total = widget.mediaEntries.length;
    final activeKey = _entryCacheKey(entry);
    final isActiveLoading = entry.category == 'image' &&
        !_imageCache.containsKey(activeKey) &&
        !_imageErrors.containsKey(activeKey);

    return Scaffold(
      backgroundColor: CoreDeckTheme.charcoalBezelWell,
      body: Stack(
        fit: StackFit.expand,
        children: [
          Positioned.fill(
            child: PageView.builder(
              controller: _pageController,
              physics: _isZoomed
                  ? const NeverScrollableScrollPhysics()
                  : const BouncingScrollPhysics(),
              itemCount: total,
              onPageChanged: (idx) {
                setState(() {
                  _currentIndex = idx;
                  _isZoomed = false;
                });
                _seedSyncCacheAround(idx);
                unawaited(_scheduleActiveAndNeighbors(idx));
              },
              itemBuilder: (ctx, idx) {
                final item = widget.mediaEntries[idx];
                if (item.category == 'video') {
                  return _VideoGalleryPage(
                    entry: item,
                    service: widget.service,
                    rootId: widget.rootId,
                    launching: _launchingVideo,
                    onTapBackground: () =>
                        setState(() => _showChrome = !_showChrome),
                    onPlayTapDown: () => widget.service.prefetchVideoHls(item),
                    onPlay: () => _playVideoEntry(item),
                  );
                }

                final key = _entryCacheKey(item);
                final bytes = _imageCache[key] ??
                    widget.service.getCachedPhotoPreviewSync(
                      root: widget.rootId,
                      path: item.relativePath,
                      modifiedAtUtc: item.modifiedAtUtc,
                    );
                final err = _imageErrors[key];
                final thumb = widget.service.getCachedBrowseThumbnail(
                  widget.rootId,
                  item.relativePath,
                );

                return _ZoomablePhotoPage(
                  key: ValueKey('photo|$key'),
                  bytes: bytes,
                  placeholderThumb: thumb,
                  errorText: err,
                  onTap: () => setState(() => _showChrome = !_showChrome),
                  onRetry: () {
                    setState(() => _imageErrors.remove(key));
                    unawaited(_ensureImageLoaded(item));
                  },
                  onZoomChanged: (zoomed) {
                    if (idx == _currentIndex && zoomed != _isZoomed && mounted) {
                      setState(() => _isZoomed = zoomed);
                    }
                  },
                );
              },
            ),
          ),

          // Quiet top loading hairline (never blocks photo center with a spinner!)
          if (isActiveLoading)
            const Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: SafeArea(
                bottom: false,
                child: LinearProgressIndicator(
                  minHeight: 2,
                  color: CoreDeckTheme.charcoalAccent,
                  backgroundColor: Colors.transparent,
                ),
              ),
            ),

          // Top Chrome (Solid Warm Charcoal Matte feathered curtain, zero BackdropFilter)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              ignoring: !_showChrome,
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 180),
                curve: const Cubic(0.23, 1.0, 0.32, 1.0),
                opacity: _showChrome ? 1.0 : 0.0,
                child: Container(
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Color(0xEE151413),
                        Color(0xB81C1B1A),
                        Color(0x001C1B1A),
                      ],
                      stops: [0.0, 0.68, 1.0],
                    ),
                  ),
                  child: SafeArea(
                    bottom: false,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 8,
                      ),
                      child: Row(
                        children: [
                          IconButton(
                            tooltip: 'Kembali',
                            color: CoreDeckTheme.charcoalText,
                            icon: const Icon(Icons.arrow_back_rounded),
                            onPressed: () => Navigator.of(context).pop(),
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  entry.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: CoreDeckTheme.charcoalText,
                                    fontSize: 14.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Row(
                                  children: [
                                    Text(
                                      '${_currentIndex + 1} / $total',
                                      style: const TextStyle(
                                        color: CoreDeckTheme.charcoalAccent,
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w600,
                                        fontFeatures: [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Text(
                                      entry.formattedSize,
                                      style: const TextStyle(
                                        color: CoreDeckTheme.charcoalMuted,
                                        fontSize: 11.5,
                                        fontFeatures: [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                          if (entry.category == 'image')
                            IconButton(
                              tooltip: 'Simpan ke Galeri',
                              color: CoreDeckTheme.charcoalText,
                              onPressed: _saving ? null : _saveCurrentImage,
                              icon: _saving
                                  ? const SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: CoreDeckTheme.charcoalAccent,
                                      ),
                                    )
                                  : const Icon(Icons.save_alt_rounded),
                            ),
                          IconButton(
                            tooltip: 'Download',
                            color: CoreDeckTheme.charcoalText,
                            onPressed: _downloadCurrent,
                            icon: const Icon(Icons.download_rounded),
                          ),
                          IconButton(
                            tooltip: 'Share',
                            color: CoreDeckTheme.charcoalText,
                            onPressed: _shareCurrent,
                            icon: const Icon(Icons.share_rounded),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),

          // Bottom Action Bar (Warm Charcoal Matte + Double-Bezel + Champagne Amber)
          Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              ignoring: !_showChrome,
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 180),
                curve: const Cubic(0.23, 1.0, 0.32, 1.0),
                opacity: _showChrome ? 1.0 : 0.0,
                child: Container(
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.bottomCenter,
                      end: Alignment.topCenter,
                      colors: [
                        Color(0xF2151413),
                        Color(0xBA1C1B1A),
                        Color(0x001C1B1A),
                      ],
                      stops: [0.0, 0.70, 1.0],
                    ),
                  ),
                  child: SafeArea(
                    top: false,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                      child: Row(
                        children: [
                          if (entry.category == 'video')
                            Expanded(
                              child: FilledButton.icon(
                                style: FilledButton.styleFrom(
                                  backgroundColor: CoreDeckTheme.charcoalAccent,
                                  foregroundColor: CoreDeckTheme.charcoalBg,
                                  minimumSize: const Size(0, 44),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(13),
                                  ),
                                ),
                                onPressed: _launchingVideo
                                    ? null
                                    : () => _playVideoEntry(entry),
                                icon: const Icon(
                                  Icons.play_arrow_rounded,
                                  size: 20,
                                ),
                                label: Text(
                                  _launchingVideo
                                      ? 'Membuka...'
                                      : 'Putar Stream',
                                ),
                              ),
                            )
                          else
                            Expanded(
                              child: FilledButton.icon(
                                style: FilledButton.styleFrom(
                                  backgroundColor: CoreDeckTheme.charcoalAccent,
                                  foregroundColor: CoreDeckTheme.charcoalBg,
                                  minimumSize: const Size(0, 44),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(13),
                                  ),
                                ),
                                onPressed: _saving ? null : _saveCurrentImage,
                                icon: const Icon(
                                  Icons.photo_library_outlined,
                                  size: 18,
                                ),
                                label: Text(
                                  _saving ? 'Menyimpan...' : 'Save to Gallery',
                                ),
                              ),
                            ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: TactilePress(
                              onTap: _shareCurrent,
                              pressedScale: 0.97,
                              haptic: TactileHaptic.none,
                              child: GlassSurface(
                                enableBlur: false,
                                showShadow: false,
                                borderRadius: BorderRadius.circular(14),
                                tintColor: CoreDeckTheme.charcoalSurface,
                                borderColor: CoreDeckTheme.charcoalBorder,
                                child: const SizedBox(
                                  height: 40,
                                  child: Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      Icon(
                                        Icons.share_rounded,
                                        size: 17,
                                        color: CoreDeckTheme.charcoalText,
                                      ),
                                      SizedBox(width: 8),
                                      Text(
                                        'Share',
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w600,
                                          color: CoreDeckTheme.charcoalText,
                                        ),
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
          ),
        ],
      ),
    );
  }
}

class _ZoomablePhotoPage extends StatefulWidget {
  final Uint8List? bytes;
  final Uint8List? placeholderThumb;
  final String? errorText;
  final VoidCallback onTap;
  final VoidCallback onRetry;
  final ValueChanged<bool> onZoomChanged;

  const _ZoomablePhotoPage({
    super.key,
    required this.bytes,
    required this.placeholderThumb,
    required this.errorText,
    required this.onTap,
    required this.onRetry,
    required this.onZoomChanged,
  });

  @override
  State<_ZoomablePhotoPage> createState() => _ZoomablePhotoPageState();
}

class _ZoomablePhotoPageState extends State<_ZoomablePhotoPage> {
  final TransformationController _ctrl = TransformationController();
  Offset _doubleTapPos = Offset.zero;
  late bool _crispVisible;
  late bool _placeholderHidden;

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(_onMatrixChanged);
    final alreadyLoaded = widget.bytes != null;
    _crispVisible = alreadyLoaded;
    _placeholderHidden = alreadyLoaded;
  }

  @override
  void didUpdateWidget(covariant _ZoomablePhotoPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.bytes == null && widget.bytes != null) {
      _crispVisible = false;
      _placeholderHidden = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.bytes != null) {
          setState(() => _crispVisible = true);
        }
      });
    } else if (widget.bytes == null && oldWidget.bytes != null) {
      _crispVisible = false;
      _placeholderHidden = false;
    }
  }

  @override
  void dispose() {
    _ctrl.removeListener(_onMatrixChanged);
    _ctrl.dispose();
    super.dispose();
  }

  void _onMatrixChanged() {
    final scale = _ctrl.value.getMaxScaleOnAxis();
    widget.onZoomChanged(scale > 1.05);
  }

  void _handleDoubleTap(Size viewport) {
    if (widget.bytes == null) return;
    HapticFeedback.lightImpact();
    final cur = _ctrl.value.getMaxScaleOnAxis();
    if (cur > 1.15) {
      _ctrl.value = Matrix4.identity();
      widget.onZoomChanged(false);
      return;
    }
    const targetScale = 2.5;
    final dx = (viewport.width / 2.0 - _doubleTapPos.dx * targetScale)
        .clamp(viewport.width * (1.0 - targetScale), 0.0);
    final dy = (viewport.height / 2.0 - _doubleTapPos.dy * targetScale)
        .clamp(viewport.height * (1.0 - targetScale), 0.0);
    _ctrl.value = Matrix4.identity()
      ..translateByDouble(dx, dy, 0, 1)
      ..scaleByDouble(targetScale, targetScale, 1, 1);
    widget.onZoomChanged(true);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.errorText != null) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.broken_image_outlined,
                  size: 36,
                  color: CoreDeckTheme.charcoalMuted,
                ),
                const SizedBox(height: 10),
                Text(
                  widget.errorText!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: CoreDeckTheme.charcoalMuted,
                    fontSize: 12.5,
                  ),
                ),
                const SizedBox(height: 12),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: CoreDeckTheme.charcoalAccent,
                    foregroundColor: CoreDeckTheme.charcoalBg,
                  ),
                  onPressed: widget.onRetry,
                  icon: const Icon(Icons.refresh_rounded, size: 17),
                  label: const Text('Muat Ulang'),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final logicalWidth = MediaQuery.sizeOf(context).width;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final decodeCacheWidth = (logicalWidth * dpr).round().clamp(1080, 2160);
    final hasCrispPreview = widget.bytes != null;

    return LayoutBuilder(
      builder: (context, constraints) {
        final viewport = Size(constraints.maxWidth, constraints.maxHeight);
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          onDoubleTapDown: (d) => _doubleTapPos = d.localPosition,
          onDoubleTap: () => _handleDoubleTap(viewport),
          child: InteractiveViewer(
            transformationController: _ctrl,
            minScale: 1.0,
            maxScale: 6.0,
            clipBehavior: Clip.none,
            boundaryMargin: EdgeInsets.zero,
            child: SizedBox(
              width: viewport.width,
              height: viewport.height,
              child: Stack(
                fit: StackFit.expand,
                alignment: Alignment.center,
                children: [
                  // Instant Blur-Up Thumbnail (no blocking spinner overlay!)
                  // Remains underneath during 180ms crossfade, then unmounts to 0 GPU cost.
                  if (!_placeholderHidden && widget.placeholderThumb != null)
                    ImageFiltered(
                      imageFilter: ImageFilter.blur(
                        sigmaX: 7.0,
                        sigmaY: 7.0,
                        tileMode: TileMode.decal,
                      ),
                      child: Image.memory(
                        widget.placeholderThumb!,
                        fit: BoxFit.contain,
                        width: viewport.width,
                        height: viewport.height,
                        filterQuality: FilterQuality.medium,
                        gaplessPlayback: true,
                      ),
                    )
                  else if (!hasCrispPreview)
                    const ColoredBox(color: CoreDeckTheme.charcoalBezelWell),

                  // Crisp preview crossfades cleanly over the blur-up thumbnail
                  // (0ms instant when already cached on initState!)
                  if (hasCrispPreview)
                    AnimatedOpacity(
                      duration: const Duration(milliseconds: 180),
                      curve: const Cubic(0.23, 1.0, 0.32, 1.0),
                      opacity: _crispVisible ? 1.0 : 0.0,
                      onEnd: () {
                        if (mounted && _crispVisible && !_placeholderHidden) {
                          setState(() => _placeholderHidden = true);
                        }
                      },
                      child: Image.memory(
                        widget.bytes!,
                        fit: BoxFit.contain,
                        width: viewport.width,
                        height: viewport.height,
                        cacheWidth: decodeCacheWidth,
                        gaplessPlayback: true,
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _VideoGalleryPage extends StatefulWidget {
  final BrowseFileEntry entry;
  final ClipDropService service;
  final String rootId;
  final bool launching;
  final VoidCallback onTapBackground;
  final VoidCallback onPlayTapDown;
  final VoidCallback onPlay;

  const _VideoGalleryPage({
    required this.entry,
    required this.service,
    required this.rootId,
    required this.launching,
    required this.onTapBackground,
    required this.onPlayTapDown,
    required this.onPlay,
  });

  @override
  State<_VideoGalleryPage> createState() => _VideoGalleryPageState();
}

class _VideoGalleryPageState extends State<_VideoGalleryPage> {
  Uint8List? _thumb;

  @override
  void initState() {
    super.initState();
    _thumb = widget.service
        .getCachedBrowseThumbnail(widget.rootId, widget.entry.relativePath);
    if (_thumb == null) {
      widget.service
          .fetchBrowseThumbnailBytes(
        root: widget.rootId,
        path: widget.entry.relativePath,
        size: 320,
      )
          .then((bytes) {
        if (mounted && bytes != null) setState(() => _thumb = bytes);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onTapBackground,
      child: Stack(
        fit: StackFit.expand,
        alignment: Alignment.center,
        children: [
          if (_thumb != null)
            Positioned.fill(
              child: Opacity(
                opacity: 0.52,
                child: Image.memory(
                  _thumb!,
                  fit: BoxFit.contain,
                  cacheWidth: 320,
                  gaplessPlayback: true,
                ),
              ),
            ),
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                GestureDetector(
                  onTapDown: (_) => widget.onPlayTapDown(),
                  onTap: widget.launching ? null : widget.onPlay,
                  child: Container(
                    width: 78,
                    height: 78,
                    padding: const EdgeInsets.all(3),
                    decoration: BoxDecoration(
                      color: CoreDeckTheme.charcoalBezelWell,
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: CoreDeckTheme.charcoalAccent,
                        width: 1.2,
                      ),
                    ),
                    child: Container(
                      decoration: const BoxDecoration(
                        color: CoreDeckTheme.charcoalSurface,
                        shape: BoxShape.circle,
                      ),
                      alignment: Alignment.center,
                      child: widget.launching
                          ? const SizedBox(
                              width: 24,
                              height: 24,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.4,
                                color: CoreDeckTheme.charcoalAccent,
                              ),
                            )
                          : const Icon(
                              Icons.play_arrow_rounded,
                              size: 40,
                              color: CoreDeckTheme.charcoalAccent,
                            ),
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 28),
                  child: Text(
                    widget.entry.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: CoreDeckTheme.charcoalText,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  widget.entry.formattedSize,
                  style: const TextStyle(
                    color: CoreDeckTheme.charcoalMuted,
                    fontSize: 12,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
