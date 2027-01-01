import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/deck_models.dart';
import 'hmac_signer.dart';

class CoreDeckApiException implements Exception {
  final int statusCode;
  final String message;

  CoreDeckApiException(this.statusCode, this.message);

  @override
  String toString() => 'CoreDeckApiException($statusCode): $message';
}

class CoreDeckApiClient {
  final http.Client _http;

  CoreDeckApiClient({http.Client? httpClient}) : _http = httpClient ?? http.Client();

  Future<Map<String, dynamic>?> probeHealth(
    String baseUrl, {
    required Duration timeout,
  }) async {
    try {
      final resp = await _http
          .get(Uri.parse('$baseUrl/api/v1/health'))
          .timeout(timeout);
      if (resp.statusCode != 200) return null;
      final data = jsonDecode(resp.body);
      if (data is Map<String, dynamic> && data['ok'] == true && data['app'] == 'CoreDeck') {
        return data;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Claims a one-time QR pairing code over USB (127.0.0.1) first, then LAN IPs from the QR.
  Future<PairedHostCredentials> claimPairing({
    required QrPairingPayload qr,
    required String deviceName,
  }) async {
    if (qr.isExpired) {
      throw CoreDeckApiException(401, 'QR pairing sudah expired. Generate QR baru di PC.');
    }

    final candidates = <String>[
      'http://127.0.0.1:${qr.port}',
      ...qr.ips.map((ip) => 'http://$ip:${qr.port}'),
    ];

    Object? lastError;
    for (final baseUrl in candidates) {
      final timeout = baseUrl.contains('127.0.0.1')
          ? const Duration(milliseconds: 500)
          : const Duration(milliseconds: 2500);
      try {
        final body = jsonEncode({
          'pairCode': qr.pairCode,
          'deviceName': deviceName,
          'platform': 'android',
        });
        final resp = await _http
            .post(
              Uri.parse('$baseUrl/api/v1/pair/claim'),
              headers: {'Content-Type': 'application/json'},
              body: body,
            )
            .timeout(timeout);

        if (resp.statusCode == 200) {
          final data = jsonDecode(resp.body) as Map<String, dynamic>;
          final ips = (data['ips'] is List)
              ? (data['ips'] as List).map((e) => e.toString()).toList()
              : qr.ips;
          return PairedHostCredentials(
            hostName: (data['host'] ?? qr.host).toString(),
            lanIps: ips,
            port: (data['port'] is int) ? data['port'] as int : qr.port,
            clientId: data['clientId'].toString(),
            clientSecretBase64: data['clientSecret'].toString(),
          );
        }

        if (resp.statusCode == 401) {
          final data = jsonDecode(resp.body) as Map<String, dynamic>;
          final reason = data['reason']?.toString() ?? 'invalid_code';
          throw CoreDeckApiException(401, 'Pairing ditolak ($reason). Coba generate QR baru.');
        }
      } on CoreDeckApiException {
        rethrow;
      } catch (e) {
        lastError = e;
      }
    }

    throw CoreDeckApiException(
      0,
      'Tidak bisa menjangkau PC lewat USB maupun LAN. Pastikan satu Wi-Fi atau adb reverse aktif. ($lastError)',
    );
  }

  static String _canonicalPathAndQuery(Uri uri) =>
      uri.hasQuery ? '${uri.path}?${uri.query}' : uri.path;

  Future<Map<String, dynamic>> signedGet({
    required String baseUrl,
    required String pathAndQuery,
    required PairedHostCredentials creds,
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final uri = Uri.parse('$baseUrl$pathAndQuery');
    final headers = HmacSigner.buildAuthHeaders(
      clientId: creds.clientId,
      clientSecretBase64: creds.clientSecretBase64,
      method: 'GET',
      pathAndQuery: _canonicalPathAndQuery(uri),
    );

    final resp = await _http
        .get(uri, headers: headers)
        .timeout(timeout);

    return _decodeOrThrow(resp);
  }

  Future<Map<String, dynamic>> signedPost({
    required String baseUrl,
    required String pathAndQuery,
    required PairedHostCredentials creds,
    required Map<String, dynamic> payload,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final uri = Uri.parse('$baseUrl$pathAndQuery');
    final bodyString = jsonEncode(payload);
    final bodyBytes = utf8.encode(bodyString);
    final headers = {
      'Content-Type': 'application/json',
      ...HmacSigner.buildAuthHeaders(
        clientId: creds.clientId,
        clientSecretBase64: creds.clientSecretBase64,
        method: 'POST',
        pathAndQuery: _canonicalPathAndQuery(uri),
        bodyBytes: bodyBytes,
      ),
    };

    final resp = await _http
        .post(uri, headers: headers, body: bodyBytes)
        .timeout(timeout);

    return _decodeOrThrow(resp);
  }

  Future<Uint8List> signedPostForBytes({
    required String baseUrl,
    required String pathAndQuery,
    required PairedHostCredentials creds,
    required Map<String, dynamic> payload,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final bodyString = jsonEncode(payload);
    final bodyBytes = utf8.encode(bodyString);
    final headers = {
      'Content-Type': 'application/json',
      ...HmacSigner.buildAuthHeaders(
        clientId: creds.clientId,
        clientSecretBase64: creds.clientSecretBase64,
        method: 'POST',
        pathAndQuery: pathAndQuery,
        bodyBytes: bodyBytes,
      ),
    };

    final resp = await _http
        .post(Uri.parse('$baseUrl$pathAndQuery'), headers: headers, body: bodyBytes)
        .timeout(timeout);

    if (resp.statusCode >= 200 && resp.statusCode < 300) {
      return resp.bodyBytes;
    }
    throw CoreDeckApiException(resp.statusCode, 'HTTP ${resp.statusCode}');
  }

  Future<Map<String, dynamic>> signedDelete({
    required String baseUrl,
    required String pathAndQuery,
    required PairedHostCredentials creds,
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final headers = HmacSigner.buildAuthHeaders(
      clientId: creds.clientId,
      clientSecretBase64: creds.clientSecretBase64,
      method: 'DELETE',
      pathAndQuery: pathAndQuery,
    );

    final resp = await _http
        .delete(Uri.parse('$baseUrl$pathAndQuery'), headers: headers)
        .timeout(timeout);

    return _decodeOrThrow(resp);
  }

  Future<Uint8List> signedGetBytes({
    required String baseUrl,
    required String pathAndQuery,
    required PairedHostCredentials creds,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final uri = Uri.parse('$baseUrl$pathAndQuery');
    final headers = HmacSigner.buildAuthHeaders(
      clientId: creds.clientId,
      clientSecretBase64: creds.clientSecretBase64,
      method: 'GET',
      pathAndQuery: _canonicalPathAndQuery(uri),
    );

    final resp = await _http
        .get(uri, headers: headers)
        .timeout(timeout);

    if (resp.statusCode >= 200 && resp.statusCode < 300) {
      return resp.bodyBytes;
    }
    throw CoreDeckApiException(resp.statusCode, resp.body);
  }

  Future<Map<String, dynamic>> signedPostBytes({
    required String baseUrl,
    required String pathAndQuery,
    required PairedHostCredentials creds,
    required Uint8List bytes,
    String contentType = 'application/octet-stream',
    Duration timeout = const Duration(seconds: 45),
  }) async {
    final headers = {
      'Content-Type': contentType,
      ...HmacSigner.buildAuthHeaders(
        clientId: creds.clientId,
        clientSecretBase64: creds.clientSecretBase64,
        method: 'POST',
        pathAndQuery: pathAndQuery,
        bodyBytes: bytes,
      ),
    };

    final resp = await _http
        .post(Uri.parse('$baseUrl$pathAndQuery'), headers: headers, body: bytes)
        .timeout(timeout);

    return _decodeOrThrow(resp);
  }

  Future<Uint8List> signedPostBytesForBinary({
    required String baseUrl,
    required String pathAndQuery,
    required PairedHostCredentials creds,
    Duration timeout = const Duration(seconds: 12),
  }) async {
    final headers = HmacSigner.buildAuthHeaders(
      clientId: creds.clientId,
      clientSecretBase64: creds.clientSecretBase64,
      method: 'POST',
      pathAndQuery: pathAndQuery,
    );

    final resp = await _http
        .post(Uri.parse('$baseUrl$pathAndQuery'), headers: headers)
        .timeout(timeout);

    if (resp.statusCode >= 200 && resp.statusCode < 300) {
      return resp.bodyBytes;
    }
    throw CoreDeckApiException(resp.statusCode, resp.body);
  }

  /// Creates a low-latency HttpClient whose underlying TCP sockets enable TCP_NODELAY
  /// immediately upon connect so H.264 / touch / audio WebSocket frames never suffer Nagle delay.
  static HttpClient _createNoDelayWsHttpClient() {
    final client = HttpClient();
    client.connectionFactory = (Uri uri, String? proxyHost, int? proxyPort) async {
      final host = proxyHost ?? uri.host;
      final port = proxyPort ?? (uri.hasPort ? uri.port : (uri.scheme == 'https' || uri.scheme == 'wss' ? 443 : 80));
      final task = await Socket.startConnect(host, port);
      return ConnectionTask.fromSocket(
        task.socket.then((sock) {
          try {
            sock.setOption(SocketOption.tcpNoDelay, true);
          } catch (_) {}
          return sock;
        }),
        task.cancel,
      );
    };
    return client;
  }

  Future<WebSocketChannel> connectSignedSocket({
    required String baseUrl,
    required String pathAndQuery,
    required PairedHostCredentials creds,
  }) async {
    final wsBase = baseUrl.replaceFirst('http://', 'ws://').replaceFirst('https://', 'wss://');
    final headers = HmacSigner.buildAuthHeaders(
      clientId: creds.clientId,
      clientSecretBase64: creds.clientSecretBase64,
      method: 'GET',
      pathAndQuery: pathAndQuery,
    );

    final wsClient = _createNoDelayWsHttpClient();
    try {
      final socket = await WebSocket.connect(
        '$wsBase$pathAndQuery',
        headers: headers,
        customClient: wsClient,
      ).timeout(const Duration(seconds: 5));

      return IOWebSocketChannel(socket);
    } finally {
      wsClient.close();
    }
  }

  Future<WebSocketChannel> connectControlSocket({
    required String baseUrl,
    required PairedHostCredentials creds,
  }) {
    return connectSignedSocket(
      baseUrl: baseUrl,
      pathAndQuery: '/ws/control',
      creds: creds,
    );
  }

  Map<String, dynamic> _decodeOrThrow(http.Response resp) {
    if (resp.statusCode >= 200 && resp.statusCode < 300) {
      if (resp.body.isEmpty) return {'ok': true};
      final decoded = jsonDecode(resp.body);
      return decoded is Map<String, dynamic> ? decoded : {'data': decoded};
    }
    throw CoreDeckApiException(resp.statusCode, resp.body);
  }

  void dispose() {
    _http.close();
  }
}
