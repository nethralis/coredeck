import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../widgets/glass_surface.dart';

/// Clean in-app document reader for `.txt`, `.md`, `.json`, `.log`, `.csv`, `.xml`, code, and `.pdf`
/// files opened from Files -> Browse PC.
class FileReaderScreen extends StatefulWidget {
  final String fileName;
  final Uint8List bytes;
  final String mimeType;

  const FileReaderScreen({
    super.key,
    required this.fileName,
    required this.bytes,
    required this.mimeType,
  });

  @override
  State<FileReaderScreen> createState() => _FileReaderScreenState();
}

class _FileReaderScreenState extends State<FileReaderScreen> {
  double _fontSize = 13.0;
  bool _wrapLines = true;
  bool _busy = false;

  bool get _isPdf =>
      widget.fileName.toLowerCase().endsWith('.pdf') ||
      widget.mimeType.toLowerCase().contains('pdf');

  bool get _isJson => widget.fileName.toLowerCase().endsWith('.json');

  String get _decodedText {
    if (_isPdf) return '';
    final raw = utf8.decode(widget.bytes, allowMalformed: true);
    if (_isJson) {
      try {
        final decoded = jsonDecode(raw);
        return const JsonEncoder.withIndent('  ').convert(decoded);
      } catch (_) {
        return raw;
      }
    }
    return raw;
  }

  String _formatSize(int b) {
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    return '${(b / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  Future<void> _downloadOrShare({required bool share}) async {
    setState(() => _busy = true);
    try {
      final dir = share ? await getTemporaryDirectory() : await getApplicationDocumentsDirectory();
      final safeName = widget.fileName.replaceAll(RegExp(r'[/\\:*?"<>|]'), '_');
      final file = File('${dir.path}/$safeName');
      await file.writeAsBytes(widget.bytes, flush: true);
      if (share) {
        await Share.shareXFiles([XFile(file.path)], text: widget.fileName);
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Disimpan ke HP: ${file.path}')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Gagal memproses file: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final text = _decodedText;

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.fileName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
            ),
            Text(
              _formatSize(widget.bytes.length),
              style: TextStyle(fontSize: 11, color: theme.colorScheme.secondary),
            ),
          ],
        ),
        actions: [
          if (!_isPdf) ...[
            IconButton(
              tooltip: 'Salin Semua Teks',
              icon: const Icon(Icons.copy_rounded, size: 19),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: text));
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('Teks disalin ke clipboard HP.')),
                );
              },
            ),
            IconButton(
              tooltip: _wrapLines ? 'Nonaktifkan Wrap' : 'Aktifkan Wrap',
              icon: Icon(_wrapLines ? Icons.wrap_text_rounded : Icons.notes_rounded, size: 19),
              onPressed: () => setState(() => _wrapLines = !_wrapLines),
            ),
          ],
          IconButton(
            tooltip: 'Simpan ke HP',
            icon: const Icon(Icons.download_rounded, size: 20),
            onPressed: _busy ? null : () => _downloadOrShare(share: false),
          ),
          IconButton(
            tooltip: 'Bagikan / Buka di App Lain',
            icon: const Icon(Icons.share_rounded, size: 19),
            onPressed: _busy ? null : () => _downloadOrShare(share: true),
          ),
        ],
      ),
      body: _isPdf
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 380),
                  child: GlassSurface(
                    enableBlur: false,
                    borderRadius: BorderRadius.circular(18),
                    padding: const EdgeInsets.all(20),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.picture_as_pdf_rounded, size: 48, color: accent),
                        const SizedBox(height: 12),
                        Text(
                          widget.fileName,
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'Dokumen PDF (${_formatSize(widget.bytes.length)}) siap dibuka dengan viewer PDF HP atau disimpan lokal.',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 12.5, color: theme.colorScheme.secondary),
                        ),
                        const SizedBox(height: 16),
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: _busy ? null : () => _downloadOrShare(share: false),
                                icon: const Icon(Icons.download_rounded, size: 17),
                                label: const Text('Download'),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: FilledButton.icon(
                                onPressed: _busy ? null : () => _downloadOrShare(share: true),
                                icon: const Icon(Icons.open_in_new_rounded, size: 17),
                                label: const Text('Buka / Share'),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            )
          : Column(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                  decoration: BoxDecoration(
                    color: theme.cardColor,
                    border: Border(bottom: BorderSide(color: theme.dividerColor)),
                  ),
                  child: Row(
                    children: [
                      Text(
                        'Ukuran Teks',
                        style: TextStyle(fontSize: 12, color: theme.colorScheme.secondary),
                      ),
                      const Spacer(),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.remove_rounded, size: 18),
                        onPressed: () => setState(() => _fontSize = (_fontSize - 1.5).clamp(10.0, 22.0)),
                      ),
                      Text(
                        '${_fontSize.round()}px',
                        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.add_rounded, size: 18),
                        onPressed: () => setState(() => _fontSize = (_fontSize + 1.5).clamp(10.0, 22.0)),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: Scrollbar(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(14),
                      child: _wrapLines
                          ? SelectableText(
                              text,
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: _fontSize,
                                height: 1.45,
                              ),
                            )
                          : SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: SelectableText(
                                text,
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: _fontSize,
                                  height: 1.45,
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
