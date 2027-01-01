import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../models/deck_models.dart';
import 'api_client.dart';
import 'connection_manager.dart';

class ClipboardHistoryItem {
  final String text;
  final String source;
  final String updatedAtUtc;

  const ClipboardHistoryItem({
    required this.text,
    required this.source,
    required this.updatedAtUtc,
  });

  factory ClipboardHistoryItem.fromJson(Map<String, dynamic> json) {
    return ClipboardHistoryItem(
      text: (json['text'] ?? '').toString(),
      source: (json['source'] ?? 'pc').toString(),
      updatedAtUtc: (json['updatedAtUtc'] ?? '').toString(),
    );
  }
}

class BrowseRootItem {
  final String id;
  final String label;
  final String path;
  final bool exists;

  const BrowseRootItem({
    required this.id,
    required this.label,
    required this.path,
    required this.exists,
  });

  factory BrowseRootItem.fromJson(Map<String, dynamic> json) {
    return BrowseRootItem(
      id: (json['id'] ?? '').toString(),
      label: (json['label'] ?? '').toString(),
      path: (json['path'] ?? '').toString(),
      exists: json['exists'] == true,
    );
  }
}

class BrowseFileEntry {
  final String name;
  final String relativePath;
  final bool isDirectory;
  final int sizeBytes;
  final String modifiedAtUtc;
  final String mimeType;
  final String category;
  final String? streamUrlPath;
  final String? hlsPlaylistPath;
  final String? subtitleUrlPath;
  final bool isDirectFriendly;
  final double? durationSeconds;

  const BrowseFileEntry({
    required this.name,
    required this.relativePath,
    required this.isDirectory,
    required this.sizeBytes,
    required this.modifiedAtUtc,
    required this.mimeType,
    required this.category,
    this.streamUrlPath,
    this.hlsPlaylistPath,
    this.subtitleUrlPath,
    this.isDirectFriendly = false,
    this.durationSeconds,
  });

  factory BrowseFileEntry.fromJson(Map<String, dynamic> json) {
    final rawStream = json['streamUrlPath']?.toString().trim();
    final rawHls = json['hlsPlaylistPath']?.toString().trim();
    final rawSub = json['subtitleUrlPath']?.toString().trim();
    final rawDur = json['durationSeconds'] ?? json['durationSec'] ?? json['duration'];
    double? durationSeconds;
    if (rawDur is num && rawDur > 0) {
      durationSeconds = rawDur.toDouble();
    } else if (rawDur is String) {
      final parsed = double.tryParse(rawDur);
      if (parsed != null && parsed > 0) durationSeconds = parsed;
    }
    return BrowseFileEntry(
      name: (json['name'] ?? '').toString(),
      relativePath: (json['relativePath'] ?? '').toString(),
      isDirectory: json['isDirectory'] == true,
      sizeBytes: (json['sizeBytes'] is int)
          ? json['sizeBytes'] as int
          : int.tryParse('${json['sizeBytes']}') ?? 0,
      modifiedAtUtc: (json['modifiedAtUtc'] ?? '').toString(),
      mimeType: (json['mimeType'] ?? 'application/octet-stream').toString(),
      category: (json['category'] ?? 'other').toString(),
      streamUrlPath: (rawStream != null && rawStream.isNotEmpty) ? rawStream : null,
      hlsPlaylistPath: (rawHls != null && rawHls.isNotEmpty) ? rawHls : null,
      subtitleUrlPath: (rawSub != null && rawSub.isNotEmpty) ? rawSub : null,
      isDirectFriendly: json['isDirectFriendly'] == true,
      durationSeconds: durationSeconds,
    );
  }

  int get modifiedEpochMs =>
      DateTime.tryParse(modifiedAtUtc)?.millisecondsSinceEpoch ?? 0;

