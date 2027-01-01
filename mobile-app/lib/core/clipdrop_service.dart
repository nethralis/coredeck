import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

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

  const BrowseFileEntry({
    required this.name,
    required this.relativePath,
    required this.isDirectory,
    required this.sizeBytes,
    required this.modifiedAtUtc,
    required this.mimeType,
    required this.category,
    this.streamUrlPath,
  });

  factory BrowseFileEntry.fromJson(Map<String, dynamic> json) {
    final rawStream = json['streamUrlPath']?.toString().trim();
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
    );
  }

  String get formattedSize {
    if (isDirectory) return 'Folder';
    if (sizeBytes < 1024) return '$sizeBytes B';
    if (sizeBytes < 1024 * 1024) return '${(sizeBytes / 1024).toStringAsFixed(1)} KB';
    return '${(sizeBytes / (1024 * 1024)).toStringAsFixed(2)} MB';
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

  /// Fetches a fast server-resized JPEG preview (max 1920px, ~150-250KB, cached on PC)
  /// for instant photo gallery viewing & swiping. Falls back to full content on older agents.
  Future<Uint8List> fetchBrowseImagePreviewBytes({
    required String root,
    required String path,
    int maxWidth = 1920,
    int quality = 82,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final (baseUrl, creds) = _requireOnline();
    final q =
        '/api/v1/files/browse/preview?root=${Uri.encodeQueryComponent(root)}&path=${Uri.encodeQueryComponent(path)}&maxWidth=$maxWidth&quality=$quality';
    try {
      return await connectionManager.apiClient.signedGetBytes(
        baseUrl: baseUrl,
        pathAndQuery: q,
        creds: creds,
        timeout: timeout,
      );
    } on CoreDeckApiException catch (e) {
      if (e.statusCode == 404) {
        return fetchBrowseFileBytes(root: root, path: path, timeout: timeout);
      }
      rethrow;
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

  /// Resolves a pre-minted video stream URL synchronously (0ms, zero pre-flight round-trip).
  String? resolveImmediateVideoStreamUrl(BrowseFileEntry entry) {
    final relPath = entry.streamUrlPath;
    if (relPath == null || relPath.isEmpty) return null;
    final baseUrl = connectionManager.status.activeBaseUrl;
    if (baseUrl == null || baseUrl.isEmpty) return null;
    final cleanBase = baseUrl.endsWith('/') ? baseUrl.substring(0, baseUrl.length - 1) : baseUrl;
    return '$cleanBase$relPath';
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
