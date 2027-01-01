import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/clipdrop_service.dart';
import '../../core/connection_manager.dart';
import '../../core/download_manager.dart';
import '../../core/native_media_bridge.dart';
import '../../widgets/glass_dialog.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/tactile_press.dart';
import 'browse_gallery_screen.dart';
import 'file_reader_screen.dart';

/// Whitelisted PC Folder Browser (`Downloads`, `Desktop`, `Documents`, `Pictures`,
/// `Videos`, `Music`, `CoreDeck`):
/// - Search bar + breadcrumb navigation + compact live Downloads button
/// - HTTP Range streaming (`enableRangeProcessing: true`) for videos via native VideoStreamActivity
/// - Fullscreen pinch-zoom preview for images + Save to Gallery
/// - Clean document reader for `.pdf/.txt/.md/.json/.log/...`
/// - Streaming background DownloadManager + Share + Save to Gallery actions
class BrowsePcTab extends StatefulWidget {
  final ConnectionManager connectionManager;
  final ClipDropService service;
  final VoidCallback? onOpenDownloads;

  const BrowsePcTab({
    super.key,
    required this.connectionManager,
    required this.service,
    this.onOpenDownloads,
  });

  @override
  State<BrowsePcTab> createState() => _BrowsePcTabState();
}

class _BrowsePcTabState extends State<BrowsePcTab> {
  static const int _pageSize = 40;
  final TextEditingController _searchCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();
  final Map<String, ({String currentPath, List<BrowseFileEntry> entries, int totalCount, bool hasMore})>
      _folderCache = {};
  Timer? _searchDebounce;

  List<BrowseRootItem> _roots = const [
    BrowseRootItem(id: 'downloads', label: 'Downloads', path: '', exists: true),
    BrowseRootItem(id: 'desktop', label: 'Desktop', path: '', exists: true),
    BrowseRootItem(id: 'documents', label: 'Documents', path: '', exists: true),
    BrowseRootItem(id: 'pictures', label: 'Pictures', path: '', exists: true),
    BrowseRootItem(id: 'videos', label: 'Videos', path: '', exists: true),
    BrowseRootItem(id: 'music', label: 'Music', path: '', exists: true),
    BrowseRootItem(id: 'coredeck', label: 'CoreDeck', path: '', exists: true),
  ];

  String _activeRoot = 'downloads';
  String _currentPath = '';
  String _query = '';
  List<BrowseFileEntry> _entries = const [];
  int _totalCount = 0;
  bool _hasMore = false;
  bool _loading = false;
  bool _loadingMore = false;
  bool _busyFile = false;
  String? _error;
  bool _initializedOnline = false;

  @override
  void initState() {
    super.initState();
    _scrollCtrl.addListener(_onScroll);
    widget.connectionManager.addListener(_onConnChanged);
    if (widget.connectionManager.status.isOnline) {
      _initBrowse();
    }
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _scrollCtrl.removeListener(_onScroll);
    _scrollCtrl.dispose();
    _searchCtrl.dispose();
    widget.connectionManager.removeListener(_onConnChanged);
    super.dispose();
  }

  void _onScroll() {
    if (!_hasMore || _loadingMore || _loading) return;
    if (_scrollCtrl.position.pixels >= _scrollCtrl.position.maxScrollExtent - 320) {
      _loadMore();
    }
  }

  String get _cacheKey => '$_activeRoot|$_currentPath|$_query';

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