  String? get formattedDuration {
    final sec = durationSeconds;
    if (sec == null || sec <= 0) return null;
    final total = sec.round();
    final hours = total ~/ 3600;
    final minutes = (total % 3600) ~/ 60;
    final seconds = total % 60;
    final ss = seconds.toString().padLeft(2, '0');
    if (hours > 0) {
      final mm = minutes.toString().padLeft(2, '0');
      return '$hours:$mm:$ss';
    }
    return '$minutes:$ss';
  }

  String get formattedSize {
    if (isDirectory) return 'Folder';
    if (sizeBytes < 1024) return '$sizeBytes B';
    if (sizeBytes < 1024 * 1024) {
      return '${(sizeBytes / 1024).toStringAsFixed(1)} KB';
    }
    if (sizeBytes < 1024 * 1024 * 1024) {
      return '${(sizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(sizeBytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}

class SharedFileItem {
  final String name;
  final int sizeBytes;
  final String modifiedAtUtc;

  const SharedFileItem({
    required this.name,
    required this.sizeBytes,
    required this.modifiedAtUtc,
  });

  factory SharedFileItem.fromJson(Map<String, dynamic> json) {
    return SharedFileItem(
      name: (json['name'] ?? '').toString(),
      sizeBytes: (json['sizeBytes'] is int)
          ? json['sizeBytes'] as int
          : int.tryParse('${json['sizeBytes']}') ?? 0,
      modifiedAtUtc: (json['modifiedAtUtc'] ?? '').toString(),
    );
  }

  String get formattedSize {
    if (sizeBytes < 1024) return '$sizeBytes B';
    if (sizeBytes < 1024 * 1024) return '${(sizeBytes / 1024).toStringAsFixed(1)} KB';
    return '${(sizeBytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }
}

class ClipDropService {
  final ConnectionManager connectionManager;

  ClipDropService(this.connectionManager);

  (String baseUrl, PairedHostCredentials creds) _requireOnline() {
    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;
    if (baseUrl == null || creds == null || !connectionManager.status.isOnline) {
      throw CoreDeckApiException(0, 'PC sedang offline. Hubungkan via USB atau LAN.');
    }
    return (baseUrl, creds);
  }

  Future<({String? latest, List<ClipboardHistoryItem> history})> pullClipboardWithHistory() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/clipdrop/clipboard',
      creds: creds,
    );
    String? latestText;
    final latest = json['latest'];
    if (latest is Map<String, dynamic>) {
      latestText = latest['text']?.toString();
    }
    final rawHist = json['history'] is List ? json['history'] as List : const [];
    final history = rawHist
        .whereType<Map<String, dynamic>>()
        .map(ClipboardHistoryItem.fromJson)
        .where((e) => e.text.isNotEmpty)
        .toList();
    return (latest: latestText, history: history);
  }

  Future<String?> pullClipboard() async {
    final res = await pullClipboardWithHistory();
    return res.latest;
  }

  Future<void> pushClipboard(String text) async {
    final (baseUrl, creds) = _requireOnline();
    await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/clipdrop/clipboard',
      creds: creds,
      payload: {'text': text},
    );
  }

  Future<Map<String, dynamic>> pushClipboardImage({
    required Uint8List bytes,
    String? fileName,
    bool saveToDrop = false,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final q = StringBuffer('/api/v1/clipdrop/clipboard/image');
    if (saveToDrop) {
      q.write('?saveToDrop=true');
      if (fileName != null && fileName.trim().isNotEmpty) {
        q.write('&filename=${Uri.encodeQueryComponent(fileName.trim())}');
      }
    }
    return connectionManager.apiClient.signedPostBytes(
      baseUrl: baseUrl,
      pathAndQuery: q.toString(),
      creds: creds,
      bytes: bytes,
    );
  }

  Future<Uint8List?> pullClipboardImage() async {
    final (baseUrl, creds) = _requireOnline();
    try {
      final bytes = await connectionManager.apiClient.signedGetBytes(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/clipdrop/clipboard/image',
        creds: creds,
        timeout: const Duration(seconds: 15),
      );
      return bytes.isEmpty ? null : bytes;
    } catch (_) {
      return null;
    }
  }

  Future<Uint8List> captureScreenshot({
    int maxWidth = 1920,
    int quality = 82,
    bool allScreens = false,
    bool saveToClipDrop = false,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final query = StringBuffer('/api/v1/clipdrop/screenshot?maxWidth=$maxWidth&quality=$quality');
    if (allScreens) query.write('&allScreens=true');
    if (saveToClipDrop) query.write('&saveToClipDrop=true');
    return connectionManager.apiClient.signedGetBytes(
      baseUrl: baseUrl,
      pathAndQuery: query.toString(),
      creds: creds,
      timeout: allScreens ? const Duration(seconds: 25) : const Duration(seconds: 15),
    );
  }

  Future<(String folder, List<SharedFileItem> files)> listPcFiles() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/clipdrop/files',
      creds: creds,
    );
    final folder = (json['folder'] ?? '').toString();
    final raw = json['files'] is List ? json['files'] as List : const [];
    final files = raw.whereType<Map<String, dynamic>>().map(SharedFileItem.fromJson).toList();
    return (folder, files);
  }

  Future<SharedFileItem> uploadFile({
    required String fileName,
    required Uint8List bytes,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final encodedName = Uri.encodeQueryComponent(fileName);
    final json = await connectionManager.apiClient.signedPostBytes(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/clipdrop/files/upload?filename=$encodedName',
      creds: creds,
      bytes: bytes,
    );
    final fileMap = json['file'] is Map<String, dynamic>
        ? json['file'] as Map<String, dynamic>
        : <String, dynamic>{'name': fileName, 'sizeBytes': bytes.length};
    return SharedFileItem.fromJson(fileMap);
  }

  Future<Uint8List> downloadPcFile(String fileName) async {
    final (baseUrl, creds) = _requireOnline();
    final encodedName = Uri.encodeQueryComponent(fileName);
    return connectionManager.apiClient.signedGetBytes(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/clipdrop/files/download?name=$encodedName',
      creds: creds,
      timeout: const Duration(seconds: 45),
    );
  }

  Future<void> deletePcFile(String fileName) async {
    final (baseUrl, creds) = _requireOnline();
    final encodedName = Uri.encodeQueryComponent(fileName);
    await connectionManager.apiClient.signedDelete(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/clipdrop/files?name=$encodedName',
      creds: creds,
    );
  }

  Future<int> deletePcFilesBatch(List<String> names) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/clipdrop/files/delete-batch',
      creds: creds,
      payload: {'names': names},
    );
    return (json['deletedCount'] is int) ? json['deletedCount'] as int : 0;
  }

