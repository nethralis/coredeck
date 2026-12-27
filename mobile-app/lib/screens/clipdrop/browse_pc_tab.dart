import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/clipdrop_service.dart';
import '../../core/connection_manager.dart';
import '../../core/native_media_bridge.dart';
import '../image_preview_screen.dart';
import 'file_reader_screen.dart';

/// Whitelisted PC Folder Browser (`Downloads`, `Desktop`, `Documents`, `Pictures`, `CoreDeck`):
/// - Search bar + breadcrumb navigation
/// - HTTP Range streaming (`enableRangeProcessing: true`) for videos via native VideoStreamActivity
/// - Fullscreen pinch-zoom preview for images + Save to Gallery
/// - Clean document reader for `.pdf/.txt/.md/.json/.log/...`
/// - Download, Share, and Save to Gallery actions on every file
class BrowsePcTab extends StatefulWidget {
  final ConnectionManager connectionManager;
  final ClipDropService service;

  const BrowsePcTab({
    super.key,
    required this.connectionManager,
    required this.service,
  });

  @override
  State<BrowsePcTab> createState() => _BrowsePcTabState();
}

class _BrowsePcTabState extends State<BrowsePcTab> {
  final TextEditingController _searchCtrl = TextEditingController();
  Timer? _searchDebounce;

  List<BrowseRootItem> _roots = const [
    BrowseRootItem(id: 'downloads', label: 'Downloads', path: '', exists: true),
    BrowseRootItem(id: 'desktop', label: 'Desktop', path: '', exists: true),
    BrowseRootItem(id: 'documents', label: 'Documents', path: '', exists: true),
    BrowseRootItem(id: 'pictures', label: 'Pictures', path: '', exists: true),
    BrowseRootItem(id: 'coredeck', label: 'CoreDeck', path: '', exists: true),
  ];

  String _activeRoot = 'downloads';
  String _currentPath = '';
  String _query = '';
  List<BrowseFileEntry> _entries = const [];
  bool _loading = false;
  bool _busyFile = false;
  String? _error;
  bool _initializedOnline = false;

  @override
  void initState() {
    super.initState();
    widget.connectionManager.addListener(_onConnChanged);
    if (widget.connectionManager.status.isOnline) {
      _initBrowse();
    }
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchCtrl.dispose();
    widget.connectionManager.removeListener(_onConnChanged);
    super.dispose();
  }

