import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/clipdrop_service.dart';
import '../../core/connection_manager.dart';
import '../../core/download_manager.dart';
import '../../core/native_media_bridge.dart';
import '../../theme/coredeck_theme.dart';
import '../../widgets/glass_dialog.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/tactile_press.dart';
import 'browse_gallery_screen.dart';
import 'file_reader_screen.dart';

enum _BrowseSortMode {
  newest,
  name,
  size,
}

/// Whitelisted PC Folder Browser (`Videos`, `Pictures`, `Downloads`, `Music`,
/// `Documents`, `Desktop`, `CoreDeck`):
/// - Default root = `Videos`, default sort = Terbaru (newest modified first)
/// - Warm Charcoal Matte + Double-Bezel sort bar (Terbaru / Nama / Ukuran)
/// - Grid View / List View toggle for `Videos` & `Pictures`
/// - `onTapDown` HLS pre-ping + full sorted playlist handoff to native `VideoStreamActivity`
/// - 0ms persistent LRU Photo Viewer (`BrowseGalleryScreen`)
class BrowsePcTab extends StatefulWidget {
  final ConnectionManager connectionManager;
  final ClipDropService service;
  final bool isActive;
  final ValueChanged<bool>? onCanGoUpChanged;
  final VoidCallback? onSubfolderBackHandled;
  final VoidCallback? onOpenDownloads;

  const BrowsePcTab({
    super.key,
    required this.connectionManager,
    required this.service,
    this.isActive = true,
    this.onCanGoUpChanged,
    this.onSubfolderBackHandled,
    this.onOpenDownloads,
  });

  @override
  State<BrowsePcTab> createState() => _BrowsePcTabState();
}

class _BrowsePcTabState extends State<BrowsePcTab> {
  static const int _pageSize = 40;
  static const List<String> _preferredRootOrder = <String>[
    'videos',
    'pictures',
    'downloads',
    'music',
    'documents',
    'desktop',
    'coredeck',
  ];

  final TextEditingController _searchCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();
  final Map<
      String,
      ({
        String currentPath,
        List<BrowseFileEntry> entries,
        int totalCount,
        bool hasMore,
      })> _folderCache = {};
  Timer? _searchDebounce;

  List<BrowseRootItem> _roots = const [
    BrowseRootItem(id: 'videos', label: 'Videos', path: '', exists: true),
    BrowseRootItem(id: 'pictures', label: 'Pictures', path: '', exists: true),
    BrowseRootItem(id: 'downloads', label: 'Downloads', path: '', exists: true),
    BrowseRootItem(id: 'music', label: 'Music', path: '', exists: true),
    BrowseRootItem(id: 'documents', label: 'Documents', path: '', exists: true),
    BrowseRootItem(id: 'desktop', label: 'Desktop', path: '', exists: true),
    BrowseRootItem(id: 'coredeck', label: 'CoreDeck', path: '', exists: true),
  ];

  String _activeRoot = 'videos';
  String _currentPath = '';
  String _query = '';
  _BrowseSortMode _sortMode = _BrowseSortMode.newest;
  bool _videosGridView = true;
  bool _picturesGridView = true;

  List<BrowseFileEntry> _entries = const [];
  int _totalCount = 0;
  bool _hasMore = false;
  bool _loading = false;
  bool _loadingMore = false;
  bool _busyFile = false;
  String? _error;
  bool _initializedOnline = false;

  void _notifyCanGoUp() {
    widget.onCanGoUpChanged?.call(widget.isActive && _currentPath.isNotEmpty);
  }

  @override
  void initState() {
    super.initState();
    _scrollCtrl.addListener(_onScroll);
    widget.connectionManager.addListener(_onConnChanged);
    _notifyCanGoUp();
    if (widget.connectionManager.status.isOnline) {
      _initBrowse();
    }
  }

