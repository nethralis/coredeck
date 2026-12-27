/// Deterministic offline voice intent parser (Bahasa Indonesia + English) for CoreDeck Jarvis.
/// Runs instantaneously with zero network cost. Includes a pluggable [VoiceIntentFallback]
/// interface (disabled/no-op by default) for future optional local LLM (Ollama) or Free Tier API integration.
enum JarvisIntentType {
  muteMic,
  unmuteMic,
  toggleMic,
  setVolume,
  volumeUp,
  volumeDown,
  lockPc,
  sleepPc,
  shutdownPc,
  restartPc,
  screenshot,
  screenshotAll,
  applyProfile,
  mediaPlayPause,
  mediaNext,
  mediaPrev,
  switchMonitor,
  openApp,
  focusApp,
  closeApp,
  webSearch,
  discordSearchGuild,
  discordJoinVoice,
  discordLeaveVoice,
  chat,
  unknown,
}

class JarvisIntent {
  final JarvisIntentType type;
  final String rawTranscript;
  final String? target;
  final String? secondaryTarget;
  final int? numberValue;
  final bool requiresConfirmation;
  final String? confirmationPrompt;

  const JarvisIntent({
    required this.type,
    required this.rawTranscript,
    this.target,
    this.secondaryTarget,
    this.numberValue,
    this.requiresConfirmation = false,
    this.confirmationPrompt,
  });

  bool get isKnown => type != JarvisIntentType.unknown;
}

/// Optional pluggable fallback interface for future LLM integration (e.g., local Ollama
/// or Free Tier API) invoked ONLY when the local deterministic parser returns [JarvisIntentType.unknown].
/// Default implementation is [NoOpVoiceIntentFallback] (disabled, zero network/CPU overhead).
abstract interface class VoiceIntentFallback {
  bool get isEnabled;
  String get providerName;

  Future<JarvisIntent?> resolve(String transcript, {String locale = 'id_ID'});
}

/// Default no-op fallback (disabled by default — 100% offline & zero cost).
class NoOpVoiceIntentFallback implements VoiceIntentFallback {
  const NoOpVoiceIntentFallback();

  @override
  bool get isEnabled => false;

  @override
  String get providerName => 'disabled';

  @override
  Future<JarvisIntent?> resolve(String transcript, {String locale = 'id_ID'}) async => null;
}

class JarvisIntentParser {
  static const Map<String, String> _appAliases = {
    'google chrome': 'chrome',
    'chrome': 'chrome',
    'krom': 'chrome',
    'browser': 'chrome',
    'discord': 'discord',
    'diskord': 'discord',
    'dc': 'discord',
    'spotify': 'spotify',
    'visual studio code': 'vscode',
    'vs code': 'vscode',
    'vscode': 'vscode',
    'code': 'vscode',
    'antigravity': 'antigravity',
    'anti gravity': 'antigravity',
    'agy': 'antigravity',
    'file explorer': 'explorer',
    'explorer': 'explorer',
    'windows settings': 'settings',
    'settings': 'settings',
    'pengaturan': 'settings',
    'obs studio': 'obs',
    'obs': 'obs',
  };

