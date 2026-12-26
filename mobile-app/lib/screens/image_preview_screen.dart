import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../core/native_media_bridge.dart';

/// Fullscreen pinch-to-zoom image viewer with Save to Gallery (MediaStore) and Share actions.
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

  @override
  void dispose() {
    _transformCtrl.dispose();
    super.dispose();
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
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(
          widget.title,
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        actions: [
          IconButton(
            tooltip: 'Simpan ke Galeri',
            onPressed: _saving ? null : _saveToGallery,
            icon: _saving
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                  )
                : const Icon(Icons.save_alt_rounded),
          ),
          IconButton(
            tooltip: 'Share',
            onPressed: _shareImage,
            icon: const Icon(Icons.share_rounded),
          ),
        ],
      ),
      body: GestureDetector(
        onDoubleTap: () {
          setState(() => _transformCtrl.value = Matrix4.identity());
        },
        child: Center(
          child: InteractiveViewer(
            transformationController: _transformCtrl,
            minScale: 1.0,
            maxScale: 5.0,
            child: Image.memory(
              widget.imageBytes,
              fit: BoxFit.contain,
            ),
          ),
        ),
      ),
      bottomNavigationBar: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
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
                    foregroundColor: Colors.white,
                    side: const BorderSide(color: Color(0xFF334155)),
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
    );
  }
}
