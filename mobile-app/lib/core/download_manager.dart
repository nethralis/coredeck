import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'connection_manager.dart';
import 'hmac_signer.dart';
import 'native_media_bridge.dart';

enum DownloadTaskStatus {
  downloading,
  completed,
  failed,
}

class DownloadTaskItem {
  final String id;
  final String fileName;
  final String sourceLabel;
  final String destinationPath;
  final String mimeType;
  final int totalBytes;
  final int receivedBytes;
  final double bytesPerSecond;
  final DownloadTaskStatus status;
  final String? error;
  final DateTime startedAt;
  final DateTime? completedAt;

  const DownloadTaskItem({
    required this.id,
    required this.fileName,
    required this.sourceLabel,
    required this.destinationPath,
    required this.mimeType,
    required this.totalBytes,
    required this.receivedBytes,
    required this.bytesPerSecond,
    required this.status,
    this.error,
    required this.startedAt,
    this.completedAt,
  });

  double? get progress {
    if (status == DownloadTaskStatus.completed) return 1.0;
    if (totalBytes <= 0) return null;
    return (receivedBytes / totalBytes).clamp(0.0, 1.0);
  }

  DownloadTaskItem copyWith({
    int? totalBytes,
    int? receivedBytes,
    double? bytesPerSecond,
    DownloadTaskStatus? status,
    String? error,
    DateTime? completedAt,
  }) {
    return DownloadTaskItem(
      id: id,
      fileName: fileName,
      sourceLabel: sourceLabel,
      destinationPath: destinationPath,
      mimeType: mimeType,
      totalBytes: totalBytes ?? this.totalBytes,
      receivedBytes: receivedBytes ?? this.receivedBytes,
      bytesPerSecond: bytesPerSecond ?? this.bytesPerSecond,
      status: status ?? this.status,
      error: error ?? this.error,
      startedAt: startedAt,
      completedAt: completedAt ?? this.completedAt,
    );
  }

  String get formattedTransfer {
    final recv = formatDownloadBytes(receivedBytes);
    if (totalBytes > 0) {
      return '$recv / ${formatDownloadBytes(totalBytes)}';
    }
    return recv;
  }

  String get formattedSpeed {
    if (bytesPerSecond <= 1) return '';
    return '${formatDownloadBytes(bytesPerSecond.round())}/s';
  }
}

class DownloadedFileRecord {
  final String id;
  final String fileName;
  final String localPath;
  final int sizeBytes;
  final String mimeType;
  final String downloadedAtIso;

  const DownloadedFileRecord({
    required this.id,
    required this.fileName,
    required this.localPath,
    required this.sizeBytes,
    required this.mimeType,
    required this.downloadedAtIso,
  });

  bool get exists {
    try {
      return File(localPath).existsSync();
    } catch (_) {
      return false;
    }
  }

  bool get isImage {
    final lower = fileName.toLowerCase();
    return mimeType.toLowerCase().startsWith('image/') ||
        lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.png') ||
        lower.endsWith('.webp') ||
        lower.endsWith('.gif');
  }

  bool get isDocument {
    final lower = fileName.toLowerCase();
    return lower.endsWith('.pdf') ||
        lower.endsWith('.txt') ||
        lower.endsWith('.md') ||
        lower.endsWith('.json') ||
        lower.endsWith('.log') ||
        lower.endsWith('.csv') ||
        lower.endsWith('.xml') ||
        lower.endsWith('.yaml') ||
        lower.endsWith('.yml');
  }

  String get formattedSize => formatDownloadBytes(sizeBytes);

  String get formattedDate {
    final dt = DateTime.tryParse(downloadedAtIso)?.toLocal();
    if (dt == null) return '';
    final d = dt.day.toString().padLeft(2, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '$d/$m $hh:$mm';
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'fileName': fileName,
        'localPath': localPath,
        'sizeBytes': sizeBytes,
        'mimeType': mimeType,
        'downloadedAtIso': downloadedAtIso,
      };

  factory DownloadedFileRecord.fromJson(Map<String, dynamic> json) {
    return DownloadedFileRecord(
      id: (json['id'] ?? '').toString(),
      fileName: (json['fileName'] ?? '').toString(),
      localPath: (json['localPath'] ?? '').toString(),
      sizeBytes: json['sizeBytes'] is int
          ? json['sizeBytes'] as int
          : int.tryParse('${json['sizeBytes']}') ?? 0,
      mimeType: (json['mimeType'] ?? 'application/octet-stream').toString(),
      downloadedAtIso: (json['downloadedAtIso'] ?? '').toString(),
    );
  }
}

String formatDownloadBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

/// Singleton download manager for CoreDeck Files (`Browse PC` & `Drop`):
/// - Real streaming HTTP downloads with HMAC auth headers & live byte progress
/// - Persisted custom destination folder via `FilePicker.platform.getDirectoryPath()`
/// - Persisted completed downloads list (newest first) with Open / Share /
///   Save to Gallery / Delete actions.
class DownloadManager extends ChangeNotifier {
  DownloadManager._();