  /// Parses raw spoken transcript synchronously using fast local ID + EN rules.
  static JarvisIntent parseLocal(String rawTranscript) {
    final original = rawTranscript.trim();
    if (original.isEmpty) {
      return JarvisIntent(type: JarvisIntentType.unknown, rawTranscript: original);
    }

    // Strip optional wake word prefix ("nara ...", "hey nara ...", "oke nara ...", or legacy "jarvis ...")
    var text = original
        .toLowerCase()
        .replaceAll(RegExp(r'[^\w\s%+./-]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    text = text.replaceFirst(RegExp(r'^(hey|hai|halo|oke|ok|hi)?\s*(?:nara|jarvis)\s*'), '').trim();
    if (text.isEmpty) {
      return JarvisIntent(type: JarvisIntentType.unknown, rawTranscript: original);
    }

    // 1. Heavy Power Guardrail Commands (ALWAYS require confirmation!)
    if (RegExp(r'\b(shutdown|shut down|matikan|matiin|turn off|power off)\b').hasMatch(text) &&
        !text.contains('mic') &&
        !text.contains('mik') &&
        !text.contains('suara')) {
      return JarvisIntent(
        type: JarvisIntentType.shutdownPc,
        rawTranscript: original,
        requiresConfirmation: true,
        confirmationPrompt: 'Yakin ingin mematikan laptop sekarang?',
      );
    }
    if (RegExp(r'\b(restart|reboot|mulai ulang|nyalakan ulang)\b').hasMatch(text)) {
      return JarvisIntent(
        type: JarvisIntentType.restartPc,
        rawTranscript: original,
        requiresConfirmation: true,
        confirmationPrompt: 'Yakin ingin restart laptop sekarang?',
      );
    }
    if (RegExp(r'\b(sleep|tidur|tidurkan|standby)\b').hasMatch(text)) {
      return JarvisIntent(
        type: JarvisIntentType.sleepPc,
        rawTranscript: original,
        requiresConfirmation: true,
        confirmationPrompt: 'Yakin ingin menidurkan laptop ke mode Sleep?',
      );
    }
    if (RegExp(r'\b(lock|kunci)\b').hasMatch(text) &&
        (text.contains('pc') || text.contains('laptop') || text.contains('layar') || text.contains('screen') || text == 'lock' || text == 'kunci')) {
      return JarvisIntent(type: JarvisIntentType.lockPc, rawTranscript: original);
    }

    // 2. Discord Voice & Server Commands
    if (RegExp(r'\b(keluar|leave|disconnect|putus)\b.*\b(voice|vc|call|discord)\b').hasMatch(text) ||
        RegExp(r'\b(leave voice|keluar voice|keluar vc)\b').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.discordLeaveVoice, rawTranscript: original);
    }

    final joinVoiceBoth = RegExp(
      r'\b(?:masuk|join|gabung|pindah)\s+(?:voice|vc|channel)?\s*(.+?)\s+(?:di|in|at|server)\s+(?:server\s+)?(.+)$',
    ).firstMatch(text);
    if (joinVoiceBoth != null) {
      final channel = joinVoiceBoth.group(1)?.trim() ?? '';
      final guild = joinVoiceBoth.group(2)?.trim() ?? '';
      if (channel.isNotEmpty && guild.isNotEmpty) {
        return JarvisIntent(
          type: JarvisIntentType.discordJoinVoice,
          rawTranscript: original,
          target: guild,
          secondaryTarget: channel,
        );
      }
    }

    final joinVoiceOnly = RegExp(
      r'\b(?:masuk|join|gabung)\s+(?:voice|vc)\s+(.+)$',
    ).firstMatch(text);
    if (joinVoiceOnly != null) {
      final channel = joinVoiceOnly.group(1)?.trim() ?? '';
      if (channel.isNotEmpty) {
        return JarvisIntent(
          type: JarvisIntentType.discordJoinVoice,
          rawTranscript: original,
          secondaryTarget: channel,
        );
      }
    }

    final searchGuild = RegExp(
      r'\b(?:cari|search|find|buka)\s+server\s+(?:discord\s+)?(.+)$',
    ).firstMatch(text);
    if (searchGuild != null) {
      final guild = searchGuild.group(1)?.trim() ?? '';
      if (guild.isNotEmpty) {
        return JarvisIntent(
          type: JarvisIntentType.discordSearchGuild,
          rawTranscript: original,
          target: guild,
        );
      }
    }

    // 3. Safe Web Search ("cari <kata> di Google/YouTube" or "search <query> on Google/YouTube")
    final searchWithEngine = RegExp(
      r'\b(?:cari|carikan|search|google|putar)\s+(.+?)\s+(?:di|on|in)\s+(youtube|yt|google)\b',
    ).firstMatch(text);
    if (searchWithEngine != null) {
      final q = searchWithEngine.group(1)?.trim() ?? '';
      final rawEng = searchWithEngine.group(2)?.trim() ?? 'google';
      final engine = (rawEng == 'youtube' || rawEng == 'yt') ? 'youtube' : 'google';
      if (q.isNotEmpty) {
        return JarvisIntent(
          type: JarvisIntentType.webSearch,
          rawTranscript: original,
          target: engine,
          secondaryTarget: q,
        );
      }
    }
    final searchEnginePrefix = RegExp(
      r'\b(?:cari|search)\s+(?:di\s+|on\s+)?(youtube|yt|google)\s+(.+)$',
    ).firstMatch(text);
    if (searchEnginePrefix != null) {
      final rawEng = searchEnginePrefix.group(1)?.trim() ?? 'google';
      final q = searchEnginePrefix.group(2)?.trim() ?? '';
      final engine = (rawEng == 'youtube' || rawEng == 'yt') ? 'youtube' : 'google';
      if (q.isNotEmpty) {
        return JarvisIntent(
          type: JarvisIntentType.webSearch,
          rawTranscript: original,
          target: engine,
          secondaryTarget: q,
        );
      }
    }
    final searchGoogleGeneric = RegExp(r'^(?:cari|carikan|search|google)\s+(.+)$').firstMatch(text);
    if (searchGoogleGeneric != null && !text.contains('server')) {
      final q = searchGoogleGeneric.group(1)?.trim() ?? '';
      if (q.isNotEmpty) {
        return JarvisIntent(
          type: JarvisIntentType.webSearch,
          rawTranscript: original,
          target: 'google',
          secondaryTarget: q,
        );
      }
    }

    // 4. Mic Mute / Unmute
    if (RegExp(r'\b(unmute|nyalakan|nyalain|hidupkan|aktifkan|open)\b.*\b(mic|mik|mikrofon|microphone)\b').hasMatch(text) ||
        RegExp(r'\b(mic|mik|mikrofon)\b.*\b(on|nyala|hidup|aktif|unmute)\b').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.unmuteMic, rawTranscript: original);
    }
    if (RegExp(r'\b(mute|bisukan|matikan|matiin|off)\b.*\b(mic|mik|mikrofon|microphone)\b').hasMatch(text) ||
        RegExp(r'\b(mic|mik|mikrofon)\b.*\b(off|mute|mati|bisu)\b').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.muteMic, rawTranscript: original);
    }
    if (text == 'mute' || text == 'toggle mic') {
      return JarvisIntent(type: JarvisIntentType.toggleMic, rawTranscript: original);
    }

