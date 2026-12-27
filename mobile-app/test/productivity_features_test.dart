import 'package:flutter_test/flutter_test.dart';

import 'package:coredeck_mobile/core/clipboard_smart_parser.dart';
import 'package:coredeck_mobile/core/quick_profiles.dart';
import 'package:coredeck_mobile/models/deck_feature_models.dart';
import 'package:coredeck_mobile/models/deck_models.dart';

void main() {
  group('ClipboardSmartParser', () {
    test('detects https/http/www URLs and trims trailing punctuation', () {
      final matches = ClipboardSmartParser.parse(
        'Cek repo di https://github.com/nethralis/coredeck/releases. Atau www.google.com/search?q=coredeck!',
      );
      expect(matches.urls, [
        'https://github.com/nethralis/coredeck/releases',
        'https://www.google.com/search?q=coredeck',
      ]);
      expect(ClipboardSmartParser.shortDisplayHost(matches.urls.first), 'github.com');
    });

    test('detects OTP codes from Indonesian/English verification messages and standalone digits', () {
      final indo = ClipboardSmartParser.parse(
        'Kode OTP verifikasi Anda adalah 849201. Jangan bagikan kepada siapapun.',
      );
      expect(indo.otpCodes, ['849201']);

      final dashed = ClipboardSmartParser.parse('Your login verification code: 482-910');
      expect(dashed.otpCodes, ['482910']);

      final standalone = ClipboardSmartParser.parse('  739104  ');
      expect(standalone.otpCodes, ['739104']);
    });

    test('avoids false positives on dates, years, phone numbers, and URLs', () {
      final dateOnly = ClipboardSmartParser.parse('Jadwal meeting 2026-12-27 jam 10:00');
      expect(dateOnly.otpCodes, isEmpty);

      final yearOnly = ClipboardSmartParser.parse('2026');
      expect(yearOnly.otpCodes, isEmpty);

      final phoneOnly = ClipboardSmartParser.parse('Hubungi 081234567890 ya');
      expect(phoneOnly.otpCodes, isEmpty);

      final urlWithDigits = ClipboardSmartParser.parse('Lihat https://example.com/otp/123456 sekarang');
      expect(urlWithDigits.urls, ['https://example.com/otp/123456']);
      expect(urlWithDigits.otpCodes, isEmpty);
    });
  });

  group('DeckQuickProfile', () {
    test('resolves audio output by saved id first, then keyword fallback', () {
      const outputs = [
        AudioOutputDevice(id: 'dev-spk', name: 'Speakers (Realtek Audio)', isDefault: true),
        AudioOutputDevice(id: 'dev-hs', name: 'HyperX Cloud Headset', isDefault: false),
      ];

      final work = QuickProfilesStore.defaults.firstWhere((p) => p.id == 'work');
      final watch = QuickProfilesStore.defaults.firstWhere((p) => p.id == 'watch');

      expect(work.resolveAudioOutput(outputs)?.id, 'dev-hs');
      expect(watch.resolveAudioOutput(outputs)?.id, 'dev-spk');

      final customWork = work.copyWith(audioDeviceId: 'dev-spk', audioDeviceName: 'Speakers');
      expect(customWork.resolveAudioOutput(outputs)?.id, 'dev-spk');
    });

    test('parses hotkey tokens and applies overrides cleanly', () {
      final gaming = QuickProfilesStore.defaults.firstWhere((p) => p.id == 'gaming');
      expect(gaming.parseHotkeyTokens(), ['WIN', 'G']);

      final updated = gaming.applyOverride({
        'muteMic': true,
        'masterVolume': 50,
        'hotkeyPayload': 'CTRL+SHIFT+M',
      });
      expect(updated.muteMic, isTrue);
      expect(updated.masterVolume, 50);
      expect(updated.parseHotkeyTokens(), ['CTRL', 'SHIFT', 'M']);
    });
  });

  test('ConnectionStatusSnapshot preserves agentVersion in copyWith', () {
    const snap = ConnectionStatusSnapshot(
      mode: TransportMode.usb,
      hostName: 'IDEAPAD',
      agentVersion: '0.6.0',
    );
    final updated = snap.copyWith(latencyMs: 2);
    expect(updated.agentVersion, '0.6.0');
    expect(updated.latencyMs, 2);
  });
}
