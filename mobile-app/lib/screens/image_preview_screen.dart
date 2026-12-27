import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../core/native_media_bridge.dart';

/// True fullscreen gallery-style image viewer:
/// - Full edge-to-edge InteractiveViewer (zero top/bottom clipping bars when zoomed).
/// - Double-tap toggles 2.5x zoom centered on tap point <-> 1.0x.
/// - Single-tap toggles translucent top/bottom chrome like a native phone gallery.
class ImagePreviewScreen extends StatefulWidget {
  final Uint8List imageBytes;
  final String title;
  final String filePrefix;

  const ImagePreviewScreen({
    super.key,
    required this.imageBytes,
    required this.title,
    this.filePrefix = 'CoreDeck',
  });

  @override
  State<ImagePreviewScreen> createState() => _ImagePreviewScreenState();
}

class _ImagePreviewScreenState extends State<ImagePreviewScreen> {
  final TransformationController _transformCtrl = TransformationController();
  bool _saving = false;
  bool _showChrome = true;
  Offset _doubleTapDownPos = Offset.zero;

  @override
  void initState() {
    super.initState();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  @override
  void dispose() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _transformCtrl.dispose();
    super.dispose();
  }

  void _handleDoubleTap(Size viewport) {
    HapticFeedback.lightImpact();
    final curScale = _transformCtrl.value.getMaxScaleOnAxis();
    if (curScale > 1.15) {
      setState(() => _transformCtrl.value = Matrix4.identity());
      return;
    }

    const targetScale = 2.5;
    final dx = (viewport.width / 2.0 - _doubleTapDownPos.dx * targetScale)
        .clamp(viewport.width * (1.0 - targetScale), 0.0);
    final dy = (viewport.height / 2.0 - _doubleTapDownPos.dy * targetScale)
        .clamp(viewport.height * (1.0 - targetScale), 0.0);

    setState(() {
      _transformCtrl.value = Matrix4.identity()
        ..translateByDouble(dx, dy, 0, 1)
        ..scaleByDouble(targetScale, targetScale, 1, 1);
    });
  }

  Future<void> _saveToGallery() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      HapticFeedback.lightImpact();
      final name = '${widget.filePrefix}_${DateTime.now().millisecondsSinceEpoch}.jpg';
      final savedPath = await NativeMediaBridge.saveJpegToGallery(
        bytes: widget.imageBytes,
        fileName: name,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Tersimpan di Galeri ($savedPath)')),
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

  Future<void> _shareImage() async {
    try {
      HapticFeedback.selectionClick();
      final dir = await getTemporaryDirectory();
      final file = File(
        '${dir.path}/${widget.filePrefix}_${DateTime.now().millisecondsSinceEpoch}.jpg',
      );
      await file.writeAsBytes(widget.imageBytes, flush: true);
      await Share.shareXFiles([XFile(file.path)], text: widget.title);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Gagal share gambar: $e')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: LayoutBuilder(
        builder: (context, constraints) {
          final viewport = Size(constraints.maxWidth, constraints.maxHeight);
          return Stack(
            fit: StackFit.expand,
            children: [
              // True edge-to-edge full-screen InteractiveViewer (fills entire screen!)
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() => _showChrome = !_showChrome),
                  onDoubleTapDown: (d) => _doubleTapDownPos = d.localPosition,
                  onDoubleTap: () => _handleDoubleTap(viewport),
                  child: InteractiveViewer(
                    transformationController: _transformCtrl,
                    minScale: 1.0,
                    maxScale: 6.0,
                    clipBehavior: Clip.none,
                    boundaryMargin: EdgeInsets.zero,
                    child: SizedBox(
                      width: viewport.width,
                      height: viewport.height,
                      child: Image.memory(
                        widget.imageBytes,
                        fit: BoxFit.contain,
                        width: viewport.width,
                        height: viewport.height,
                      ),
                    ),
                  ),
                ),
              ),

              // Floating Top Bar (fades out on tap for pure fullscreen gallery viewing)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: IgnorePointer(
                  ignoring: !_showChrome,
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 200),
                    opacity: _showChrome ? 1.0 : 0.0,
                    child: Container(
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Color(0xCC000000), Color(0x00000000)],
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
                                child: Text(
                                  widget.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 16,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              IconButton(
                                tooltip: 'Simpan ke Galeri',
                                color: Colors.white,
                                onPressed: _saving ? null : _saveToGallery,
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
                                tooltip: 'Share',
                                color: Colors.white,
                                onPressed: _shareImage,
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

              // Floating Bottom Action Bar
              Positioned(
                bottom: 0,
                left: 0,
                right: 0,
                child: IgnorePointer(
                  ignoring: !_showChrome,
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 200),
                    opacity: _showChrome ? 1.0 : 0.0,
                    child: Container(
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.bottomCenter,
                          end: Alignment.topCenter,
                          colors: [Color(0xCC000000), Color(0x00000000)],
                        ),
                      ),
                      child: SafeArea(
                        top: false,
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                          child: Row(
                            children: [
                              Expanded(
                                child: FilledButton.icon(
                                  onPressed: _saving ? null : _saveToGallery,
                                  icon: const Icon(Icons.photo_library_outlined, size: 18),
                                  label: Text(_saving ? 'Menyimpan...' : 'Save to Gallery'),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: OutlinedButton.icon(
                                  style: OutlinedButton.styleFrom(
                                    backgroundColor: Colors.black.withValues(alpha: 0.55),
                                    foregroundColor: Colors.white,
                                    side: BorderSide(
                                      color: Colors.white.withValues(alpha: 0.28),
                                    ),
                                  ),
                                  onPressed: _shareImage,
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
          );
        },
      ),
    );
  }
}