    // 5. Volume Control (Volume X%, naik/turun, up/down)
    if (RegExp(r'\b(volume|vol|suara|audio)\b').hasMatch(text)) {
      final numMatch = RegExp(r'\b(\d{1,3})\s*%?').firstMatch(text);
      if (numMatch != null) {
        final pct = int.tryParse(numMatch.group(1)!)?.clamp(0, 100);
        if (pct != null) {
          return JarvisIntent(
            type: JarvisIntentType.setVolume,
            rawTranscript: original,
            numberValue: pct,
          );
        }
      }
      if (RegExp(r'\b(naik|naikkan|naikin|besar|besarkan|keras|keraskan|tambah|up|increase|louder|higher)\b').hasMatch(text)) {
        return JarvisIntent(type: JarvisIntentType.volumeUp, rawTranscript: original);
      }
      if (RegExp(r'\b(turun|turunkan|turunin|kecil|kecilkan|pelan|pelankan|kurang|down|decrease|lower|quieter)\b').hasMatch(text)) {
        return JarvisIntent(type: JarvisIntentType.volumeDown, rawTranscript: original);
      }
    }

    // 6. Screenshot (all screens first, then single primary screen)
    if (RegExp(r'\b(screenshot|screen shot|tangkap layar|ss|foto layar)\b').hasMatch(text)) {
      if (RegExp(r'\b(semua|all|seluruh|kedua|multi|dua monitor|2 monitor|all screens|both)\b').hasMatch(text)) {
        return JarvisIntent(type: JarvisIntentType.screenshotAll, rawTranscript: original);
      }
      return JarvisIntent(type: JarvisIntentType.screenshot, rawTranscript: original);
    }
    if (RegExp(r'\b(semua|all)\s+(layar|monitor|screen)\b').hasMatch(text) &&
        RegExp(r'\b(ss|screenshot|foto|tangkap|capture)\b').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.screenshotAll, rawTranscript: original);
    }

    // 7. Quick Profiles (Mode Gaming / Kerja / Nonton)
    if (RegExp(r'\b(mode|profile|profil)\b').hasMatch(text)) {
      if (RegExp(r'\b(gaming|game|main)\b').hasMatch(text)) {
        return JarvisIntent(type: JarvisIntentType.applyProfile, rawTranscript: original, target: 'gaming');
      }
      if (RegExp(r'\b(kerja|work|coding|fokus)\b').hasMatch(text)) {
        return JarvisIntent(type: JarvisIntentType.applyProfile, rawTranscript: original, target: 'work');
      }
      if (RegExp(r'\b(nonton|watch|film|movie|cinema)\b').hasMatch(text)) {
        return JarvisIntent(type: JarvisIntentType.applyProfile, rawTranscript: original, target: 'watch');
      }
    }

    // 8. Monitor Switching / Window Move (Monitor 1 / Monitor 2)
    if (RegExp(r'\b(monitor|layar|display)\b').hasMatch(text)) {
      if (RegExp(r'\b(1|satu|utama|primary|kiri|left)\b').hasMatch(text)) {
        return JarvisIntent(type: JarvisIntentType.switchMonitor, rawTranscript: original, numberValue: 0);
      }
      if (RegExp(r'\b(2|dua|kedua|virtual|kanan|right)\b').hasMatch(text)) {
        return JarvisIntent(type: JarvisIntentType.switchMonitor, rawTranscript: original, numberValue: 1);
      }
    }

    // 9. Media Controls (Pause / Play / Next / Prev)
    if (RegExp(r'\b(next|selanjutnya|berikutnya|skip|lanjut lagu)\b').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.mediaNext, rawTranscript: original);
    }
    if (RegExp(r'\b(prev|previous|sebelumnya|kembali lagu)\b').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.mediaPrev, rawTranscript: original);
    }
    if (RegExp(r'\b(pause|play|jeda|lanjutkan|resume|putar musik|stop musik)\b').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.mediaPlayPause, rawTranscript: original);
    }

    // 10. Whitelisted App Open / Focus / Close
    final matchedApp = _matchWhitelistedApp(text);
    if (matchedApp != null) {
      if (RegExp(r'\b(tutup|close|exit|keluar|matikan|kill)\b').hasMatch(text)) {
        return JarvisIntent(type: JarvisIntentType.closeApp, rawTranscript: original, target: matchedApp);
      }
      if (RegExp(r'\b(fokus|focus|pindah ke|switch to|tampilkan|show)\b').hasMatch(text)) {
        return JarvisIntent(type: JarvisIntentType.focusApp, rawTranscript: original, target: matchedApp);
      }
      if (RegExp(r'\b(buka|bukain|open|launch|jalankan|start)\b').hasMatch(text) || text == matchedApp) {
        return JarvisIntent(type: JarvisIntentType.openApp, rawTranscript: original, target: matchedApp);
      }
    }

    return JarvisIntent(type: JarvisIntentType.unknown, rawTranscript: original);
  }

  /// Resolves a transcript using the instant local parser first, and ONLY delegates to
  /// [fallback] if the local parser returns [JarvisIntentType.unknown] and fallback is enabled.
  static Future<JarvisIntent> resolve(
    String rawTranscript, {
    VoiceIntentFallback fallback = const NoOpVoiceIntentFallback(),
    String locale = 'id_ID',
  }) async {
    final local = parseLocal(rawTranscript);
    if (local.isKnown || !fallback.isEnabled) {
      return local;
    }
    final llmResult = await fallback.resolve(rawTranscript, locale: locale);
    return llmResult ?? local;
  }

  /// Maps a safe JSON intent payload returned by Windows Agent Ollama (`qwen2.5:3b`)
  /// into a strongly-typed [JarvisIntent] while preserving heavy-command guardrails.
  static JarvisIntent? fromOllamaJson(String rawTranscript, Map<String, dynamic>? json) {
    if (json == null || json['ok'] != true) return null;
    final intentName = (json['intent'] ?? '').toString().trim();
    final target = json['target']?.toString().trim();
    final secondary = json['secondaryTarget']?.toString().trim();
    final numVal = json['numberValue'] is int
        ? json['numberValue'] as int
        : int.tryParse('${json['numberValue']}');
    final reply = json['reply']?.toString().trim();

    final type = switch (intentName) {
      'muteMic' => JarvisIntentType.muteMic,
      'unmuteMic' => JarvisIntentType.unmuteMic,
      'toggleMic' => JarvisIntentType.toggleMic,
      'setVolume' => JarvisIntentType.setVolume,
      'volumeUp' => JarvisIntentType.volumeUp,
      'volumeDown' => JarvisIntentType.volumeDown,
      'lockPc' => JarvisIntentType.lockPc,
      'sleepPc' => JarvisIntentType.sleepPc,
      'shutdownPc' => JarvisIntentType.shutdownPc,
      'restartPc' => JarvisIntentType.restartPc,
      'screenshot' => JarvisIntentType.screenshot,
      'screenshotAll' => JarvisIntentType.screenshotAll,
      'applyProfile' => JarvisIntentType.applyProfile,
      'mediaPlayPause' => JarvisIntentType.mediaPlayPause,
      'mediaNext' => JarvisIntentType.mediaNext,
      'mediaPrev' => JarvisIntentType.mediaPrev,
      'switchMonitor' => JarvisIntentType.switchMonitor,
      'openApp' => JarvisIntentType.openApp,
      'focusApp' => JarvisIntentType.focusApp,
      'closeApp' => JarvisIntentType.closeApp,
      'webSearch' => JarvisIntentType.webSearch,
      'discordSearchGuild' => JarvisIntentType.discordSearchGuild,
      'discordJoinVoice' => JarvisIntentType.discordJoinVoice,
      'discordLeaveVoice' => JarvisIntentType.discordLeaveVoice,
      'reply' || 'chat' => JarvisIntentType.chat,
      _ => JarvisIntentType.unknown,
    };

    if (type == JarvisIntentType.unknown) return null;

    final requiresConfirm = type == JarvisIntentType.shutdownPc ||
        type == JarvisIntentType.restartPc ||
        type == JarvisIntentType.sleepPc;
    final confirmPrompt = switch (type) {
      JarvisIntentType.shutdownPc => 'Yakin ingin mematikan laptop sekarang?',
      JarvisIntentType.restartPc => 'Yakin ingin restart laptop sekarang?',
      JarvisIntentType.sleepPc => 'Yakin ingin menidurkan laptop ke mode Sleep?',
      _ => null,
    };

    return JarvisIntent(
      type: type,
      rawTranscript: rawTranscript,
      target: target,
      secondaryTarget: type == JarvisIntentType.chat ? reply : secondary,
      numberValue: numVal,
      requiresConfirmation: requiresConfirm,
      confirmationPrompt: confirmPrompt,
    );
  }

  static String? _matchWhitelistedApp(String text) {
    for (final entry in _appAliases.entries) {
      if (RegExp('\\b${RegExp.escape(entry.key)}\\b').hasMatch(text)) {
        return entry.value;
      }
    }
    return null;
  }
}