  static final DownloadManager instance = DownloadManager._();

  static const _prefFolderKey = 'coredeck_download_folder_v1';
  static const _prefRecordsKey = 'coredeck_download_records_v1';
  static const int _maxStoredRecords = 80;

  bool _initialized = false;
  String? _customFolderPath;
  String? _resolvedDefaultPath;
  final List<DownloadTaskItem> _tasks = [];
  List<DownloadedFileRecord> _records = [];

  bool get initialized => _initialized;
  String? get customFolderPath => _customFolderPath;

  String get displayFolderPath {
    final p = _customFolderPath ?? _resolvedDefaultPath ?? 'CoreDeckDownloads';
    return p;
  }

  String get shortFolderName {
    final raw = displayFolderPath.trim();
    if (raw.isEmpty) return 'CoreDeckDownloads';
    final parts = raw.split(RegExp(r'[\\/]+')).where((e) => e.isNotEmpty).toList();
    if (parts.length >= 2) {
      return '${parts[parts.length - 2]}/${parts.last}';
    }
    return parts.isEmpty ? raw : parts.last;
  }

  List<DownloadTaskItem> get activeTasks =>
      _tasks.where((t) => t.status == DownloadTaskStatus.downloading).toList(growable: false);

  List<DownloadTaskItem> get failedTasks =>
      _tasks.where((t) => t.status == DownloadTaskStatus.failed).toList(growable: false);

  List<DownloadTaskItem> get allTasks => List<DownloadTaskItem>.unmodifiable(_tasks);

  List<DownloadedFileRecord> get completedFiles =>
      List<DownloadedFileRecord>.unmodifiable(_records);

  int get activeCount => activeTasks.length;

  bool get hasActiveDownloads => activeCount > 0;

  double? get overallProgress {
    final running = activeTasks;
    if (running.isEmpty) return null;
    int total = 0;
    int received = 0;
    for (final t in running) {
      if (t.totalBytes > 0) {
        total += t.totalBytes;
        received += t.receivedBytes.clamp(0, t.totalBytes);
      }
    }
    if (total <= 0) return null;
    return (received / total).clamp(0.0, 1.0);
  }

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    final prefs = await SharedPreferences.getInstance();
    final savedFolder = prefs.getString(_prefFolderKey);
    if (savedFolder != null && savedFolder.trim().isNotEmpty) {
      _customFolderPath = savedFolder.trim();
    }
    _resolvedDefaultPath = await _computeDefaultDirectoryPath();

