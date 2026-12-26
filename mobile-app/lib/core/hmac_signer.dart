import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Produces HMAC-SHA256 headers matching CoreDeck Windows Agent's HmacAuthVerifier byte-for-byte.
class HmacSigner {
  static const clientHeader = 'X-CoreDeck-Client';
  static const timestampHeader = 'X-CoreDeck-Timestamp';
  static const nonceHeader = 'X-CoreDeck-Nonce';
  static const signatureHeader = 'X-CoreDeck-Signature';
  static const emptyBodySha256Hex =
      'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';

  static final Random _secureRandom = Random.secure();

  static String generateNonceHex({int byteLength = 16}) {
    final sb = StringBuffer();
    for (var i = 0; i < byteLength; i++) {
      sb.write(_secureRandom.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  static String computeBodySha256Hex(List<int> bodyBytes) {
    if (bodyBytes.isEmpty) return emptyBodySha256Hex;
    return sha256.convert(bodyBytes).toString().toLowerCase();
  }

  static String buildCanonicalString({
    required String method,
    required String pathAndQuery,
    required int timestampUnixSeconds,
    required String nonce,
    required String bodySha256Hex,
  }) {
    return '${method.toUpperCase()}\n$pathAndQuery\n$timestampUnixSeconds\n$nonce\n${bodySha256Hex.toLowerCase()}';
  }

  static String computeSignatureHex({
    required Uint8List secretBytes,
    required String method,
    required String pathAndQuery,
    required int timestampUnixSeconds,
    required String nonce,
    required String bodySha256Hex,
  }) {
    final canonical = buildCanonicalString(
      method: method,
      pathAndQuery: pathAndQuery,
      timestampUnixSeconds: timestampUnixSeconds,
      nonce: nonce,
      bodySha256Hex: bodySha256Hex,
    );
    final hmac = Hmac(sha256, secretBytes);
    final digest = hmac.convert(utf8.encode(canonical));
    return digest.toString().toLowerCase();
  }

  static Map<String, String> buildAuthHeaders({
    required String clientId,
    required String clientSecretBase64,
    required String method,
    required String pathAndQuery,
    List<int> bodyBytes = const [],
    int? timestampUnixSeconds,
    String? nonce,
  }) {
    final ts = timestampUnixSeconds ??
        (DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000);
    final effectiveNonce = nonce ?? generateNonceHex();
    final secretBytes = base64Decode(clientSecretBase64);
    final bodyHash = computeBodySha256Hex(bodyBytes);
    final sig = computeSignatureHex(
      secretBytes: secretBytes,
      method: method,
      pathAndQuery: pathAndQuery,
      timestampUnixSeconds: ts,
      nonce: effectiveNonce,
      bodySha256Hex: bodyHash,
    );

    return {
      clientHeader: clientId,
      timestampHeader: ts.toString(),
      nonceHeader: effectiveNonce,
      signatureHeader: sig,
    };
  }
}