  void _onConnChanged() {
    if (widget.connectionManager.status.isOnline && !_initializedOnline) {
      _initBrowse();
    } else if (!widget.connectionManager.status.isOnline) {
      _initializedOnline = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _initBrowse() async {
    _initializedOnline = true;
    try {
      final fetchedRoots = await widget.service.listBrowseRoots();
      if (mounted && fetchedRoots.isNotEmpty) {
        setState(() => _roots = fetchedRoots);
      }
    } catch (_) {}
    await _loadFolder();
  }

  Future<void> _loadFolder() async {
    if (!widget.connectionManager.status.isOnline) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final res = await widget.service.browsePcFolder(
        root: _activeRoot,
        path: _currentPath,
        query: _query,
      );
      if (!mounted) return;
      setState(() {
        _currentPath = res.currentPath;
        _entries = res.entries;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Gagal memuat isi folder PC: $e';
        _loading = false;
      });
    }
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(milliseconds: 1800)),
    );
  }

  void _selectRoot(String rootId) {
    HapticFeedback.selectionClick();
    _searchCtrl.clear();
    setState(() {
      _activeRoot = rootId;
      _currentPath = '';
      _query = '';
    });
    _loadFolder();
  }

  void _goUpDirectory() {
    if (_currentPath.isEmpty) return;
    final idx = _currentPath.lastIndexOf('/');
    setState(() {
      _currentPath = idx > 0 ? _currentPath.substring(0, idx) : '';
    });
    _loadFolder();
  }

  void _onSearchChanged(String val) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 300), () {
      if (!mounted) return;
      setState(() => _query = val.trim());
      _loadFolder();
    });
  }

  Future<void> _openEntry(BrowseFileEntry entry) async {
    if (entry.isDirectory) {
      HapticFeedback.selectionClick();
      _searchCtrl.clear();
      setState(() {
        _currentPath = entry.relativePath;
        _query = '';
      });
      await _loadFolder();
      return;
    }

    if (_busyFile) return;
    HapticFeedback.lightImpact();

    // 1. Video -> HTTP Range Streaming without downloading the file!
    if (entry.category == 'video') {
      setState(() => _busyFile = true);
      try {
        final stream = await widget.service.createBrowseVideoStreamUrl(
          root: _activeRoot,
          path: entry.relativePath,
        );
        final ok = await NativeMediaBridge.openVideoStream(
          url: stream.streamUrl,
          title: stream.fileName,
        );
        if (!ok) {
          _snack('Gagal membuka player video.');
        }
      } catch (e) {
        _snack('Gagal memulai stream video: $e');
      } finally {
        if (mounted) setState(() => _busyFile = false);
      }
      return;
    }

    // 2. Image -> Fullscreen pinch-zoom preview with Save & Share
    if (entry.category == 'image') {
      if (entry.sizeBytes > 30 * 1024 * 1024) {
        _snack('Ukuran gambar terlalu besar (>30 MB), gunakan Download.');
        return;
      }
      setState(() => _busyFile = true);
      try {
        final bytes = await widget.service.fetchBrowseFileBytes(
          root: _activeRoot,
          path: entry.relativePath,
        );
        if (!mounted) return;
        await Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => ImagePreviewScreen(
              imageBytes: bytes,
              title: entry.name,
              filePrefix: 'CoreDeck_PC',
            ),
          ),
        );
      } catch (e) {
        _snack('Gagal memuat gambar: $e');
      } finally {
        if (mounted) setState(() => _busyFile = false);
      }
      return;
    }

    // 3. Document (.pdf / .txt / .md / .json / .log / ...) -> Clean Reader
    if (entry.category == 'document') {
      if (entry.sizeBytes > 20 * 1024 * 1024) {
        _snack('Ukuran dokumen >20 MB, gunakan Download.');
        return;
      }
      setState(() => _busyFile = true);
      try {
        final bytes = await widget.service.fetchBrowseFileBytes(
          root: _activeRoot,
          path: entry.relativePath,
        );
        if (!mounted) return;
        await Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => FileReaderScreen(
              fileName: entry.name,
              bytes: bytes,
              mimeType: entry.mimeType,
            ),
          ),
        );
      } catch (e) {
        _snack('Gagal membuka dokumen: $e');
      } finally {
        if (mounted) setState(() => _busyFile = false);
      }
      return;
    }

    // 4. Other files -> Download & Share sheet
    await _downloadOrShareEntry(entry, share: true);
  }

  Future<void> _downloadOrShareEntry(BrowseFileEntry entry, {required bool share}) async {
    if (_busyFile) return;
    setState(() => _busyFile = true);
    try {
      _snack(share ? 'Menyiapkan ${entry.name}...' : 'Mengunduh ${entry.name}...');
      final bytes = await widget.service.fetchBrowseFileBytes(
        root: _activeRoot,
        path: entry.relativePath,
        timeout: const Duration(seconds: 60),
      );
      final dir = share ? await getTemporaryDirectory() : await getApplicationDocumentsDirectory();
      final safeName = entry.name.replaceAll(RegExp(r'[/\\:*?"<>|]'), '_');
      final file = File('${dir.path}/$safeName');
      await file.writeAsBytes(bytes, flush: true);
      if (share) {
        await Share.shareXFiles([XFile(file.path)], text: entry.name);
      } else {
        _snack('Disimpan ke HP: ${file.path}');
      }
    } catch (e) {
      _snack('Gagal memproses file: $e');
    } finally {
      if (mounted) setState(() => _busyFile = false);
    }
  }

  Future<void> _saveImageEntryToGallery(BrowseFileEntry entry) async {
    if (_busyFile) return;
    setState(() => _busyFile = true);
    try {
      final bytes = await widget.service.fetchBrowseFileBytes(
        root: _activeRoot,
        path: entry.relativePath,
      );
      final saved = await NativeMediaBridge.saveJpegToGallery(
        bytes: bytes,
        fileName: entry.name,
      );
      _snack('Disimpan ke Galeri ($saved)');
    } catch (e) {
      _snack('Gagal simpan ke Galeri: $e');
    } finally {
      if (mounted) setState(() => _busyFile = false);
    }
  }

  IconData _iconForEntry(BrowseFileEntry e) {
    if (e.isDirectory) return Icons.folder_rounded;
    return switch (e.category) {
      'video' => Icons.play_circle_outline_rounded,
      'image' => Icons.image_outlined,
      'document' => e.name.toLowerCase().endsWith('.pdf')
          ? Icons.picture_as_pdf_outlined
          : Icons.description_outlined,
      'audio' => Icons.audiotrack_rounded,
      'archive' => Icons.folder_zip_outlined,
      _ => Icons.insert_drive_file_outlined,
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final muted = theme.colorScheme.secondary;
    final online = widget.connectionManager.status.isOnline;

    if (!online) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            'Hubungkan HP ke laptop (USB atau LAN) untuk menjelajahi folder PC.',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: muted),
          ),
        ),
      );
    }

    return Column(
      children: [
        // Whitelisted root chips
        SizedBox(
          height: 44,
          child: ListView.separated(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            scrollDirection: Axis.horizontal,
            itemCount: _roots.length,
            separatorBuilder: (_, __) => const SizedBox(width: 6),
            itemBuilder: (_, i) {
              final r = _roots[i];
              final selected = r.id == _activeRoot;
              return ChoiceChip(
                label: Text(
                  r.label,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  ),
                ),
                selected: selected,
                onSelected: (_) => _selectRoot(r.id),
                visualDensity: VisualDensity.compact,
              );
            },
          ),
        ),

        // Search bar + Breadcrumb row
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
          child: Row(
            children: [
              if (_currentPath.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: IconButton.outlined(
                    tooltip: 'Folder Sebelumnya',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.arrow_upward_rounded, size: 18),
                    onPressed: _goUpDirectory,
                  ),
                ),
              Expanded(
                child: TextField(
                  controller: _searchCtrl,
                  onChanged: _onSearchChanged,
                  decoration: InputDecoration(
                    hintText: 'Cari file di $_activeRoot...',
                    prefixIcon: const Icon(Icons.search_rounded, size: 18),
                    suffixIcon: _searchCtrl.text.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.close_rounded, size: 17),
                            onPressed: () {
                              _searchCtrl.clear();
                              setState(() => _query = '');
                              _loadFolder();
                            },
                          )
                        : null,
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  ),
                ),
              ),
            ],
          ),
        ),

        if (_currentPath.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
            child: Row(
              children: [
                Icon(Icons.subdirectory_arrow_right_rounded, size: 14, color: muted),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    '$_activeRoot/$_currentPath',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, color: muted),
                  ),
                ),
              ],
            ),
          ),

        if (_busyFile) const LinearProgressIndicator(minHeight: 2),

        // File List
        Expanded(
          child: RefreshIndicator(
            onRefresh: _loadFolder,
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                    ? ListView(
                        padding: const EdgeInsets.all(20),
                        children: [
                          Text(_error!, style: TextStyle(color: theme.colorScheme.error, fontSize: 12.5)),
                        ],
                      )
                    : _entries.isEmpty
                        ? ListView(
                            padding: const EdgeInsets.all(24),
                            children: [
                              Center(
                                child: Text(
                                  _query.isNotEmpty
                                      ? 'Tidak ada file cocok dengan "$_query".'
                                      : 'Folder ini kosong.',
                                  style: TextStyle(fontSize: 13, color: muted),
                                ),
                              ),
                            ],
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                            itemCount: _entries.length,
                            separatorBuilder: (_, __) => const SizedBox(height: 6),
                            itemBuilder: (_, i) {
                              final item = _entries[i];
                              return Card(
                                margin: EdgeInsets.zero,
                                child: ListTile(
                                  dense: true,
                                  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
                                  leading: Container(
                                    width: 36,
                                    height: 36,
                                    decoration: BoxDecoration(
                                      color: (item.isDirectory || item.category == 'video'
                                              ? accent
                                              : muted)
                                          .withValues(alpha: 0.14),
                                      borderRadius: BorderRadius.circular(9),
                                    ),
                                    child: Icon(
                                      _iconForEntry(item),
                                      size: 19,
                                      color: item.isDirectory || item.category == 'video' ? accent : null,
                                    ),
                                  ),
                                  title: Text(
                                    item.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
                                  ),
                                  subtitle: Text(
                                    item.category == 'video'
                                        ? '${item.formattedSize} · Stream langsung'
                                        : item.formattedSize,
                                    style: TextStyle(fontSize: 11, color: muted),
                                  ),
                                  onTap: () => _openEntry(item),
                                  trailing: item.isDirectory
                                      ? Icon(Icons.chevron_right_rounded, size: 20, color: muted)
                                      : PopupMenuButton<String>(
                                          icon: Icon(Icons.more_vert_rounded, size: 18, color: muted),
                                          onSelected: (act) {
                                            if (act == 'download') {
                                              _downloadOrShareEntry(item, share: false);
                                            } else if (act == 'share') {
                                              _downloadOrShareEntry(item, share: true);
                                            } else if (act == 'gallery') {
                                              _saveImageEntryToGallery(item);
                                            }
                                          },
                                          itemBuilder: (_) => [
                                            const PopupMenuItem(
                                              value: 'download',
                                              child: Row(
                                                children: [
                                                  Icon(Icons.download_rounded, size: 17),
                                                  SizedBox(width: 8),
                                                  Text('Download'),
                                                ],
                                              ),
                                            ),
                                            const PopupMenuItem(
                                              value: 'share',
                                              child: Row(
                                                children: [
                                                  Icon(Icons.share_rounded, size: 17),
                                                  SizedBox(width: 8),
                                                  Text('Share'),
                                                ],
                                              ),
                                            ),
                                            if (item.category == 'image')
                                              const PopupMenuItem(
                                                value: 'gallery',
                                                child: Row(
                                                  children: [
                                                    Icon(Icons.photo_library_outlined, size: 17),
                                                    SizedBox(width: 8),
                                                    Text('Save to Gallery'),
                                                  ],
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
      ],
    );
  }
}