    final rawRecords = prefs.getString(_prefRecordsKey);
    if (rawRecords != null && rawRecords.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawRecords);
        if (decoded is List) {
          _records = decoded
              .whereType<Map<String, dynamic>>()
              .map(DownloadedFileRecord.fromJson)
              .where((r) => r.fileName.isNotEmpty && r.localPath.isNotEmpty)
              .toList();
        }
      } catch (_) {}
    }
    notifyListeners();
  }

  Future<String> _computeDefaultDirectoryPath() async {
    try {
      final dl = await getDownloadsDirectory();
      if (dl != null) {
        final dir = Directory('${dl.path}/CoreDeck');
        if (!await dir.exists()) {
          await dir.create(recursive: true);
        }
        return dir.path;
      }
    } catch (_) {}
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/CoreDeckDownloads');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir.path;
  }

  Future<Directory> resolveDownloadDirectory() async {
    await init();
    if (_customFolderPath != null && _customFolderPath!.isNotEmpty) {
      try {
        final customDir = Directory(_customFolderPath!);
        if (!await customDir.exists()) {
          await customDir.create(recursive: true);
        }
        return customDir;
      } catch (_) {
        // Fall back safely to app-accessible downloads folder if storage permission changed.
      }
    }
    final fallbackPath = _resolvedDefaultPath ?? await _computeDefaultDirectoryPath();
    final dir = Directory(fallbackPath);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<String?> pickCustomFolder() async {
    await init();
    final picked = await FilePicker.platform.getDirectoryPath(
      dialogTitle: 'Pilih Folder Tujuan Download',
    );
    if (picked == null || picked.trim().isEmpty) return null;
    _customFolderPath = picked.trim();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefFolderKey, _customFolderPath!);
    notifyListeners();
    return _customFolderPath;
  }

  Future<void> resetDefaultFolder() async {
    await init();
    _customFolderPath = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_prefFolderKey);
    _resolvedDefaultPath ??= await _computeDefaultDirectoryPath();
    notifyListeners();
  }

  void clearFailedTask(String taskId) {
    _tasks.removeWhere((t) => t.id == taskId && t.status != DownloadTaskStatus.downloading);
    notifyListeners();
  }

  /// Parses a Browse PC combined path like `videos/Subfolder/clip.mp4` into
  /// `(root: 'videos', relativePath: 'Subfolder/clip.mp4')`.
  static ({String root, String relativePath})? parseBrowseFilePath(String rawFilePath) {
    final normalized = rawFilePath.trim().replaceAll('\\', '/');
    final slashIdx = normalized.indexOf('/');
    if (slashIdx <= 0 || slashIdx >= normalized.length - 1) return null;
    final root = normalized.substring(0, slashIdx).trim();
    final rel = normalized.substring(slashIdx + 1).trim();
    if (root.isEmpty || rel.isEmpty) return null;
    return (root: root, relativePath: rel);
  }

  static String inferVideoMimeType(String fileName) {
    final lower = fileName.toLowerCase();
    if (lower.endsWith('.mkv')) return 'video/x-matroska';
    if (lower.endsWith('.mov')) return 'video/quicktime';
    if (lower.endsWith('.webm')) return 'video/webm';
    if (lower.endsWith('.avi')) return 'video/x-msvideo';
    return 'video/mp4';
  }

  /// Downloads an original-quality video triggered from native `VideoStreamActivity`,
  /// routing into Qove's `Downloads` tab with live progress, speed, and completed history.
  Future<DownloadedFileRecord?> downloadVideoOriginal({
    required ConnectionManager connectionManager,
    String url = '',
    String filePath = '',
    String title = '',
  }) {
    final parsed = parseBrowseFilePath(filePath);
    final rawName = title.trim().isNotEmpty
        ? title.trim()
        : (parsed != null
            ? parsed.relativePath.split('/').last
            : 'Qove_Video_${DateTime.now().millisecondsSinceEpoch}.mp4');
    final fileName = rawName.contains('.') ? rawName : '$rawName.mp4';
    final mimeType = inferVideoMimeType(fileName);

    if (parsed != null && connectionManager.status.isOnline) {
      return downloadFile(
        connectionManager: connectionManager,
        root: parsed.root,
        relativePath: parsed.relativePath,
        fileName: fileName,
        mimeType: mimeType,
      );
    }

    final cleanUrl = url.trim();
    if (cleanUrl.isNotEmpty) {
      return _downloadFromDirectUrl(
        url: cleanUrl,
        fileName: fileName,
        sourceLabel: parsed?.root ?? 'Videos',
        mimeType: mimeType,
      );
    }

    throw Exception('URL video original tidak tersedia.');
  }

  /// Streams a file from Browse PC (`/api/v1/files/browse/content`) directly to
  /// disk with HMAC authentication and throttled real-time byte progress.
  Future<DownloadedFileRecord?> downloadFile({
    required ConnectionManager connectionManager,
    required String root,
    required String relativePath,
    required String fileName,
    int expectedBytes = 0,
    String mimeType = 'application/octet-stream',
  }) {
    final pathAndQuery =
        '/api/v1/files/browse/content?root=${Uri.encodeQueryComponent(root)}&path=${Uri.encodeQueryComponent(relativePath)}';
    return _downloadFromPath(
      connectionManager: connectionManager,
      pathAndQuery: pathAndQuery,
      fileName: fileName,
      sourceLabel: root,
      expectedBytes: expectedBytes,
      mimeType: mimeType,
    );
  }

  /// Streams a ClipDrop shared file (`/api/v1/clipdrop/files/download`) directly
  /// to the configured Downloads folder with live progress.
  Future<DownloadedFileRecord?> downloadClipDropFile({
    required ConnectionManager connectionManager,
    required String fileName,
    int expectedBytes = 0,
    String mimeType = 'application/octet-stream',
  }) {
    final pathAndQuery =
        '/api/v1/clipdrop/files/download?name=${Uri.encodeQueryComponent(fileName)}';
    return _downloadFromPath(
      connectionManager: connectionManager,
      pathAndQuery: pathAndQuery,
      fileName: fileName,
      sourceLabel: 'Drop',
      expectedBytes: expectedBytes,
      mimeType: mimeType,
    );
  }

  Future<DownloadedFileRecord?> _downloadFromPath({
    required ConnectionManager connectionManager,
    required String pathAndQuery,
    required String fileName,
    required String sourceLabel,
    int expectedBytes = 0,
    String mimeType = 'application/octet-stream',
  }) async {
    await init();
    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;
    if (baseUrl == null || creds == null || !connectionManager.status.isOnline) {
      throw Exception('PC sedang offline. Hubungkan via USB atau LAN.');
    }

    final cleanBase = baseUrl.endsWith('/') ? baseUrl.substring(0, baseUrl.length - 1) : baseUrl;
    final uri = Uri.parse('$cleanBase$pathAndQuery');
    final headers = HmacSigner.buildAuthHeaders(
      clientId: creds.clientId,
      clientSecretBase64: creds.clientSecretBase64,
      method: 'GET',
      pathAndQuery: pathAndQuery,
    );
    return _executeStreamingDownload(
      uri: uri,
      headers: headers,
      fileName: fileName,
      sourceLabel: sourceLabel,
      expectedBytes: expectedBytes,
      mimeType: mimeType,
    );
  }

  Future<DownloadedFileRecord?> _downloadFromDirectUrl({
    required String url,
    required String fileName,
    required String sourceLabel,
    int expectedBytes = 0,
    String mimeType = 'application/octet-stream',
  }) async {
    await init();
    final uri = Uri.parse(url);
    return _executeStreamingDownload(
      uri: uri,
      headers: const {},
      fileName: fileName,
      sourceLabel: sourceLabel,
      expectedBytes: expectedBytes,
      mimeType: mimeType,
    );
  }

  Future<DownloadedFileRecord?> _executeStreamingDownload({
    required Uri uri,
    required Map<String, String> headers,
    required String fileName,
    required String sourceLabel,
    int expectedBytes = 0,
    String mimeType = 'application/octet-stream',
  }) async {
    final dir = await resolveDownloadDirectory();
    final destFile = await _uniqueDestinationFile(dir, fileName);
    final taskId = '${DateTime.now().microsecondsSinceEpoch}_${fileName.hashCode}';

    var task = DownloadTaskItem(
      id: taskId,
      fileName: fileName,
      sourceLabel: sourceLabel,
      destinationPath: destFile.path,
      mimeType: mimeType,
      totalBytes: expectedBytes,
      receivedBytes: 0,
      bytesPerSecond: 0,
      status: DownloadTaskStatus.downloading,
      startedAt: DateTime.now(),
    );
    _tasks.insert(0, task);
    notifyListeners();

    final client = http.Client();
    IOSink? sink;
    try {
      final req = http.Request('GET', uri);
      if (headers.isNotEmpty) {
        req.headers.addAll(headers);
      }

      final streamedResp = await client.send(req).timeout(const Duration(seconds: 30));
      if (streamedResp.statusCode < 200 || streamedResp.statusCode >= 300) {
        throw Exception('HTTP ${streamedResp.statusCode}');
      }

      final contentLength = streamedResp.contentLength ?? 0;
      final totalBytes = contentLength > 0 ? contentLength : expectedBytes;
      final resolvedMime = streamedResp.headers['content-type'] ?? mimeType;

      sink = destFile.openWrite();
      int received = 0;
      final sw = Stopwatch()..start();
      int lastNotifyMs = 0;

      await for (final chunk in streamedResp.stream) {
        sink.add(chunk);
        received += chunk.length;
        final elapsedMs = sw.elapsedMilliseconds;
        if (elapsedMs - lastNotifyMs >= 80 ||
            (totalBytes > 0 && received >= totalBytes)) {
          lastNotifyMs = elapsedMs;
          final speed = elapsedMs > 0 ? (received * 1000.0 / elapsedMs) : 0.0;
          _updateTask(
            taskId,
            (cur) => cur.copyWith(
              totalBytes: totalBytes,
              receivedBytes: received,
              bytesPerSecond: speed,
            ),
          );
        }
      }

      await sink.flush();
      await sink.close();
      sink = null;

      final finalSize = received > 0 ? received : await destFile.length();
      final record = DownloadedFileRecord(
        id: taskId,
        fileName: destFile.uri.pathSegments.isNotEmpty
            ? destFile.uri.pathSegments.last
            : fileName,
        localPath: destFile.path,
        sizeBytes: finalSize,
        mimeType: resolvedMime,
        downloadedAtIso: DateTime.now().toUtc().toIso8601String(),
      );

      _tasks.removeWhere((t) => t.id == taskId);
      _records = [
        record,
        ..._records.where((r) => r.localPath != record.localPath),
      ].take(_maxStoredRecords).toList();
      await _persistRecords();
      notifyListeners();
      return record;
    } catch (e) {
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
      }
      try {
        if (await destFile.exists()) {
          await destFile.delete();
        }
      } catch (_) {}
      _updateTask(
        taskId,
        (cur) => cur.copyWith(
          status: DownloadTaskStatus.failed,
          error: e.toString().replaceFirst('Exception: ', ''),
          completedAt: DateTime.now(),
        ),
      );
      return null;
    } finally {
      client.close();
    }
  }

  Future<File> _uniqueDestinationFile(Directory dir, String rawName) async {
    final safeName = rawName.replaceAll(RegExp(r'[/\\:*?"<>|]'), '_').trim();
    final baseName = safeName.isEmpty ? 'download_${DateTime.now().millisecondsSinceEpoch}' : safeName;
    var candidate = File('${dir.path}/$baseName');
    if (!await candidate.exists()) return candidate;

    final dotIdx = baseName.lastIndexOf('.');
    final stem = dotIdx > 0 ? baseName.substring(0, dotIdx) : baseName;
    final ext = dotIdx > 0 ? baseName.substring(dotIdx) : '';
    for (int i = 1; i <= 999; i++) {
      candidate = File('${dir.path}/$stem ($i)$ext');
      if (!await candidate.exists()) return candidate;
    }
    return File('${dir.path}/${DateTime.now().millisecondsSinceEpoch}_$baseName');
  }

  void _updateTask(String taskId, DownloadTaskItem Function(DownloadTaskItem) transform) {
    final idx = _tasks.indexWhere((t) => t.id == taskId);
    if (idx < 0) return;
    _tasks[idx] = transform(_tasks[idx]);
    notifyListeners();
  }

  Future<void> _persistRecords() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefRecordsKey,
      jsonEncode(_records.map((r) => r.toJson()).toList()),
    );
  }

  Future<void> refreshExistence() async {
    await init();
    notifyListeners();
  }

  Future<void> shareRecord(DownloadedFileRecord record) async {
    final file = File(record.localPath);
    if (!await file.exists()) {
      throw Exception('File sudah tidak ditemukan di penyimpanan HP.');
    }
    await Share.shareXFiles([XFile(file.path)], text: record.fileName);
  }

  Future<String> saveRecordToGallery(DownloadedFileRecord record) async {
    final file = File(record.localPath);
    if (!await file.exists()) {
      throw Exception('File sudah tidak ditemukan di penyimpanan HP.');
    }
    final bytes = await file.readAsBytes();
    return NativeMediaBridge.saveJpegToGallery(
      bytes: bytes,
      fileName: record.fileName,
    );
  }

  Future<void> deleteRecord(
    DownloadedFileRecord record, {
    bool deleteFileFromStorage = true,
  }) async {
    if (deleteFileFromStorage) {
      try {
        final f = File(record.localPath);
        if (await f.exists()) {
          await f.delete();
        }
      } catch (_) {}
    }
    _records = _records.where((r) => r.id != record.id).toList();
    await _persistRecords();
    notifyListeners();
  }

  Future<void> clearMissingRecords() async {
    _records = _records.where((r) => r.exists).toList();
    await _persistRecords();
    notifyListeners();
  }
}