  @override
  void didUpdateWidget(covariant BrowsePcTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isActive != widget.isActive) {
      _notifyCanGoUp();
    }
  }

  @override
  void dispose() {
    widget.onCanGoUpChanged?.call(false);
    _searchDebounce?.cancel();
    _scrollCtrl.removeListener(_onScroll);
    _scrollCtrl.dispose();
    _searchCtrl.dispose();
    widget.connectionManager.removeListener(_onConnChanged);
    super.dispose();
  }

  void _onScroll() {
    if (!_hasMore || _loadingMore || _loading) return;
    if (_scrollCtrl.position.pixels >=
        _scrollCtrl.position.maxScrollExtent - 320) {
      _loadMore();
    }
  }

  String get _cacheKey => '$_activeRoot|$_currentPath|$_query';

  bool get _isMediaRoot =>
      _activeRoot == 'videos' || _activeRoot == 'pictures';

  bool get _isGridViewActive {
    if (_activeRoot == 'videos') return _videosGridView;
    if (_activeRoot == 'pictures') return _picturesGridView;
    return false;
  }

  void _toggleGridView() {
    if (!_isMediaRoot) return;
    HapticFeedback.selectionClick();
    setState(() {
      if (_activeRoot == 'videos') {
        _videosGridView = !_videosGridView;
      } else if (_activeRoot == 'pictures') {
        _picturesGridView = !_picturesGridView;
      }
    });
  }

  void _selectSortMode(_BrowseSortMode mode) {
    if (_sortMode == mode) return;
    HapticFeedback.selectionClick();
    setState(() => _sortMode = mode);
  }

  List<BrowseRootItem> _orderRoots(List<BrowseRootItem> raw) {
    final sorted = List<BrowseRootItem>.from(raw);
    sorted.sort((a, b) {
      final ia = _preferredRootOrder.indexOf(a.id.trim().toLowerCase());
      final ib = _preferredRootOrder.indexOf(b.id.trim().toLowerCase());
      final ra = ia >= 0 ? ia : 999;
      final rb = ib >= 0 ? ib : 999;
      if (ra != rb) return ra.compareTo(rb);
      return a.label.toLowerCase().compareTo(b.label.toLowerCase());
    });
    return sorted;
  }

  List<BrowseFileEntry> get _sortedEntries {
    if (_entries.isEmpty) return const [];
    final list = List<BrowseFileEntry>.from(_entries);
    list.sort((a, b) {
      if (a.isDirectory != b.isDirectory) {
        return a.isDirectory ? -1 : 1;
      }
      switch (_sortMode) {
        case _BrowseSortMode.newest:
          final cmp = b.modifiedEpochMs.compareTo(a.modifiedEpochMs);
          if (cmp != 0) return cmp;
          return a.name.toLowerCase().compareTo(b.name.toLowerCase());
        case _BrowseSortMode.name:
          return a.name.toLowerCase().compareTo(b.name.toLowerCase());
        case _BrowseSortMode.size:
          if (a.isDirectory && b.isDirectory) {
            return a.name.toLowerCase().compareTo(b.name.toLowerCase());
          }
          final cmp = b.sizeBytes.compareTo(a.sizeBytes);
          if (cmp != 0) return cmp;
          return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      }
    });
    return list;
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
        final ordered = _orderRoots(fetchedRoots);
        final hasActive = ordered.any((r) => r.id == _activeRoot);
        setState(() {
          _roots = ordered;
          if (!hasActive) {
            _activeRoot = ordered.first.id;
          }
        });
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
      _notifyCanGoUp();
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
      _notifyCanGoUp();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Failed to load PC folder: $e';
        _loading = false;
      });
    }
  }

  Future<void> _loadMore() async {
    if (!_hasMore || _loadingMore || !widget.connectionManager.status.isOnline) {
      return;
    }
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
      SnackBar(
        content: Text(msg),
        duration: const Duration(milliseconds: 1800),
      ),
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
    _notifyCanGoUp();
    _loadFolder();
  }

  void _goUpDirectory() {
    if (_currentPath.isEmpty) return;
    HapticFeedback.selectionClick();
    final idx = _currentPath.lastIndexOf('/');
    setState(() {
      _currentPath = idx > 0 ? _currentPath.substring(0, idx) : '';
    });
    _notifyCanGoUp();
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

  void _handleVideoTapDown(BrowseFileEntry entry) {
    if (!entry.isDirectory && entry.category == 'video') {
      widget.service.prefetchVideoHls(entry);
    }
  }

  Future<void> _openEntry(BrowseFileEntry entry) async {
    if (entry.isDirectory) {
      HapticFeedback.selectionClick();
      _searchCtrl.clear();
      setState(() {
        _currentPath = entry.relativePath;
        _query = '';
      });
      _notifyCanGoUp();
      await _loadFolder();
      return;
    }

    if (_busyFile) return;
    HapticFeedback.lightImpact();

    // 1. Video -> Instant 0ms launch with HLS/Direct + full sorted playlist handoff
    if (entry.category == 'video') {
      await _launchVideoInstant(entry);
      return;
    }

    // 2. Photo -> 0ms Persistent LRU Photo Gallery (matching active sort order)
    if (entry.category == 'image') {
      final sorted = _sortedEntries;
      final mediaItems = sorted
          .where((e) =>
              !e.isDirectory &&
              (e.category == 'image' || e.category == 'video'))
          .toList();
      final startIdx = mediaItems
          .indexWhere((e) => e.relativePath == entry.relativePath);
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
        _snack('Document exceeds 20 MB. Use Download instead.');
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
        _snack('Failed to open document: $e');
      } finally {
        if (mounted) setState(() => _busyFile = false);
      }
      return;
    }

    // 4. Other files -> Share sheet
    await _downloadOrShareEntry(entry, share: true);
  }

  Future<void> _launchVideoInstant(BrowseFileEntry entry) async {
    final cachedThumb =
        widget.service.getCachedBrowseThumbnail(_activeRoot, entry.relativePath);
    final sorted = _sortedEntries;
    final videoEntries = sorted
        .where((e) => !e.isDirectory && e.category == 'video')
        .toList();
    final playlist = videoEntries
        .map((v) => widget.service.buildVideoPlaylistItem(
              rootId: _activeRoot,
              entry: v,
            ))
        .toList();
    final tappedIdx =
        videoEntries.indexWhere((v) => v.relativePath == entry.relativePath);

    final itemPayload = widget.service.buildVideoPlaylistItem(
      rootId: _activeRoot,
      entry: entry,
    );
    final effectiveUrl = (itemPayload['url'] ?? '').toString();
    final originalUrl = itemPayload['originalUrl'] as String?;
    final hlsBaseUrl = itemPayload['hlsBaseUrl'] as String?;
    final subtitleUrl = itemPayload['subtitleUrl'] as String?;
    final defaultQuality =
        (itemPayload['defaultQuality'] ?? '720p').toString();
    final filePath = (itemPayload['filePath'] ?? '').toString();

    final launched = await NativeMediaBridge.openVideoStream(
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
    if (!launched) {
      _snack('Failed to open video player.');
      return;
    }

    if (effectiveUrl.isEmpty) {
      // Fallback for older Windows Agents without pre-minted stream/HLS URLs.
      try {
        final stream = await widget.service.createBrowseVideoStreamUrl(
          root: _activeRoot,
          path: entry.relativePath,
        );
        await NativeMediaBridge.attachVideoStreamUrl(stream.streamUrl);
      } catch (e) {
        _snack('Failed to start video stream: $e');
      }
    }
  }

  Future<void> _startBackgroundDownload(BrowseFileEntry entry) async {
    HapticFeedback.lightImpact();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Downloading ${entry.name}...'),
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
            content: Text(
              'Saved ${record.fileName} to ${DownloadManager.instance.shortFolderName}',
            ),
            duration: const Duration(milliseconds: 2400),
            action: widget.onOpenDownloads != null
                ? SnackBarAction(
                    label: 'View',
                    onPressed: widget.onOpenDownloads!,
                  )
                : null,
          ),
        );
      } else {
        _snack(
          'Failed to download ${entry.name}. Check Downloads for details.',
        );
      }
    } catch (e) {
      _snack('Download failed: $e');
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
          label: 'Download to Phone',
          subtitle: 'Save to Downloads folder with live progress',
          icon: Icons.download_rounded,
        ),
        const GlassOptionItem<String>(
          value: 'share',
          label: 'Share or Open With',
          icon: Icons.share_rounded,
        ),
        if (item.category == 'image')
          const GlassOptionItem<String>(
            value: 'gallery',
            label: 'Save to Gallery',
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

  Future<void> _downloadOrShareEntry(
    BrowseFileEntry entry, {
    required bool share,
  }) async {
    if (!share) {
      unawaited(_startBackgroundDownload(entry));
      return;
    }
    if (_busyFile) return;
    setState(() => _busyFile = true);
    try {
      _snack('Preparing ${entry.name}...');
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
      _snack('Failed to process file: $e');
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
      _snack('Saved to Gallery ($saved)');
    } catch (e) {
      _snack('Failed to save to Gallery: $e');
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

  Widget _buildSortAndViewBar(
    ThemeData theme,
    Color accent,
    Color muted,
  ) {
    final isDark = theme.brightness == Brightness.dark;
    final wellColor =
        CoreDeckTheme.bezelWellFor(theme.scaffoldBackgroundColor, isDark);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
      child: Row(
        children: [
          Expanded(
            child: Container(
              padding: const EdgeInsets.all(2.5),
              decoration: BoxDecoration(
                color: wellColor,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: isDark
                      ? const Color(0xFFEDE6DA).withValues(alpha: 0.065)
                      : Colors.black.withValues(alpha: 0.07),
                  width: 0.85,
                ),
              ),
              child: Row(
                children: [
                  _SortSegment(
                    label: 'Newest',
                    selected: _sortMode == _BrowseSortMode.newest,
                    accent: accent,
                    muted: muted,
                    onTap: () => _selectSortMode(_BrowseSortMode.newest),
                  ),
                  const SizedBox(width: 2),
                  _SortSegment(
                    label: 'Name',
                    selected: _sortMode == _BrowseSortMode.name,
                    accent: accent,
                    muted: muted,
                    onTap: () => _selectSortMode(_BrowseSortMode.name),
                  ),
                  const SizedBox(width: 2),
                  _SortSegment(
                    label: 'Size',
                    selected: _sortMode == _BrowseSortMode.size,
                    accent: accent,
                    muted: muted,
                    onTap: () => _selectSortMode(_BrowseSortMode.size),
                  ),
                ],
              ),
            ),
          ),
          if (_isMediaRoot) ...[
            const SizedBox(width: 8),
            Tooltip(
              message: _isGridViewActive ? 'List view' : 'Grid view',
              child: TactilePress(
                onTap: _toggleGridView,
                pressedScale: 0.94,
                haptic: TactileHaptic.none,
                child: GlassSurface(
                  enableBlur: false,
                  showShadow: false,
                  borderRadius: BorderRadius.circular(12),
                  highlightColor: _isGridViewActive ? accent : null,
                  child: SizedBox(
                    width: 36,
                    height: 36,
                    child: Icon(
                      _isGridViewActive
                          ? Icons.view_list_rounded
                          : Icons.grid_view_rounded,
                      size: 18,
                      color: _isGridViewActive
                          ? accent
                          : theme.colorScheme.onSurface,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildGridView(
    List<BrowseFileEntry> items,
    ThemeData theme,
    Color accent,
    Color muted,
    double contentBottomPadding,
  ) {
    final isVideoRoot = _activeRoot == 'videos';
    final aspectRatio = isVideoRoot ? 1.06 : 0.88;

    return CustomScrollView(
      controller: _scrollCtrl,
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
          sliver: SliverGrid(
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2,
              crossAxisSpacing: 10,
              mainAxisSpacing: 10,
              childAspectRatio: aspectRatio,
            ),
            delegate: SliverChildBuilderDelegate(
              (ctx, i) {
                final item = items[i];
                return _BrowseMediaGridCard(
                  key: ValueKey('grid|$_activeRoot|${item.relativePath}'),
                  service: widget.service,
                  rootId: _activeRoot,
                  entry: item,
                  isVideoLayout: isVideoRoot,
                  fallbackIcon: _iconForEntry(item),
                  accent: accent,
                  muted: muted,
                  onTapDown: () => _handleVideoTapDown(item),
                  onTap: () => _openEntry(item),
                  onMore: item.isDirectory
                      ? null
                      : () => _openEntryActionsSheet(item),
                );
              },
              childCount: items.length,
            ),
          ),
        ),
        if (_hasMore)
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.only(top: 4, bottom: contentBottomPadding),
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
                          'Load more (${_entries.length}/$_totalCount)',
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontFeatures: [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
              ),
            ),
          )
        else
          SliverToBoxAdapter(child: SizedBox(height: contentBottomPadding)),
      ],
    );
  }

  Widget _buildListView(
    List<BrowseFileEntry> items,
    ThemeData theme,
    Color accent,
    Color muted,
    double contentBottomPadding,
  ) {
    return ListView.builder(
      controller: _scrollCtrl,
      padding: EdgeInsets.fromLTRB(16, 4, 16, contentBottomPadding),
      itemCount: items.length + (_hasMore ? 1 : 0),
      itemBuilder: (_, i) {
        if (i >= items.length) {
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
                        'Load more (${_entries.length}/$_totalCount)',
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
            ),
          );
        }

        final item = items[i];
        final isVideo = !item.isDirectory && item.category == 'video';
        final hasThumb = !item.isDirectory &&
            (item.category == 'image' || item.category == 'video');
        final durationLabel = item.formattedDuration;

        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: _PressScaleCard(
            onTapDown: isVideo ? () => _handleVideoTapDown(item) : null,
            onTap: () => _openEntry(item),
            pressedScale: 0.98,
            child: GlassSurface(
              enableBlur: false,
              showShadow: false,
              borderRadius: BorderRadius.circular(14),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                child: Row(
                  children: [
                    if (hasThumb)
                      _LazyBrowseThumb(
                        key: ValueKey('list|$_activeRoot|${item.relativePath}'),
                        service: widget.service,
                        rootId: _activeRoot,
                        entry: item,
                        fallbackIcon: _iconForEntry(item),
                        accent: accent,
                        muted: muted,
                        width: isVideo ? 56 : 44,
                        height: isVideo ? 38 : 44,
                        borderRadius: 9,
                      )
                    else
                      Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(
                          color: (item.isDirectory ? accent : muted)
                              .withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(
                          _iconForEntry(item),
                          size: 20,
                          color: item.isDirectory
                              ? accent
                              : theme.colorScheme.onSurface,
                        ),
                      ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            item.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                              color: theme.colorScheme.onSurface,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Row(
                            children: [
                              Text(
                                item.formattedSize,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: muted,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                              if (durationLabel != null) ...[
                                const SizedBox(width: 8),
                                Text(
                                  durationLabel,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: accent,
                                    fontWeight: FontWeight.w600,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
                    ),
                    if (item.isDirectory)
                      Icon(Icons.chevron_right_rounded, size: 20, color: muted)
                    else
                      IconButton(
                        tooltip: 'File options',
                        visualDensity: VisualDensity.compact,
                        icon: Icon(
                          Icons.more_vert_rounded,
                          size: 18,
                          color: muted,
                        ),
                        onPressed: () => _openEntryActionsSheet(item),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final muted = theme.colorScheme.secondary;
    final online = widget.connectionManager.status.isOnline;
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final contentBottomPadding = math.max(156.0, bottomPad + 56.0);
    final canPop = !(widget.isActive && _currentPath.isNotEmpty);

    return PopScope(
      canPop: canPop,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && widget.isActive && _currentPath.isNotEmpty) {
          widget.onSubfolderBackHandled?.call();
          _goUpDirectory();
        }
      },
      child: !online
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  'Connect phone to PC (USB or LAN) to browse PC folders.',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, color: muted),
                ),
              ),
            )
          : _buildOnlineContent(
              theme,
              accent,
              muted,
              contentBottomPadding,
            ),
    );
  }

  Widget _buildOnlineContent(
    ThemeData theme,
    Color accent,
    Color muted,
    double contentBottomPadding,
  ) {
    final sortedItems = _sortedEntries;

    return Column(
      children: [
        // Whitelisted root chips — Videos FIRST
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
                haptic: TactileHaptic.none,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  curve: const Cubic(0.23, 1.0, 0.32, 1.0),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
                  decoration: BoxDecoration(
                    color: selected
                        ? accent.withValues(alpha: isDark ? 0.16 : 0.12)
                        : theme.colorScheme.surface,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: selected
                          ? accent.withValues(alpha: 0.65)
                          : theme.dividerColor,
                      width: selected ? 1.15 : 0.9,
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
                          fontWeight: FontWeight.w600,
                          color: selected
                              ? accent
                              : theme.colorScheme.onSurface,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),

        // Double-Bezel search bar + compact live Downloads icon button
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
          child: Row(
            children: [
              if (_currentPath.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Tooltip(
                    message: 'Parent folder',
                    child: TactilePress(
                      onTap: _goUpDirectory,
                      pressedScale: 0.94,
                      haptic: TactileHaptic.none,
                      child: GlassSurface(
                        enableBlur: false,
                        showShadow: false,
                        borderRadius: BorderRadius.circular(12),
                        child: SizedBox(
                          width: 40,
                          height: 40,
                          child: Icon(
                            Icons.arrow_upward_rounded,
                            size: 18,
                            color: theme.colorScheme.onSurface,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              Expanded(
                child: DoubleBezelInputBar(
                  outerRadius: 14,
                  child: TextField(
                    controller: _searchCtrl,
                    onChanged: _onSearchChanged,
                    decoration: InputDecoration(
                      hintText: 'Search in $_activeRootLabel...',
                      prefixIcon: const Icon(Icons.search_rounded, size: 18),
                      suffixIcon: _searchCtrl.text.isNotEmpty
                          ? IconButton(
                              tooltip: 'Clear search',
                              icon: const Icon(Icons.close_rounded, size: 17),
                              onPressed: () {
                                _searchCtrl.clear();
                                setState(() => _query = '');
                                _loadFolder();
                              },
                            )
                          : null,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 9,
                      ),
                    ),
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

        // Sort Selector (Terbaru / Nama / Ukuran) + Grid/List Toggle (Videos & Pictures)
        _buildSortAndViewBar(theme, accent, muted),

        if (_currentPath.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
            child: Row(
              children: [
                Icon(
                  Icons.subdirectory_arrow_right_rounded,
                  size: 14,
                  color: muted,
                ),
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

        // File Grid / List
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
                                Icon(
                                  Icons.folder_off_outlined,
                                  size: 32,
                                  color: muted,
                                ),
                                const SizedBox(height: 10),
                                Text(
                                  _error!,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    color: theme.colorScheme.error,
                                    fontSize: 12.5,
                                  ),
                                ),
                                const SizedBox(height: 12),
                                FilledButton.icon(
                                  onPressed: () =>
                                      _loadFolder(forceRefresh: true),
                                  icon: const Icon(
                                    Icons.refresh_rounded,
                                    size: 17,
                                  ),
                                  label: const Text('Retry'),
                                ),
                              ],
                            ),
                          ),
                        ],
                      )
                    : sortedItems.isEmpty
                        ? ListView(
                            padding: const EdgeInsets.all(24),
                            children: [
                              Center(
                                child: Text(
                                  _query.isNotEmpty
                                      ? 'No files match "$_query".'
                                      : 'This folder is empty.',
                                  style: TextStyle(fontSize: 13, color: muted),
                                ),
                              ),
                            ],
                          )
                        : _isGridViewActive
                            ? _buildGridView(
                                sortedItems,
                                theme,
                                accent,
                                muted,
                                contentBottomPadding,
                              )
                            : _buildListView(
                                sortedItems,
                                theme,
                                accent,
                                muted,
                                contentBottomPadding,
                              ),
          ),
        ),
      ],
    );
  }
}

class _SortSegment extends StatelessWidget {
  final String label;
  final bool selected;
  final Color accent;
  final Color muted;
  final VoidCallback onTap;

  const _SortSegment({
    required this.label,
    required this.selected,
    required this.accent,
    required this.muted,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    return Expanded(
      child: TactilePress(
        onTap: onTap,
        pressedScale: 0.97,
        haptic: TactileHaptic.none,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: const Cubic(0.23, 1.0, 0.32, 1.0),
          height: 31,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected
                ? theme.colorScheme.surfaceContainerHigh
                : Colors.transparent,
            borderRadius: BorderRadius.circular(9.5),
            border: Border.all(
              color: selected
                  ? accent.withValues(alpha: isDark ? 0.52 : 0.45)
                  : Colors.transparent,
              width: 0.9,
            ),
          ),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: selected ? accent : muted,
            ),
          ),
        ),
      ),
    );
  }
}

class _BrowseMediaGridCard extends StatelessWidget {
  final ClipDropService service;
  final String rootId;
  final BrowseFileEntry entry;
  final bool isVideoLayout;
  final IconData fallbackIcon;
  final Color accent;
  final Color muted;
  final VoidCallback onTapDown;
  final VoidCallback onTap;
  final VoidCallback? onMore;

  const _BrowseMediaGridCard({
    super.key,
    required this.service,
    required this.rootId,
    required this.entry,
    required this.isVideoLayout,
    required this.fallbackIcon,
    required this.accent,
    required this.muted,
    required this.onTapDown,
    required this.onTap,
    this.onMore,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isVideo = !entry.isDirectory && entry.category == 'video';
    final isMedia = !entry.isDirectory &&
        (entry.category == 'image' || entry.category == 'video');
    final duration = entry.formattedDuration;
    final badgeText = duration ?? entry.formattedSize;

    return _PressScaleCard(
      onTapDown: isVideo ? onTapDown : null,
      onTap: onTap,
      pressedScale: 0.97,
      child: GlassSurface(
        enableBlur: false,
        showShadow: false,
        borderRadius: BorderRadius.circular(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: ClipRRect(
                borderRadius:
                    const BorderRadius.vertical(top: Radius.circular(13.5)),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (isMedia)
                      _LazyBrowseThumb(
                        key: ValueKey('thumb|$rootId|${entry.relativePath}'),
                        service: service,
                        rootId: rootId,
                        entry: entry,
                        fallbackIcon: fallbackIcon,
                        accent: accent,
                        muted: muted,
                        fillParent: true,
                        showCenterPlayBadge: false,
                        cacheWidth: 420,
                      )
                    else
                      Container(
                        color: CoreDeckTheme.bezelWellFor(
                          theme.scaffoldBackgroundColor,
                          theme.brightness == Brightness.dark,
                        ),
                        alignment: Alignment.center,
                        child: Icon(
                          fallbackIcon,
                          size: 32,
                          color: entry.isDirectory ? accent : muted,
                        ),
                      ),
                    if (isVideo)
                      Center(
                        child: Container(
                          width: 36,
                          height: 36,
                          decoration: BoxDecoration(
                            color: const Color(0xD8151413),
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: accent.withValues(alpha: 0.72),
                              width: 1.0,
                            ),
                          ),
                          alignment: Alignment.center,
                          child: Icon(
                            Icons.play_arrow_rounded,
                            size: 20,
                            color: accent,
                          ),
                        ),
                      ),
                    if (!entry.isDirectory)
                      Positioned(
                        right: 6,
                        bottom: 6,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2.5,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xEB151413),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: const Color(0xFF3A3835),
                              width: 0.75,
                            ),
                          ),
                          child: Text(
                            badgeText,
                            style: const TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFFEDE6DA),
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(
                10,
                isVideoLayout ? 7 : 6,
                4,
                isVideoLayout ? 7 : 6,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          entry.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: theme.colorScheme.onSurface,
                          ),
                        ),
                        if (entry.isDirectory || duration != null) ...[
                          const SizedBox(height: 2),
                          Text(
                            entry.formattedSize,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10.5,
                              color: muted,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (onMore != null)
                    SizedBox(
                      width: 28,
                      height: 28,
                      child: IconButton(
                        tooltip: 'File options',
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(),
                        icon: Icon(
                          Icons.more_vert_rounded,
                          size: 16,
                          color: muted,
                        ),
                        onPressed: onMore,
                      ),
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

/// Tactile press wrapper exposing `onTapDown` for 0ms HLS pre-ping alongside
/// ease-out scale-down + spring release feedback.
class _PressScaleCard extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTapDown;
  final VoidCallback? onTap;
  final double pressedScale;

  const _PressScaleCard({
    required this.child,
    this.onTapDown,
    this.onTap,
    this.pressedScale = 0.97,
  });

  @override
  State<_PressScaleCard> createState() => _PressScaleCardState();
}

class _PressScaleCardState extends State<_PressScaleCard>
    with SingleTickerProviderStateMixin {
  static const _pressCurve = Cubic(0.23, 1.0, 0.32, 1.0);
  static const _releaseSpring = SpringDescription(
    mass: 1.0,
    stiffness: 420.0,
    damping: 25.0,
  );

  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      value: 1.0,
      lowerBound: 0.90,
      upperBound: 1.05,
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _animateDown() {
    if (MediaQuery.disableAnimationsOf(context)) return;
    _controller.animateTo(
      widget.pressedScale,
      duration: const Duration(milliseconds: 110),
      curve: _pressCurve,
    );
  }

  void _animateUp() {
    if (MediaQuery.disableAnimationsOf(context)) {
      _controller.value = 1.0;
      return;
    }
    final sim = SpringSimulation(_releaseSpring, _controller.value, 1.0, 0.4);
    _controller.animateWith(sim);
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) {
        _animateDown();
        widget.onTapDown?.call();
      },
      onTapUp: (_) => _animateUp(),
      onTapCancel: _animateUp,
      onTap: widget.onTap,
      child: AnimatedBuilder(
        animation: _controller,
        child: widget.child,
        builder: (context, child) => Transform.scale(
          scale: _controller.value,
          alignment: Alignment.center,
          child: child,
        ),
      ),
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
          message: active > 0 ? 'Downloads ($active active)' : 'Downloads',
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
                          color: active > 0
                              ? accent
                              : theme.colorScheme.onSurface,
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
                      constraints:
                          const BoxConstraints(minWidth: 17, minHeight: 17),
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
  final double width;
  final double height;
  final double borderRadius;
  final bool fillParent;
  final bool showCenterPlayBadge;
  final int cacheWidth;

  const _LazyBrowseThumb({
    super.key,
    required this.service,
    required this.rootId,
    required this.entry,
    required this.fallbackIcon,
    required this.accent,
    required this.muted,
    this.width = 44,
    this.height = 44,
    this.borderRadius = 9,
    this.fillParent = false,
    this.showCenterPlayBadge = true,
    this.cacheWidth = 240,
  });

  @override
  State<_LazyBrowseThumb> createState() => _LazyBrowseThumbState();
}

class _LazyBrowseThumbState extends State<_LazyBrowseThumb> {
  Uint8List? _bytes;

  @override
  void initState() {
    super.initState();
    _bytes = widget.service
        .getCachedBrowseThumbnail(widget.rootId, widget.entry.relativePath);
    if (_bytes == null) {
      _loadThumb();
    }
  }

  Future<void> _loadThumb() async {
    final res = await widget.service.fetchBrowseThumbnailBytes(
      root: widget.rootId,
      path: widget.entry.relativePath,
      size: widget.fillParent ? 320 : 240,
    );
    if (mounted && res != null) {
      setState(() => _bytes = res);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isVideo = widget.entry.category == 'video';
    final content = Stack(
      fit: StackFit.expand,
      children: [
        if (_bytes != null)
          Image.memory(
            _bytes!,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            cacheWidth: widget.cacheWidth,
          )
        else
          Container(
            color:
                (isVideo ? widget.accent : widget.muted).withValues(alpha: 0.12),
            alignment: Alignment.center,
            child: Icon(
              widget.fallbackIcon,
              size: widget.fillParent ? 28 : 19,
              color: isVideo ? widget.accent : widget.muted,
            ),
          ),
        if (widget.showCenterPlayBadge && isVideo && _bytes != null)
          Container(
            color: const Color(0x66151413),
            alignment: Alignment.center,
            child: const Icon(
              Icons.play_arrow_rounded,
              size: 18,
              color: Color(0xFFEDE6DA),
            ),
          ),
      ],
    );

    if (widget.fillParent) {
      return content;
    }

    return ClipRRect(
      borderRadius: BorderRadius.circular(widget.borderRadius),
      child: SizedBox(
        width: widget.width,
        height: widget.height,
        child: content,
      ),
    );
  }
}
