import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/deck_models.dart';
import 'api_client.dart';
import 'connection_manager.dart';

class DisplayDescriptorModel {
  final int index;
  final String deviceName;
  final int width;
  final int height;
  final bool isPrimary;
  final bool isVirtualLikely;

  const DisplayDescriptorModel({
    required this.index,
    required this.deviceName,
    required this.width,
    required this.height,
    required this.isPrimary,
    required this.isVirtualLikely,
  });

  factory DisplayDescriptorModel.fromJson(Map<String, dynamic> json) {
    return DisplayDescriptorModel(
      index: (json['index'] is int) ? json['index'] as int : 0,
      deviceName: (json['deviceName'] ?? 'Display').toString(),
      width: (json['width'] is int) ? json['width'] as int : 1920,
      height: (json['height'] is int) ? json['height'] as int : 1080,
      isPrimary: json['isPrimary'] == true,
      isVirtualLikely: json['isVirtualLikely'] == true,
    );
  }

  String get displayLabel {
    final tag = isPrimary ? 'Utama' : (isVirtualLikely ? '2nd / Virtual' : 'Eksternal');
    return 'Monitor ${index + 1} ($tag · ${width}x$height)';
  }
}

class MediaService {
  final ConnectionManager connectionManager;

  MediaService(this.connectionManager);

  (String baseUrl, PairedHostCredentials creds) _requireOnline() {
    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;
    if (baseUrl == null || creds == null || !connectionManager.status.isOnline) {
      throw CoreDeckApiException(0, 'PC sedang offline.');
    }
    return (baseUrl, creds);
  }

  Future<(List<DisplayDescriptorModel> displays, int recommendedIndex)> listDisplays() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedGet(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/media/displays',
      creds: creds,
    );
    final raw = json['displays'] is List ? json['displays'] as List : const [];
    final displays = raw
        .whereType<Map<String, dynamic>>()
        .map(DisplayDescriptorModel.fromJson)
        .toList();
    final rec = (json['recommendedIndex'] is int) ? json['recommendedIndex'] as int : 0;
    return (displays, rec);
  }

  Future<String> launchObsStudio() async {
    final (baseUrl, creds) = _requireOnline();
    final json = await connectionManager.apiClient.signedPost(
      baseUrl: baseUrl,
      pathAndQuery: '/api/v1/media/webcam/launch-obs',
      creds: creds,
      payload: const {},
    );
    return (json['message'] ?? 'OBS dijalankan').toString();
  }

  Future<WebSocketChannel> connectWebcamIngest() {
    final (baseUrl, creds) = _requireOnline();
    return connectionManager.apiClient.connectSignedSocket(
      baseUrl: baseUrl,
      pathAndQuery: '/ws/webcam/ingest',
      creds: creds,
    );
  }

  Future<WebSocketChannel> connectDisplayStream({
    required int displayIndex,
    int maxWidth = 1280,
    int quality = 72,
    int fps = 30,
    int bitrateKbps = 4000,
    String codec = 'h264',
    String engine = 'auto',
    String gpuMode = 'eco',
    bool autoPauseGame = true,
    bool autoHideCursor = true,
    String? transport,
  }) {
    final (baseUrl, creds) = _requireOnline();
    final resolvedTransport = transport ??
        (connectionManager.status.mode == TransportMode.usb ? 'usb' : 'lan');
    final path =
        '/ws/display/stream?display=$displayIndex&maxWidth=$maxWidth&quality=$quality&fps=$fps&bitrate=$bitrateKbps&codec=$codec&engine=$engine&gpuMode=$gpuMode&autoPauseGame=$autoPauseGame&autoHideCursor=$autoHideCursor&transport=$resolvedTransport';
    return connectionManager.apiClient.connectSignedSocket(
      baseUrl: baseUrl,
      pathAndQuery: path,
      creds: creds,
    );
  }
}