  Future<void> _loadFolder({bool forceRefresh = false}) async {
    if (!widget.connectionManager.status.isOnline) return;
    final key = _cacheKey;
    final cached = !forceRefresh ? _folderCache[key] : null;
    if (cached != null) {
      setState(() {
        _currentPath = cached.currentPath;
        _entries = cached.entries;
        _totalCount = cached.totalCount;
        _hasMore = cached.hasMore;
        _loading = false;
        _error = null;
      });
      return;
    }

    setState(() {
      _loading = true;
      _loadingMore = false;
      _error = null;
    });
    try {
      final res = await widget.service.browsePcFolder(
        root: _activeRoot,
        path: _currentPath,
        query: _query,
        offset: 0,
        limit: _pageSize,
        refresh: forceRefresh,
      );
      if (!mounted) return;
      _folderCache[key] = res;
      setState(() {
        _currentPath = res.currentPath;
        _entries = res.entries;
        _totalCount = res.totalCount;
        _hasMore = res.hasMore;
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

  Future<void> _loadMore() async {
    if (!_hasMore || _loadingMore || !widget.connectionManager.status.isOnline) return;
    setState(() => _loadingMore = true);
    try {
      final res = await widget.service.browsePcFolder(
        root: _activeRoot,
        path: _currentPath,
        query: _query,
        offset: _entries.length,
        limit: _pageSize,
      );
      if (!mounted) return;
      final merged = [..._entries, ...res.entries];
      _folderCache[_cacheKey] = (
        currentPath: res.currentPath,
        entries: merged,
        totalCount: res.totalCount,
        hasMore: res.hasMore,
      );
      setState(() {
        _entries = merged;
        _totalCount = res.totalCount;
        _hasMore = res.hasMore;
        _loadingMore = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loadingMore = false);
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

    // 1. Video -> Instant 0ms launch into Netflix-style native player with cached thumbnail placeholder
    // (zero extra pre-flight API round-trip when streamUrlPath is pre-minted by Windows Agent)
    if (entry.category == 'video') {
      await _launchVideoInstant(entry);
      return;
    }

    // 2. Photo -> Unified Swipe Gallery (PageView.builder across folder media)
    if (entry.category == 'image') {
      final mediaItems = _entries
          .where((e) => !e.isDirectory && (e.category == 'image' || e.category == 'video'))
          .toList();
      final startIdx = mediaItems.indexWhere((e) => e.relativePath == entry.relativePath);
      if (mediaItems.isNotEmpty && startIdx >= 0) {
        await Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => BrowseGalleryScreen(
              service: widget.service,
              rootId: _activeRoot,
              mediaEntries: mediaItems,
              initialIndex: startIdx,
            ),
          ),
        );
        return;
      }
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

  Future<void> _launchVideoInstant(BrowseFileEntry entry) async {
    final cachedThumb = widget.service.getCachedBrowseThumbnail(_activeRoot, entry.relativePath);
    final immediateUrl = widget.service.resolveImmediateVideoStreamUrl(entry);

    final launched = await NativeMediaBridge.openVideoStream(
      url: immediateUrl ?? '',
      title: entry.name,
      thumbnailBytes: cachedThumb,
    );
    if (!launched) {
      _snack('Gagal membuka player video.');
      return;
    }

    if (immediateUrl == null) {
      // Fallback for older agent without pre-minted streamUrlPath: player is already open with thumbnail.
      try {
        final stream = await widget.service.createBrowseVideoStreamUrl(
          root: _activeRoot,
          path: entry.relativePath,
        );
        await NativeMediaBridge.attachVideoStreamUrl(stream.streamUrl);
      } catch (e) {
        _snack('Gagal memulai stream video: $e');
      }
    }
  }

  Future<void> _startBackgroundDownload(BrowseFileEntry entry) async {
    HapticFeedback.lightImpact();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Mengunduh ${entry.name}...'),
        duration: const Duration(milliseconds: 2200),
        action: widget.onOpenDownloads != null
            ? SnackBarAction(
                label: 'Downloads',
                onPressed: widget.onOpenDownloads!,
              )
            : null,
      ),
    );
    try {
      final record = await DownloadManager.instance.downloadFile(
        connectionManager: widget.connectionManager,
        root: _activeRoot,
        relativePath: entry.relativePath,
        fileName: entry.name,
        expectedBytes: entry.sizeBytes,
        mimeType: entry.mimeType,
      );
      if (!mounted) return;
      if (record != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('${record.fileName} tersimpan di ${DownloadManager.instance.shortFolderName}'),
            duration: const Duration(milliseconds: 2400),
            action: widget.onOpenDownloads != null
                ? SnackBarAction(
                    label: 'Lihat',
                    onPressed: widget.onOpenDownloads!,
                  )
                : null,
          ),
        );
      } else {
        _snack('Gagal mengunduh ${entry.name}. Cek tab Downloads untuk detail.');
      }
    } catch (e) {
      _snack('Gagal mengunduh: $e');
    }
  }

  Future<void> _openEntryActionsSheet(BrowseFileEntry item) async {
    final action = await showGlassOptionsSheet<String>(
      context: context,
      title: item.name,
      subtitle: item.formattedSize,
      options: [
        const GlassOptionItem<String>(
          value: 'download',
          label: 'Download ke HP',
          subtitle: 'Simpan ke folder Downloads dengan progres live',
          icon: Icons.download_rounded,
        ),
        const GlassOptionItem<String>(
          value: 'share',
          label: 'Share / Buka di App Lain',
          icon: Icons.share_rounded,
        ),
        if (item.category == 'image')
          const GlassOptionItem<String>(
            value: 'gallery',
            label: 'Simpan ke Galeri',
            icon: Icons.photo_library_outlined,
          ),
      ],
    );
    if (!mounted || action == null) return;
    if (action == 'download') {
      unawaited(_startBackgroundDownload(item));
    } else if (action == 'share') {
      await _downloadOrShareEntry(item, share: true);
    } else if (action == 'gallery') {
      await _saveImageEntryToGallery(item);
    }
  }

  Future<void> _downloadOrShareEntry(BrowseFileEntry entry, {required bool share}) async {
    if (!share) {
      unawaited(_startBackgroundDownload(entry));
      return;
    }
    if (_busyFile) return;
    setState(() => _busyFile = true);
    try {
      _snack('Menyiapkan ${entry.name}...');
      final bytes = await widget.service.fetchBrowseFileBytes(
        root: _activeRoot,
        path: entry.relativePath,
        timeout: const Duration(seconds: 60),
      );
      final dir = await getTemporaryDirectory();
      final safeName = entry.name.replaceAll(RegExp(r'[/\\:*?"<>|]'), '_');
      final file = File('${dir.path}/$safeName');
      await file.writeAsBytes(bytes, flush: true);
      await Share.shareXFiles([XFile(file.path)], text: entry.name);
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

  IconData _iconForRoot(String rootId) {
    return switch (rootId.trim().toLowerCase()) {
      'videos' => Icons.video_library_outlined,
      'music' => Icons.library_music_outlined,
      'pictures' => Icons.photo_library_outlined,
      'documents' => Icons.description_outlined,
      'downloads' => Icons.download_outlined,
      'desktop' => Icons.desktop_windows_outlined,
      'coredeck' => Icons.hub_outlined,
      _ => Icons.folder_outlined,
    };
  }

  String get _activeRootLabel {
    for (final r in _roots) {
      if (r.id == _activeRoot) return r.label;
    }
    return _activeRoot;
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
        // Whitelisted root chips (crisp monochrome Material Icons, zero emoji)
        SizedBox(
          height: 46,
          child: ListView.separated(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            scrollDirection: Axis.horizontal,
            itemCount: _roots.length,
            separatorBuilder: (_, __) => const SizedBox(width: 8),
            itemBuilder: (_, i) {
              final r = _roots[i];
              final selected = r.id == _activeRoot;
              final isDark = theme.brightness == Brightness.dark;
              return TactilePress(
                onTap: () => _selectRoot(r.id),
                pressedScale: 0.96,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  curve: const Cubic(0.23, 1.0, 0.32, 1.0),
                  padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                  decoration: BoxDecoration(
                    color: selected
                        ? accent.withValues(alpha: isDark ? 0.18 : 0.12)
                        : theme.colorScheme.surface,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: selected
                          ? accent.withValues(alpha: 0.65)
                          : theme.dividerColor,
                      width: selected ? 1.2 : 0.9,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _iconForRoot(r.id),
                        size: 15,
                        color: selected ? accent : muted,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        r.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                          color: selected ? accent : theme.colorScheme.onSurface,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),

        // Search bar + compact live Downloads icon button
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
                    hintText: 'Cari file di $_activeRootLabel...',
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
              if (widget.onOpenDownloads != null) ...[
                const SizedBox(width: 8),
                _CompactDownloadsButton(
                  accent: accent,
                  muted: muted,
                  onTap: widget.onOpenDownloads!,
                ),
              ],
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
                    '$_activeRootLabel/$_currentPath',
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
            onRefresh: () => _loadFolder(forceRefresh: true),
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                    ? ListView(
                        padding: const EdgeInsets.all(24),
                        children: [
                          Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.folder_off_outlined, size: 32, color: muted),
                                const SizedBox(height: 10),
                                Text(
                                  _error!,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(color: theme.colorScheme.error, fontSize: 12.5),
                                ),
                                const SizedBox(height: 12),
                                FilledButton.icon(
                                  onPressed: () => _loadFolder(forceRefresh: true),
                                  icon: const Icon(Icons.refresh_rounded, size: 17),
                                  label: const Text('Coba Lagi'),
                                ),
                              ],
                            ),
                          ),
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
                        : ListView.builder(
                            controller: _scrollCtrl,
                            padding: const EdgeInsets.fromLTRB(16, 4, 16, 112),
                            itemCount: _entries.length + (_hasMore ? 1 : 0),
                            itemBuilder: (_, i) {
                              if (i >= _entries.length) {
                                return Padding(
                                  padding: const EdgeInsets.symmetric(vertical: 12),
                                  child: Center(
                                    child: _loadingMore
                                        ? const SizedBox(
                                            width: 20,
                                            height: 20,
                                            child: CircularProgressIndicator(strokeWidth: 2),
                                          )
                                        : TextButton(
                                            onPressed: _loadMore,
                                            child: Text(
                                              'Muat lebih banyak (${_entries.length}/$_totalCount)',
                                              style: const TextStyle(fontSize: 12.5),
                                            ),
                                          ),
                                  ),
                                );
                              }

                              final item = _entries[i];
                              final hasThumb = !item.isDirectory &&
                                  (item.category == 'image' || item.category == 'video');
                              return Padding(
                                padding: const EdgeInsets.only(bottom: 6),
                                child: TactilePress(
                                  onTap: () => _openEntry(item),
                                  pressedScale: 0.98,
                                  child: Card(
                                    margin: EdgeInsets.zero,
                                    child: ListTile(
                                      dense: true,
                                      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                                      leading: hasThumb
                                          ? _LazyBrowseThumb(
                                              key: ValueKey('$_activeRoot|${item.relativePath}'),
                                              service: widget.service,
                                              rootId: _activeRoot,
                                              entry: item,
                                              fallbackIcon: _iconForEntry(item),
                                              accent: accent,
                                              muted: muted,
                                            )
                                          : Container(
                                              width: 40,
                                              height: 40,
                                              decoration: BoxDecoration(
                                                color: (item.isDirectory ? accent : muted)
                                                    .withValues(alpha: 0.12),
                                                borderRadius: BorderRadius.circular(9),
                                              ),
                                              child: Icon(
                                                _iconForEntry(item),
                                                size: 19,
                                                color: item.isDirectory ? accent : null,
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
                                            ? '${item.formattedSize} · Stream'
                                            : item.formattedSize,
                                        style: TextStyle(fontSize: 11, color: muted),
                                      ),
                                      trailing: item.isDirectory
                                          ? Icon(Icons.chevron_right_rounded, size: 20, color: muted)
                                          : IconButton(
                                              tooltip: 'Opsi file',
                                              visualDensity: VisualDensity.compact,
                                              icon: Icon(Icons.more_vert_rounded, size: 18, color: muted),
                                              onPressed: () => _openEntryActionsSheet(item),
                                            ),
                                    ),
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

class _CompactDownloadsButton extends StatelessWidget {
  final Color accent;
  final Color muted;
  final VoidCallback onTap;

  const _CompactDownloadsButton({
    required this.accent,
    required this.muted,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AnimatedBuilder(
      animation: DownloadManager.instance,
      builder: (_, __) {
        final dm = DownloadManager.instance;
        final active = dm.activeCount;
        final progress = dm.overallProgress;

        return Tooltip(
          message: active > 0 ? 'Downloads ($active aktif)' : 'Downloads',
          child: TactilePress(
            onTap: onTap,
            pressedScale: 0.92,
            haptic: TactileHaptic.selection,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                GlassSurface(
                  enableBlur: false,
                  showShadow: false,
                  borderRadius: BorderRadius.circular(12),
                  highlightColor: active > 0 ? accent : null,
                  child: SizedBox(
                    width: 40,
                    height: 40,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        if (active > 0)
                          SizedBox(
                            width: 30,
                            height: 30,
                            child: CircularProgressIndicator(
                              value: progress,
                              strokeWidth: 2.2,
                              color: accent,
                              backgroundColor: accent.withValues(alpha: 0.18),
                            ),
                          ),
                        Icon(
                          active > 0
                              ? Icons.downloading_rounded
                              : Icons.download_rounded,
                          size: active > 0 ? 17 : 19,
                          color: active > 0 ? accent : theme.colorScheme.onSurface,
                        ),
                      ],
                    ),
                  ),
                ),
                if (active > 0)
                  Positioned(
                    top: -4,
                    right: -4,
                    child: Container(
                      constraints: const BoxConstraints(minWidth: 17, minHeight: 17),
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      decoration: BoxDecoration(
                        color: accent,
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: theme.scaffoldBackgroundColor,
                          width: 1.4,
                        ),
                      ),
                      alignment: Alignment.center,
                      child: Text(
                        '$active',
                        style: TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w700,
                          color: theme.colorScheme.onPrimary,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _LazyBrowseThumb extends StatefulWidget {
  final ClipDropService service;
  final String rootId;
  final BrowseFileEntry entry;
  final IconData fallbackIcon;
  final Color accent;
  final Color muted;

  const _LazyBrowseThumb({
    super.key,
    required this.service,
    required this.rootId,
    required this.entry,
    required this.fallbackIcon,
    required this.accent,
    required this.muted,
  });

  @override
  State<_LazyBrowseThumb> createState() => _LazyBrowseThumbState();
}

class _LazyBrowseThumbState extends State<_LazyBrowseThumb> {
  Uint8List? _bytes;

  @override
  void initState() {
    super.initState();
    _bytes = widget.service.getCachedBrowseThumbnail(widget.rootId, widget.entry.relativePath);
    if (_bytes == null) {
      _loadThumb();
    }
  }

  Future<void> _loadThumb() async {
    final res = await widget.service.fetchBrowseThumbnailBytes(
      root: widget.rootId,
      path: widget.entry.relativePath,
      size: 240,
    );
    if (mounted && res != null) {
      setState(() => _bytes = res);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isVideo = widget.entry.category == 'video';
    return ClipRRect(
      borderRadius: BorderRadius.circular(9),
      child: SizedBox(
        width: 40,
        height: 40,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (_bytes != null)
              Image.memory(
                _bytes!,
                fit: BoxFit.cover,
                gaplessPlayback: true,
                cacheWidth: 240,
              )
            else
              Container(
                color: (isVideo ? widget.accent : widget.muted).withValues(alpha: 0.13),
                child: Icon(
                  widget.fallbackIcon,
                  size: 19,
                  color: isVideo ? widget.accent : widget.muted,
                ),
              ),
            if (isVideo && _bytes != null)
              Container(
                color: const Color(0x55151413),
                alignment: Alignment.center,
                child: const Icon(Icons.play_arrow_rounded, size: 18, color: Color(0xFFEDE6DA)),
              ),
          ],
        ),
      ),
    );
  }
}
