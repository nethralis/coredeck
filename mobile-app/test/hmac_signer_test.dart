import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:qove_mobile/core/hmac_signer.dart';
import 'package:qove_mobile/models/deck_models.dart';

void main() {
  test('HmacSigner matches Windows Agent canonical SHA-256 and HMAC format', () {
    final secretBytes = Uint8List.fromList(utf8.encode('0123456789abcdef0123456789abcdef'));
    final bodyBytes = utf8.encode('{"hello":"qove"}');
    final bodyHash = HmacSigner.computeBodySha256Hex(bodyBytes);

    expect(
      bodyHash,
      '1f17a17a18c7e50c5815eb8c3a233f61241e8361d86f5c6577bd5a9dccd454da',
    );

    final sig = HmacSigner.computeSignatureHex(
      secretBytes: secretBytes,
      method: 'POST',
      pathAndQuery: '/api/v1/test?x=1',
      timestampUnixSeconds: 1798297200,
      nonce: '00112233445566778899aabbccddeeff',
      bodySha256Hex: bodyHash,
    );

    expect(
      sig,
      '958ba3329d187388ec7eee67458f3d0a32d44e57ec50516184838a815a4309aa',
    );

    final headers = HmacSigner.buildAuthHeaders(
      clientId: 'client123',
      clientSecretBase64: base64Encode(secretBytes),
      method: 'POST',
      pathAndQuery: '/api/v1/test?x=1',
      bodyBytes: bodyBytes,
      timestampUnixSeconds: 1798297200,
      nonce: '00112233445566778899aabbccddeeff',
    );

    expect(headers[HmacSigner.clientHeader], 'client123');
    expect(headers[HmacSigner.timestampHeader], '1798297200');
    expect(headers[HmacSigner.nonceHeader], '00112233445566778899aabbccddeeff');
    expect(headers[HmacSigner.signatureHeader], sig);
  });

  test('QrPairingPayload validates format and expiry', () {
    final nowSec = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
    final valid = QrPairingPayload.tryParse({
      'v': 1,
      'app': 'qove',
      'host': 'IDEAPAD',
      'ips': ['192.168.1.10'],
      'port': 51820,
      'pairCode': 'abc123',
      'exp': nowSec + 120,
    });
    expect(valid, isNotNull);
    expect(valid!.isExpired, isFalse);

    final expired = QrPairingPayload.tryParse({
      'v': 1,
      'app': 'qove',
      'host': 'IDEAPAD',
      'ips': ['192.168.1.10'],
      'port': 51820,
      'pairCode': 'abc123',
      'exp': nowSec - 10,
    });
    expect(expired, isNotNull);
    expect(expired!.isExpired, isTrue);

    expect(QrPairingPayload.tryParse({'app': 'other', 'pairCode': 'x'}), isNull);
  });

  test('ConnectionStatusSnapshot badge labels match spec', () {
    expect(const ConnectionStatusSnapshot(mode: TransportMode.lan).badgeLabel, 'ONLINE • LAN');
    expect(const ConnectionStatusSnapshot(mode: TransportMode.usb).badgeLabel, 'ONLINE • USB');
    expect(const ConnectionStatusSnapshot(mode: TransportMode.cloud).badgeLabel, 'ONLINE • CLOUD');
    expect(const ConnectionStatusSnapshot(mode: TransportMode.offline).badgeLabel, 'OFFLINE');
  });
}
