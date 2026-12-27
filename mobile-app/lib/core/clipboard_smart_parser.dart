/// Pure detector for actionable URLs and OTP verification codes in incoming clipboard text.
class ClipboardSmartMatches {
  final List<String> urls;
  final List<String> otpCodes;

  const ClipboardSmartMatches({
    this.urls = const [],
    this.otpCodes = const [],
  });

  bool get isEmpty => urls.isEmpty && otpCodes.isEmpty;
  bool get isNotEmpty => !isEmpty;
}

class ClipboardSmartParser {
  static final RegExp _urlRegex = RegExp(
    r'(?:https?:\/\/|www\.)[^\s<>"{}|\\^`\[\]]+',
    caseSensitive: false,
  );

  static final RegExp _otpKeywordRegex = RegExp(
    r'\b(otp|kode|code|verifikasi|verification|verify|pin|token|passcode|login|masuk|auth|rahasia|security|2fa|mfa|sandi|konfirmasi)\b',
    caseSensitive: false,
  );

  // Matches 4-8 digits OR grouped 3+3 / 4+4 digits (e.g. "123-456", "123 456")
  static final RegExp _digitTokenRegex = RegExp(
    r'(?<![\d/.-])(?:\d{3}[-\s]\d{3}|\d{4}[-\s]\d{4}|\d{4,8})(?![\d])',
  );

  static final RegExp _dateLikeRegex = RegExp(
    r'\b(?:\d{4}[-/]\d{1,2}[-/]\d{1,2}|\d{1,2}[-/]\d{1,2}[-/]\d{2,4})\b',
  );

  static final RegExp _standaloneOtpRegex = RegExp(
    r'^\s*(?:\d{3}[-\s]\d{3}|\d{4}[-\s]\d{4}|\d{4,8})\s*$',
  );

  static ClipboardSmartMatches parse(String? text) {
    if (text == null || text.trim().isEmpty) {
      return const ClipboardSmartMatches();
    }

    final urls = <String>[];
    final seenUrls = <String>{};
    var textWithoutUrls = text;

    for (final m in _urlRegex.allMatches(text)) {
      var raw = m.group(0) ?? '';
      textWithoutUrls = textWithoutUrls.replaceAll(raw, ' ');
      raw = _trimTrailingPunctuation(raw);
      if (raw.isEmpty) continue;

      final normalized = raw.toLowerCase().startsWith('www.') ? 'https://$raw' : raw;
      final uri = Uri.tryParse(normalized);
      if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https') || uri.host.isEmpty || !uri.host.contains('.')) {
        continue;
      }
      if (seenUrls.add(normalized)) {
        urls.add(normalized);
        if (urls.length >= 3) break;
      }
    }

    final otps = <String>[];
    final seenOtps = <String>{};

    // Strip date strings before OTP detection so "2026-12-27" doesn't match "2026"
    final cleanedForOtp = textWithoutUrls.replaceAll(_dateLikeRegex, ' ');
    final trimmed = cleanedForOtp.trim();

    if (_standaloneOtpRegex.hasMatch(trimmed)) {
      final digits = trimmed.replaceAll(RegExp(r'[^0-9]'), '');
      if (digits.length >= 4 && digits.length <= 8 && !_looksLikeStandaloneYear(digits, hasKeyword: false)) {
        otps.add(digits);
      }
    } else if (_otpKeywordRegex.hasMatch(cleanedForOtp)) {
      for (final m in _digitTokenRegex.allMatches(cleanedForOtp)) {
        final raw = m.group(0) ?? '';
        final digits = raw.replaceAll(RegExp(r'[^0-9]'), '');
        if (digits.length < 4 || digits.length > 8) continue;
        // Skip common phone prefix if 8+ digits or standalone year unless 6 digits
        if (_looksLikeStandaloneYear(digits, hasKeyword: false) && digits.length == 4) {
          // Allow 4-digit year only if directly adjacent to keyword (e.g. "PIN: 2025")
          final beforeStart = (m.start - 20).clamp(0, cleanedForOtp.length);
          final before = cleanedForOtp.substring(beforeStart, m.start);
          if (!_otpKeywordRegex.hasMatch(before)) continue;
        }
        if (seenOtps.add(digits)) {
          otps.add(digits);
          if (otps.length >= 2) break;
        }
      }
    }

    return ClipboardSmartMatches(urls: urls, otpCodes: otps);
  }

  static String shortDisplayHost(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return url;
    final host = uri.host.replaceFirst(RegExp(r'^www\.'), '');
    return host.length > 26 ? '${host.substring(0, 23)}...' : host;
  }

  static String _trimTrailingPunctuation(String input) {
    var s = input;
    while (s.isNotEmpty) {
      final last = s[s.length - 1];
      if ('.,;:!?)]}\'"'.contains(last)) {
        // Keep ')' if balanced inside URL (e.g., Wikipedia links)
        if (last == ')' && '('.allMatches(s).length >= ')'.allMatches(s).length) {
          break;
        }
        s = s.substring(0, s.length - 1);
      } else {
        break;
      }
    }
    return s;
  }

  static bool _looksLikeStandaloneYear(String digits, {required bool hasKeyword}) {
    if (hasKeyword || digits.length != 4) return false;
    final n = int.tryParse(digits);
    return n != null && n >= 1900 && n <= 2099;
  }
}
