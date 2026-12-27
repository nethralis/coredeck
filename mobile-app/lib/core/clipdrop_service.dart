import 'dart:typed_data';

import '../models/deck_models.dart';
import 'api_client.dart';
import 'connection_manager.dart';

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

  Future<String?> pullClipboard() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/clipdrop/clipboard',
      creds: creds,
    );
    final latest = json['latest'];
    if (latest is Map<String, dynamic>) {
      return latest['text']?.toString();
    }
    return null;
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
}
