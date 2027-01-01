import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/clipdrop_service.dart';
import '../../core/download_manager.dart';
import '../../core/native_media_bridge.dart';

/// Fullscreen swipe gallery (PageView.builder) for photos & videos inside a Browse PC folder.
/// - Swipes left/right smoothly between adjacent photos and videos.
/// - Automatically locks PageView swipe while a photo is zoomed in (> 1.05x).
/// - Double-tap zooms 2.5x <-> 1.0x; single-tap toggles translucent chrome.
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
  late final PageController _pageController;
  final Map<String, Uint8List> _imageCache = {};
  final Map<String, String> _imageErrors = {};
  final Set<String> _loadingPaths = {};

  late int _currentIndex;
  bool _showChrome = true;
  bool _isZoomed = false;
  bool _saving = false;
  bool _launchingVideo = false;

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.initialIndex.clamp(0, widget.mediaEntries.length - 1);
    _pageController = PageController(initialPage: _currentIndex);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    _preloadAround(_currentIndex);
  }

  @override
  void dispose() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _pageController.dispose();
    super.dispose();
  }

  BrowseFileEntry get _activeEntry => widget.mediaEntries[_currentIndex];

  void _preloadAround(int index) {
    for (final idx in [index, index + 1, index - 1]) {
      if (idx < 0 || idx >= widget.mediaEntries.length) continue;
      final item = widget.mediaEntries[idx];
      if (item.category == 'image') {
        _ensureImageLoaded(item);
      }
    }
  }

  Future<void> _ensureImageLoaded(BrowseFileEntry entry) async {
    final key = entry.relativePath;
    if (_imageCache.containsKey(key) || _loadingPaths.contains(key)) return;
    _loadingPaths.add(key);
    try {
      final bytes = await widget.service.fetchBrowseImagePreviewBytes(
        root: widget.rootId,
        path: key,
        maxWidth: 1920,
      );
      if (!mounted) return;
      // Keep memory tidy when swiping through large folders
      if (_imageCache.length >= 12) {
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
      _loadingPaths.remove(key);
    }
  }

  Future<void> _playVideoEntry(BrowseFileEntry entry) async {
    if (_launchingVideo) return;
    HapticFeedback.lightImpact();
    setState(() => _launchingVideo = true);
    try {
      final cachedThumb = widget.service.getCachedBrowseThumbnail(widget.rootId, entry.relativePath);
      final immediateUrl = widget.service.resolveImmediateVideoStreamUrl(entry);
      final ok = await NativeMediaBridge.openVideoStream(
        url: immediateUrl ?? '',
        title: entry.name,
        thumbnailBytes: cachedThumb,
      );
      if (!ok) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Gagal membuka player video.')),
          );
        }
        return;
      }
      if (immediateUrl == null) {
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
            content: Text('Tersimpan di ${DownloadManager.instance.shortFolderName}'),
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
      // Always share the original full-resolution file (never the downscaled gallery preview)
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

    return Scaffold(
      backgroundColor: Colors.black,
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
                _preloadAround(idx);
              },
              itemBuilder: (ctx, idx) {
                final item = widget.mediaEntries[idx];
                if (item.category == 'video') {
                  return _VideoGalleryPage(
                    entry: item,
                    service: widget.service,
                    rootId: widget.rootId,
                    launching: _launchingVideo,
                    onTapBackground: () => setState(() => _showChrome = !_showChrome),
                    onPlay: () => _playVideoEntry(item),
                  );
                }

                final bytes = _imageCache[item.relativePath];
                final err = _imageErrors[item.relativePath];
                final thumb = widget.service.getCachedBrowseThumbnail(
                  widget.rootId,
                  item.relativePath,
                );
                if (bytes == null && err == null) {
                  _ensureImageLoaded(item);
                }
                return _ZoomablePhotoPage(
                  bytes: bytes,
                  placeholderThumb: thumb,
                  errorText: err,
                  onTap: () => setState(() => _showChrome = !_showChrome),
                  onZoomChanged: (zoomed) {
                    if (idx == _currentIndex && zoomed != _isZoomed && mounted) {
                      setState(() => _isZoomed = zoomed);
                    }
                  },
                );
              },
            ),
          ),

          // Top Chrome
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              ignoring: !_showChrome,
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 180),
                opacity: _showChrome ? 1.0 : 0.0,
                child: Container(
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Color(0xD0000000), Color(0x00000000)],
                    ),
                  ),
                  child: SafeArea(
                    bottom: false,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                      child: Row(
                        children: [
                          IconButton(
                            tooltip: 'Kembali',
                            color: Colors.white,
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
                                    color: Colors.white,
                                    fontSize: 15,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                Text(
                                  '${_currentIndex + 1} / $total · ${entry.formattedSize}',
                                  style: const TextStyle(color: Colors.white70, fontSize: 11.5),
                                ),
                              ],
                            ),
                          ),
                          if (entry.category == 'image')
                            IconButton(
                              tooltip: 'Simpan ke Galeri',
                              color: Colors.white,
                              onPressed: _saving ? null : _saveCurrentImage,
                              icon: _saving
                                  ? const SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: Colors.white,
                                      ),
                                    )
                                  : const Icon(Icons.save_alt_rounded),
                            ),
                          IconButton(
                            tooltip: 'Download',
                            color: Colors.white,
                            onPressed: _downloadCurrent,
                            icon: const Icon(Icons.download_rounded),
                          ),
                          IconButton(
                            tooltip: 'Share',
                            color: Colors.white,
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

          // Bottom Action Bar
          Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              ignoring: !_showChrome,
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 180),
                opacity: _showChrome ? 1.0 : 0.0,
                child: Container(
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.bottomCenter,
                      end: Alignment.topCenter,
                      colors: [Color(0xD0000000), Color(0x00000000)],
                    ),
                  ),
                  child: SafeArea(
                    top: false,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                      child: Row(
                        children: [
                          if (entry.category == 'video')
                            Expanded(
                              child: FilledButton.icon(
                                onPressed: _launchingVideo ? null : () => _playVideoEntry(entry),
                                icon: const Icon(Icons.play_arrow_rounded, size: 20),
                                label: Text(_launchingVideo ? 'Membuka...' : 'Putar Stream'),
                              ),
                            )
                          else
                            Expanded(
                              child: FilledButton.icon(
                                onPressed: _saving ? null : _saveCurrentImage,
                                icon: const Icon(Icons.photo_library_outlined, size: 18),
                                label: Text(_saving ? 'Menyimpan...' : 'Save to Gallery'),
                              ),
                            ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                backgroundColor: const Color(0xFF262523),
                                foregroundColor: const Color(0xFFEDE6DA),
                                side: const BorderSide(color: Color(0xFF3A3835)),
                              ),
                              onPressed: _shareCurrent,
                              icon: const Icon(Icons.share_rounded, size: 18),
                              label: const Text('Share'),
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
  final ValueChanged<bool> onZoomChanged;

  const _ZoomablePhotoPage({
    required this.bytes,
    required this.placeholderThumb,
    required this.errorText,
    required this.onTap,
    required this.onZoomChanged,
  });

  @override
  State<_ZoomablePhotoPage> createState() => _ZoomablePhotoPageState();
}

class _ZoomablePhotoPageState extends State<_ZoomablePhotoPage> {
  final TransformationController _ctrl = TransformationController();
  Offset _doubleTapPos = Offset.zero;

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(_onMatrixChanged);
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
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(widget.errorText!, style: const TextStyle(color: Colors.white70)),
        ),
      );
    }

    if (widget.bytes == null) {
      return Stack(
        alignment: Alignment.center,
        children: [
          if (widget.placeholderThumb != null)
            Opacity(
              opacity: 0.45,
              child: Image.memory(
                widget.placeholderThumb!,
                fit: BoxFit.contain,
                gaplessPlayback: true,
              ),
            ),
          const CircularProgressIndicator(color: Colors.white),
        ],
      );
    }

    final logicalWidth = MediaQuery.sizeOf(context).width;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final decodeCacheWidth = (logicalWidth * dpr).round().clamp(1080, 2160);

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
              child: Image.memory(
                widget.bytes!,
                fit: BoxFit.contain,
                width: viewport.width,
                height: viewport.height,
                cacheWidth: decodeCacheWidth,
                gaplessPlayback: true,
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
  final VoidCallback onPlay;

  const _VideoGalleryPage({
    required this.entry,
    required this.service,
    required this.rootId,
    required this.launching,
    required this.onTapBackground,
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
    _thumb = widget.service.getCachedBrowseThumbnail(widget.rootId, widget.entry.relativePath);
    if (_thumb == null) {
      widget.service
          .fetchBrowseThumbnailBytes(root: widget.rootId, path: widget.entry.relativePath, size: 240)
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
                opacity: 0.55,
                child: Image.memory(
                  _thumb!,
                  fit: BoxFit.contain,
                  cacheWidth: 240,
                ),
              ),
            ),
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                GestureDetector(
                  onTap: widget.launching ? null : widget.onPlay,
                  child: Container(
                    width: 76,
                    height: 76,
                    padding: const EdgeInsets.all(2.5),
                    decoration: BoxDecoration(
                      color: const Color(0xFF151413),
                      shape: BoxShape.circle,
                      border: Border.all(color: const Color(0xFFD9A773), width: 1.2),
                    ),
                    child: Container(
                      decoration: const BoxDecoration(
                        color: Color(0xFF262523),
                        shape: BoxShape.circle,
                      ),
                      alignment: Alignment.center,
                      child: widget.launching
                          ? const SizedBox(
                              width: 24,
                              height: 24,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.4,
                                color: Color(0xFFD9A773),
                              ),
                            )
                          : const Icon(
                              Icons.play_arrow_rounded,
                              size: 40,
                              color: Color(0xFFD9A773),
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
                      color: Color(0xFFEDE6DA),
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  widget.entry.formattedSize,
                  style: const TextStyle(color: Color(0xFF8F887E), fontSize: 12),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