  // --- Browse PC (Whitelisted Roots + Search + HTTP Range Streaming) ---
  Future<List<BrowseRootItem>> listBrowseRoots() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/files/browse/roots',
      creds: creds,
      timeout: const Duration(seconds: 8),
    );
    final raw = json['roots'] is List ? json['roots'] as List : const [];
    return raw.whereType<Map<String, dynamic>>().map(BrowseRootItem.fromJson).toList();
  }

  static final Map<String, Uint8List> _thumbMemCache = <String, Uint8List>{};
  static int _inFlightThumbs = 0;
  static const int _maxConcurrentThumbs = 3;
  static final Queue<Completer<void>> _thumbWaiters = Queue<Completer<void>>();

  // Persistent Memory + Disk LRU Cache for Photo Viewer (0ms reopen & swipe-back)
  static const int _photoMemCacheMaxEntries = 24;
  static const int _photoMemCacheMaxBytes = 24 * 1024 * 1024;
  static const int photoDiskCacheMaxBytes = 120 * 1024 * 1024;
  static const int _photoDiskCacheTargetBytes = 100 * 1024 * 1024;
  static final LinkedHashMap<String, Uint8List> _photoMemCache =
      LinkedHashMap<String, Uint8List>();
  static int _photoMemCacheBytes = 0;
  static final Map<String, Future<Uint8List>> _inFlightPhotoPreviews =
      <String, Future<Uint8List>>{};
  static bool _diskEvictionRunning = false;
  static Future<Directory> Function()? debugPhotoCacheBaseDirProvider;

  // Lightweight fire-and-forget HLS prefetch client + deduplication map
  static final http.Client _prefetchClient = http.Client();
  static final Map<String, DateTime> _recentHlsPrefetches = <String, DateTime>{};

  static String photoCacheKey(String root, String path, String modifiedAtUtc) =>
      '$root|$path|$modifiedAtUtc';

  static String _photoCacheFileName(String cacheKey) =>
      '${sha256.convert(utf8.encode(cacheKey))}.img';

  static Future<Directory> _resolvePhotoCacheDir() async {
    final baseDir = debugPhotoCacheBaseDirProvider != null
        ? await debugPhotoCacheBaseDirProvider!()
        : await getTemporaryDirectory();
    final dir = Directory('${baseDir.path}${Platform.pathSeparator}qove_photo_cache');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  static void clearPhotoPreviewMemoryCache() {
    _photoMemCache.clear();
    _photoMemCacheBytes = 0;
  }

  static void _putPhotoMemCache(String key, Uint8List bytes) {
    final existing = _photoMemCache.remove(key);
    if (existing != null) {
      _photoMemCacheBytes -= existing.length;
    }
    if (bytes.length > _photoMemCacheMaxBytes) return;
    _photoMemCache[key] = bytes;
    _photoMemCacheBytes += bytes.length;
    while (_photoMemCache.length > _photoMemCacheMaxEntries ||
        _photoMemCacheBytes > _photoMemCacheMaxBytes) {
      final oldestKey = _photoMemCache.keys.first;
      final removed = _photoMemCache.remove(oldestKey);
      if (removed != null) {
        _photoMemCacheBytes -= removed.length;
      }
    }
  }

  static Future<void> _evictDiskPhotoCacheIfNeeded(
    Directory dir, {
    int maxDiskBytes = photoDiskCacheMaxBytes,
    int targetDiskBytes = _photoDiskCacheTargetBytes,
  }) async {
    if (_diskEvictionRunning) return;
    _diskEvictionRunning = true;
    try {
      final entries = <({File file, int size, DateTime modified})>[];
      var totalBytes = 0;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        try {
          final stat = await entity.stat();
          totalBytes += stat.size;
          entries.add((file: entity, size: stat.size, modified: stat.modified));
        } catch (_) {}
      }
      if (totalBytes <= maxDiskBytes) return;
      entries.sort((a, b) => a.modified.compareTo(b.modified));
      for (final item in entries) {
        if (totalBytes <= targetDiskBytes) break;
        try {
          await item.file.delete();
          totalBytes -= item.size;
        } catch (_) {}
      }
    } catch (_) {
    } finally {
      _diskEvictionRunning = false;
    }
  }

  Future<void> putPhotoPreviewCache({
    required String root,
    required String path,
    required String modifiedAtUtc,
    required Uint8List bytes,
    int maxDiskBytes = photoDiskCacheMaxBytes,
    int targetDiskBytes = _photoDiskCacheTargetBytes,
  }) async {
    if (bytes.isEmpty) return;
    final key = photoCacheKey(root, path, modifiedAtUtc);
    _putPhotoMemCache(key, bytes);
    try {
      final dir = await _resolvePhotoCacheDir();
      final file = File(
        '${dir.path}${Platform.pathSeparator}${_photoCacheFileName(key)}',
      );
      await file.writeAsBytes(bytes, flush: false);
      await _evictDiskPhotoCacheIfNeeded(
        dir,
        maxDiskBytes: maxDiskBytes,
        targetDiskBytes: targetDiskBytes,
      );
    } catch (_) {}
  }

  /// Synchronous 0ms lookup from in-memory LRU photo cache.
  Uint8List? getCachedPhotoPreviewSync({
    required String root,
    required String path,
    required String modifiedAtUtc,
  }) {
    final key = photoCacheKey(root, path, modifiedAtUtc);
    final hit = _photoMemCache.remove(key);
    if (hit == null) return null;
    _photoMemCache[key] = hit;
    return hit;
  }

  /// Checks in-memory LRU first, then persistent disk cache (`qove_photo_cache`).
  Future<Uint8List?> getCachedPhotoPreview({
    required String root,
    required String path,
    required String modifiedAtUtc,
  }) async {
    final mem = getCachedPhotoPreviewSync(
      root: root,
      path: path,
      modifiedAtUtc: modifiedAtUtc,
    );
    if (mem != null) return mem;

    final key = photoCacheKey(root, path, modifiedAtUtc);
    try {
      final dir = await _resolvePhotoCacheDir();
      final file = File(
        '${dir.path}${Platform.pathSeparator}${_photoCacheFileName(key)}',
      );
      if (!await file.exists()) return null;
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) return null;
      _putPhotoMemCache(key, bytes);
      unawaited(file.setLastModified(DateTime.now()).catchError((_) => file));
      return bytes;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _acquireThumbSlot() async {
    if (_inFlightThumbs < _maxConcurrentThumbs) {
      _inFlightThumbs++;
      return;
    }
    final waiter = Completer<void>();
    _thumbWaiters.addLast(waiter);
    await waiter.future;
  }

  static void _releaseThumbSlot() {
    if (_thumbWaiters.isNotEmpty) {
      final next = _thumbWaiters.removeFirst();
      if (!next.isCompleted) next.complete();
    } else if (_inFlightThumbs > 0) {
      _inFlightThumbs--;
    }
  }

  Future<({String currentPath, List<BrowseFileEntry> entries, int totalCount, bool hasMore})>
      browsePcFolder({
    required String root,
    String path = '',
    String query = '',
    int offset = 0,
    int limit = 40,
    bool refresh = false,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final qBuf = StringBuffer(
      '/api/v1/files/browse?root=${Uri.encodeQueryComponent(root)}&offset=$offset&limit=$limit',
    );
    if (path.isNotEmpty) qBuf.write('&path=${Uri.encodeQueryComponent(path)}');
    if (query.trim().isNotEmpty) qBuf.write('&q=${Uri.encodeQueryComponent(query.trim())}');
    if (refresh) qBuf.write('&refresh=true');

    Map<String, dynamic> json;
    try {
      json = await connectionManager.apiClient.signedGet(
        baseUrl: baseUrl,
        pathAndQuery: qBuf.toString(),
        creds: creds,
        timeout: const Duration(seconds: 12),
      );
    } on TimeoutException {
      // Single automatic retry on transient timeout (e.g. cold disk spin-up / large folder scan)
      json = await connectionManager.apiClient.signedGet(
        baseUrl: baseUrl,
        pathAndQuery: qBuf.toString(),
        creds: creds,
        timeout: const Duration(seconds: 15),
      );
    }
    final raw = json['entries'] is List ? json['entries'] as List : const [];
    final entries = raw.whereType<Map<String, dynamic>>().map(BrowseFileEntry.fromJson).toList();
    final total = json['totalCount'] is int ? json['totalCount'] as int : entries.length;
    final hasMore = json['hasMore'] == true;
    return (
      currentPath: (json['currentPath'] ?? path).toString(),
      entries: entries,
      totalCount: total,
      hasMore: hasMore,
    );
  }

  Uint8List? getCachedBrowseThumbnail(String root, String path) =>
      _thumbMemCache['$root|$path'];

  Future<Uint8List?> fetchBrowseThumbnailBytes({
    required String root,
    required String path,
    int size = 240,
  }) async {
    final key = '$root|$path';
    final cached = _thumbMemCache[key];
    if (cached != null) return cached;
    await _acquireThumbSlot();
    try {
      final secondCheck = _thumbMemCache[key];
      if (secondCheck != null) return secondCheck;
      final (baseUrl, creds) = _requireOnline();
      final q =
          '/api/v1/files/browse/thumb?root=${Uri.encodeQueryComponent(root)}&path=${Uri.encodeQueryComponent(path)}&size=$size';
      final bytes = await connectionManager.apiClient.signedGetBytes(
        baseUrl: baseUrl,
        pathAndQuery: q,
        creds: creds,
        timeout: const Duration(seconds: 10),
      );
      if (bytes.isEmpty) return null;
      if (_thumbMemCache.length >= 140) {
        _thumbMemCache.remove(_thumbMemCache.keys.first);
      }
      _thumbMemCache[key] = bytes;
      return bytes;
    } catch (_) {
      return null;
    } finally {
      _releaseThumbSlot();
    }
  }

  /// Fetches a fast server-resized JPEG preview (max 1440px, cached in memory + persistent disk LRU
  /// keyed by `root + path + modifiedAtUtc`) for 0ms photo gallery reopen & swiping.
  /// Falls back to full content on older agents without `/api/v1/files/browse/preview`.
  Future<Uint8List> fetchBrowseImagePreviewBytes({
    required String root,
    required String path,
    String modifiedAtUtc = '',
    int maxWidth = 1440,
    int quality = 80,
    Duration timeout = const Duration(seconds: 15),
    bool bypassCache = false,
  }) async {
    final cacheKey = photoCacheKey(root, path, modifiedAtUtc);
    if (!bypassCache) {
      final cached = await getCachedPhotoPreview(
        root: root,
        path: path,
        modifiedAtUtc: modifiedAtUtc,
      );
      if (cached != null) return cached;
    }

    final existing = _inFlightPhotoPreviews[cacheKey];
    if (existing != null) return existing;

    final future = () async {
      final (baseUrl, creds) = _requireOnline();
      final q =
          '/api/v1/files/browse/preview?root=${Uri.encodeQueryComponent(root)}&path=${Uri.encodeQueryComponent(path)}&maxWidth=$maxWidth&quality=$quality';
      Uint8List bytes;
      try {
        bytes = await connectionManager.apiClient.signedGetBytes(
          baseUrl: baseUrl,
          pathAndQuery: q,
          creds: creds,
          timeout: timeout,
        );
      } on CoreDeckApiException catch (e) {
        if (e.statusCode == 404) {
          bytes = await fetchBrowseFileBytes(
            root: root,
            path: path,
            timeout: timeout,
          );
        } else {
          rethrow;
        }
      }
      if (bytes.isNotEmpty) {
        _putPhotoMemCache(cacheKey, bytes);
        unawaited(
          putPhotoPreviewCache(
            root: root,
            path: path,
            modifiedAtUtc: modifiedAtUtc,
            bytes: bytes,
          ),
        );
      }
      return bytes;
    }();

    _inFlightPhotoPreviews[cacheKey] = future;
    try {
      return await future;
    } finally {
      _inFlightPhotoPreviews.remove(cacheKey);
    }
  }

  Future<Uint8List> fetchBrowseFileBytes({
    required String root,
    required String path,
    Duration timeout = const Duration(seconds: 45),
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final q = '/api/v1/files/browse/content?root=${Uri.encodeQueryComponent(root)}&path=${Uri.encodeQueryComponent(path)}';
    return connectionManager.apiClient.signedGetBytes(
      baseUrl: baseUrl,
      pathAndQuery: q,
      creds: creds,
      timeout: timeout,
    );
  }

  String? _resolveRelativeUrl(String? relPath) {
    if (relPath == null || relPath.isEmpty) return null;
    if (relPath.startsWith('http://') || relPath.startsWith('https://')) {
      return relPath;
    }
    final baseUrl = connectionManager.status.activeBaseUrl;
    if (baseUrl == null || baseUrl.isEmpty) return null;
    final cleanBase =
        baseUrl.endsWith('/') ? baseUrl.substring(0, baseUrl.length - 1) : baseUrl;
    final cleanRel = relPath.startsWith('/') ? relPath : '/$relPath';
    return '$cleanBase$cleanRel';
  }

  /// Resolves a pre-minted direct video stream URL synchronously (0ms, zero pre-flight round-trip).
  String? resolveImmediateVideoStreamUrl(BrowseFileEntry entry) =>
      _resolveRelativeUrl(entry.streamUrlPath);

  /// Resolves the HLS `.m3u8` base URL (without query string) if exposed by Windows Agent.
  String? resolveVideoHlsBaseUrl(BrowseFileEntry entry) =>
      _resolveRelativeUrl(entry.hlsPlaylistPath);

  /// Resolves the sidecar subtitle URL (`.srt`/`.vtt`) if detected by Windows Agent.
  String? resolveVideoSubtitleUrl(BrowseFileEntry entry) =>
      _resolveRelativeUrl(entry.subtitleUrlPath);

  /// Builds the exact payload map for a video entry handed off to native `VideoStreamActivity`.
  Map<String, dynamic> buildVideoPlaylistItem({
    required String rootId,
    required BrowseFileEntry entry,
  }) {
    final originalUrl = resolveImmediateVideoStreamUrl(entry);
    final hlsBaseUrl = resolveVideoHlsBaseUrl(entry);
    final subtitleUrl = resolveVideoSubtitleUrl(entry);
    final useDirect = entry.isDirectFriendly || hlsBaseUrl == null;
    final defaultQuality = useDirect ? 'original' : '720p';
    final effectiveUrl =
        useDirect ? (originalUrl ?? '') : '$hlsBaseUrl?quality=720p';

    return <String, dynamic>{
      'title': entry.name,
      'filePath': '$rootId/${entry.relativePath}',
      'url': effectiveUrl,
      if (originalUrl != null && originalUrl.isNotEmpty)
        'originalUrl': originalUrl,
      if (hlsBaseUrl != null && hlsBaseUrl.isNotEmpty)
        'hlsBaseUrl': hlsBaseUrl,
      if (subtitleUrl != null && subtitleUrl.isNotEmpty)
        'subtitleUrl': subtitleUrl,
      'defaultQuality': defaultQuality,
    };
  }

  /// Fire-and-forget pre-ping on video card `onTapDown` so Windows Agent starts probing &
  /// pre-encoding segment 0 BEFORE the user even lifts their finger.
  void prefetchVideoHls(BrowseFileEntry entry) {
    if (entry.category != 'video' || entry.isDirectFriendly) return;
    final hlsBaseUrl = resolveVideoHlsBaseUrl(entry);
    if (hlsBaseUrl == null || hlsBaseUrl.isEmpty) return;
    final now = DateTime.now();
    final last = _recentHlsPrefetches[hlsBaseUrl];
    if (last != null && now.difference(last).inSeconds < 8) return;
    _recentHlsPrefetches[hlsBaseUrl] = now;
    if (_recentHlsPrefetches.length > 32) {
      _recentHlsPrefetches.remove(_recentHlsPrefetches.keys.first);
    }
    final uri = Uri.parse('$hlsBaseUrl?quality=720p&prefetch=1');
    unawaited(
      _prefetchClient
          .get(uri)
          .timeout(const Duration(seconds: 4))
          .then<void>((_) {}, onError: (_) {}),
    );
  }

  Future<({String streamUrl, String fileName, String contentType})> createBrowseVideoStreamUrl({
    required String root,
    required String path,
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/files/browse/stream-token',
      creds: creds,
      payload: {'root': root, 'path': path},
    );
    final relPath = (json['streamUrlPath'] ?? '').toString();
    final cleanBase = baseUrl.endsWith('/') ? baseUrl.substring(0, baseUrl.length - 1) : baseUrl;
    return (
      streamUrl: '$cleanBase$relPath',
      fileName: (json['fileName'] ?? 'Video PC').toString(),
      contentType: (json['contentType'] ?? 'video/mp4').toString(),
    );
  }
}
