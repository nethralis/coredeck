/// Deterministic offline voice intent parser (Bahasa Indonesia + English) for CoreDeck Nara.
/// Runs instantaneously with zero network cost. Includes a pluggable [VoiceIntentFallback]
/// interface for cloud/LLM resolution (Gemini Flash / Groq via Windows Agent) including
/// multi-step `actions[]` execution while preserving heavy-command confirmation guardrails.
enum JarvisIntentType {
  muteMic,
  unmuteMic,
  toggleMic,
  setVolume,
  volumeUp,
  volumeDown,
  setAudioOutput,
  reloadExtension,
  setAiProvider,
  togglePhoneMic,
  undoLastAction,
  getSystemStatus,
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
  closeTab,
  pressKey,
  windowAction,
  saveMemory,
  scanScreen,
  clickOnScreen,
  scrollUp,
  scrollDown,
  scrollLeft,
  scrollRight,
  scrollSensitivityUp,
  scrollSensitivityDown,
  webSearch,
  openUrl,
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
  final String? reply;
  final List<JarvisIntent> actions;

  const JarvisIntent({
    required this.type,
    required this.rawTranscript,
    this.target,
    this.secondaryTarget,
    this.numberValue,
    this.requiresConfirmation = false,
    this.confirmationPrompt,
    this.reply,
    this.actions = const [],
  });

  bool get isKnown => type != JarvisIntentType.unknown || actions.isNotEmpty;
  bool get isMultiStep => actions.length > 1;
}

/// Optional pluggable fallback interface for LLM integration (Gemini Flash / Groq via Windows Agent)
/// invoked when the local deterministic parser returns [JarvisIntentType.unknown].
/// Default implementation is [NoOpVoiceIntentFallback] (disabled, zero network/CPU overhead).
abstract interface class VoiceIntentFallback {
  bool get isEnabled;
  String get providerName;

  Future<JarvisIntent?> resolve(
    String transcript, {
    String locale = 'id_ID',
    List<Map<String, String>> history = const [],
  });
}

/// Default no-op fallback (disabled by default — 100% offline & zero cost).
class NoOpVoiceIntentFallback implements VoiceIntentFallback {
  const NoOpVoiceIntentFallback();

  @override
  bool get isEnabled => false;

  @override
  String get providerName => 'disabled';

  @override
  Future<JarvisIntent?> resolve(
    String transcript, {
    String locale = 'id_ID',
    List<Map<String, String>> history = const [],
  }) async =>
      null;
}

class JarvisIntentParser {
  static const Map<String, String> _appAliases = {
    'helium browser': 'helium',
    'helium': 'helium',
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
    if (RegExp(r'\b(restart|reboot|mulai ulang|nyalakan ulang)\b').hasMatch(text) &&
        !text.contains('extension') &&
        !text.contains('ekstensi')) {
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

    // 1b. Deterministic 0-token Fast-Path: reload_extension, set_ai_provider, toggle_phone_mic, set_audio_output
    if (RegExp(r'\b(?:reload|muat\s+ulang|refresh|restart)\s+(?:browser\s+|chrome\s+|helium\s+|coredeck\s+)?(?:extension|ekstensi|ext)\b').hasMatch(text) ||
        RegExp(r'\b(?:extension|ekstensi)\s+(?:reload|refresh|restart)\b').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.reloadExtension, rawTranscript: original);
    }

    String? targetAiProvider;
    if (RegExp(r'^(?:(?:mode|provider|ai)\s+(?:auto|smart\s+hybrid)|(?:auto|smart\s+hybrid)\s+mode|(?:ganti|pindah|ubah|switch|set|pakai|pake|use)\s+(?:ke\s+|to\s+|provider\s+|model\s+|ai\s+)*(?:mode\s+)?(?:auto|smart\s+hybrid))$').hasMatch(text)) {
      targetAiProvider = 'auto';
    } else if (RegExp(r'^(?:(?:mode|provider|ai)\s+groq|groq\s+mode|(?:ganti|pindah|ubah|switch|set|pakai|pake|use)\s+(?:ke\s+|to\s+|provider\s+|model\s+|ai\s+)*(?:mode\s+)?groq)$').hasMatch(text)) {
      targetAiProvider = 'groq';
    } else if (RegExp(r'^(?:(?:mode|provider|ai)\s+gemini|gemini\s+mode|(?:ganti|pindah|ubah|switch|set|pakai|pake|use)\s+(?:ke\s+|to\s+|provider\s+|model\s+|ai\s+)*(?:mode\s+)?gemini)$').hasMatch(text)) {
      targetAiProvider = 'gemini';
    } else if (RegExp(r'^(?:(?:mode|provider|ai)\s+open\s*router|open\s*router\s+mode|(?:ganti|pindah|ubah|switch|set|pakai|pake|use)\s+(?:ke\s+|to\s+|provider\s+|model\s+|ai\s+)*(?:mode\s+)?open\s*router)$').hasMatch(text)) {
      targetAiProvider = 'openrouter';
    }
    if (targetAiProvider != null) {
      return JarvisIntent(
        type: JarvisIntentType.setAiProvider,
        rawTranscript: original,
        target: targetAiProvider,
      );
    }

    final mentionsPhoneMic =
        RegExp(r'\b(?:mic|mik|mikrofon|microphone)\s+(?:hp|hape|handphone|ponsel|phone)\b').hasMatch(text) ||
        RegExp(r'\b(?:phone|hp|hape|handphone)\s+(?:mic|mik|mikrofon|microphone)\b').hasMatch(text);
    if (mentionsPhoneMic) {
      final state = RegExp(r'\b(?:off|mati|matikan|matiin|nonaktif|nonaktifkan|disable|stop|tutup)\b').hasMatch(text)
          ? 'off'
          : (RegExp(r'\b(?:on|nyala|nyalakan|nyalain|hidup|hidupkan|aktif|aktifkan|enable|start|buka)\b').hasMatch(text)
              ? 'on'
              : 'toggle');
      return JarvisIntent(
        type: JarvisIntentType.togglePhoneMic,
        rawTranscript: original,
        target: state,
      );
    }

    if (!RegExp(r'\b(?:mic|mik|mikrofon|microphone)\b').hasMatch(text)) {
      String? audioMode;
      if (RegExp(r'^(?:(?:pindah|ganti|ubah|switch|set|pakai|pake|output|audio|suara|speaker)\s+)*(?:ke\s+|to\s+)?(?:speaker\s+|audio\s+|suara\s+|output\s+)?(?:both|keduanya|pc\s*(?:\+|dan|and)\s*(?:hp|phone)|(?:hp|phone)\s*(?:\+|dan|and)\s*pc)$').hasMatch(text) ||
          RegExp(r'\b(?:audio|speaker|suara|output)\s+(?:ke\s+|to\s+)?(?:both|keduanya|pc\s*(?:\+|dan|and)\s*(?:hp|phone)|(?:hp|phone)\s*(?:\+|dan|and)\s*pc)\b').hasMatch(text)) {
        audioMode = 'both';
      } else if (RegExp(r'\b(?:speaker|audio|suara|output)\s+(?:ke\s+|di\s+|to\s+)?(?:hp|hape|phone|handphone|ponsel|mobile)\b').hasMatch(text) ||
          RegExp(r'\b(?:pindah|ganti|ubah|switch|set|alihkan|routing|route)\s+(?:(?:output|audio|suara|speaker)\s+)?(?:ke\s+|to\s+)(?:speaker\s+)?(?:hp|hape|phone|handphone|ponsel|mobile)\b').hasMatch(text) ||
          RegExp(r'^(?:phone|hp)\s+(?:speaker|audio|output)$').hasMatch(text)) {
        audioMode = 'phone';
      } else if (RegExp(r'\b(?:speaker|audio|suara|output)\s+(?:ke\s+|di\s+|to\s+)?(?:pc|laptop|komputer|desktop)\b').hasMatch(text) ||
          RegExp(r'\b(?:pindah|ganti|ubah|switch|set|alihkan|routing|route)\s+(?:(?:output|audio|suara|speaker)\s+)?(?:ke\s+|to\s+)(?:speaker\s+)?(?:pc|laptop|komputer|desktop)\b').hasMatch(text) ||
          RegExp(r'^(?:pc|laptop)\s+(?:speaker|audio|output)$').hasMatch(text)) {
        audioMode = 'pc';
      }
      if (audioMode != null) {
        return JarvisIntent(
          type: JarvisIntentType.setAudioOutput,
          rawTranscript: original,
          target: audioMode,
        );
      }
    }

    // 1c. Deterministic Fast-Path: undo_last_action & get_system_status
    if (RegExp(r'^(?:undo(?:\s+last(?:\s+action)?)?|batalkan\s+(?:aksi\s+)?(?:terakhir|tadi)|balikin\s+(?:yang\s+)?tadi|buka\s+(?:lagi|ulang)\s+tab\s+(?:tadi|terakhir)|reopen\s+(?:last\s+)?tab)$').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.undoLastAction, rawTranscript: original);
    }
    if (RegExp(r'^(?:(?:cek|lihat|check|get|show)\s+)?(?:status\s+(?:sistem|system|pc|laptop)|system\s+status|suhu\s+(?:laptop|pc|cpu|gpu)|cek\s+(?:suhu|ram|baterai|battery|cpu|dgpu))$').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.getSystemStatus, rawTranscript: original);
    }

    // 2. Universal Screen Scan ("scan", "scan layar", "pindai layar", "scan screen")
    if (RegExp(r'^(?:scan|pindai)(?:\s+(?:layar|screen|halaman|page|ini|sekarang))?$').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.scanScreen, rawTranscript: original, numberValue: 0);
    }

    // 2a. Save Memory guided trigger ("save memory", "simpan memory", "ingat ini")
    final saveMemMatch = RegExp(
      r'^(?:save\s+memory|simpan\s+memory|simpan\s+memori|ingat\s+ini|remember\s+this)(?:\s+(.+))?$',
    ).firstMatch(text);
    if (saveMemMatch != null) {
      return JarvisIntent(
        type: JarvisIntentType.saveMemory,
        rawTranscript: original,
        target: saveMemMatch.group(1)?.trim(),
      );
    }

    // 2a2. Instant Local (<50ms) Window & Fullscreen / Key Actions
    if (RegExp(r'^(?:fullscreen|full screen|layar penuh|f11|tekan f11|press f11)$').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.pressKey, rawTranscript: original, target: 'F11');
    }
    if (RegExp(r'^(?:minimize|minimise|kecilkan|sembunyikan)(?:\s+(?:window|jendela|layar|app|ini|sekarang))?$').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.windowAction, rawTranscript: original, target: 'minimize');
    }
    if (RegExp(r'^(?:maximize|maximise|besarkan|perbesar|maksimalkan)(?:\s+(?:window|jendela|layar|app|ini|sekarang))?$').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.windowAction, rawTranscript: original, target: 'maximize');
    }
    if (RegExp(r'^(?:restore|kembalikan)(?:\s+(?:window|jendela|ukuran))?$').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.windowAction, rawTranscript: original, target: 'restore');
    }
    final comboKeyMatch = RegExp(
      r'^(?:(?:do|hit|send|press|tekan|pencet)\s+)?((?:(?:ctrl|control|alt|shift|win|windows)\s*(?:\+|\s+)\s*)+(?:f(?:1[0-2]|[1-9])|esc|escape|enter|tab|space|backspace|delete|del|up|down|left|right|home|end|pgup|pgdn|[a-z0-9]))$',
    ).firstMatch(text);
    if (comboKeyMatch != null) {
      final normalized = _normalizeKeyCombo(comboKeyMatch.group(1) ?? '');
      if (normalized.isNotEmpty) {
        return JarvisIntent(type: JarvisIntentType.pressKey, rawTranscript: original, target: normalized);
      }
    }
    final quickKeyMatch = RegExp(
      r'^(?:do|hit|send|press|tekan|pencet)\s+(f(?:1[0-2]|[1-9])|esc|escape|enter|tab|space|backspace|delete|del|up|down|left|right|[a-z0-9])$',
    ).firstMatch(text);
    if (quickKeyMatch != null) {
      final normalized = _normalizeKeyCombo(quickKeyMatch.group(1) ?? '');
      if (normalized.isNotEmpty) {
        return JarvisIntent(type: JarvisIntentType.pressKey, rawTranscript: original, target: normalized);
      }
    }

    // 2b. Instant 0ms SendInput Scroll & Adaptive Scroll Sensitivity (zero AI quota!)
    if (RegExp(
      r'^(?:kurang jauh|scroll kurang jauh|lebih jauh|scroll lebih jauh|naikin sensitivitas scroll|naikkan sensitivitas scroll|tambah sensitivitas scroll|more scroll|increase scroll(?: sensitivity)?)$',
    ).hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.scrollSensitivityUp, rawTranscript: original);
    }
    if (RegExp(
      r'^(?:kecepetan|kebanyakan|kejauhan|scroll kecepetan|scroll kejauhan|turunin sensitivitas scroll|turunkan sensitivitas scroll|kurangi sensitivitas scroll|less scroll|decrease scroll(?: sensitivity)?)$',
    ).hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.scrollSensitivityDown, rawTranscript: original);
    }
    if (RegExp(r'^(?:scroll|gulir|geser)\s+(?:ke\s+)?(?:bawah|down)$').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.scrollDown, rawTranscript: original);
    }
    if (RegExp(r'^(?:scroll|gulir|geser)\s+(?:ke\s+)?(?:atas|up)$').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.scrollUp, rawTranscript: original);
    }
    if (RegExp(r'^(?:scroll|gulir|geser)\s+(?:ke\s+)?(?:kiri|left)$').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.scrollLeft, rawTranscript: original);
    }
    if (RegExp(r'^(?:scroll|gulir|geser)\s+(?:ke\s+)?(?:kanan|right)$').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.scrollRight, rawTranscript: original);
    }

    // Defer explicit multi-step chains ("buka helium lalu cari ...", "open helium and then close tab")
    // or vision/screen-click/contextual sentences ("play the second video", "click subscribe", etc.)
    // directly to Gemini Flash so local regex NEVER hijacks natural commands.
    if (_looksLikeMultiStepCommand(text) || _looksLikeScreenVisionOrContextualCommand(text)) {
      return JarvisIntent(type: JarvisIntentType.unknown, rawTranscript: original);
    }

    if (RegExp(r'^(?:lock|kunci)(?:\s+(?:pc|laptop|layar|screen|komputer))?$').hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.lockPc, rawTranscript: original);
    }

    // 2. Close Browser Tab (MUST run before Close App so "tutup tab" NEVER closes the whole browser!)
    if (RegExp(
      r'^(?:tutup|close)\s+(?:the\s+|this\s+|current\s+|browser\s+|active\s+)?tab(?:\s+(?:ini|sekarang|browser|chrome|helium))?$',
    ).hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.closeTab, rawTranscript: original);
    }

    // 3. Discord Voice & Server Commands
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

    // 4. Safe Web Search ("cari <kata> di Google/YouTube" or "search <query> on Google/YouTube")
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

    // 5. Mic Mute / Unmute
    if (RegExp(r'\b(unmute|nyalakan|nyalain|hidupkan|aktifkan|open)\b.*\b(mic|mik|mikrofon|microphone)\b')
            .hasMatch(text) ||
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

    // 6. Volume Control (Volume X%, naik/turun, up/down)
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
      if (RegExp(r'\b(naik|naikkan|naikin|besar|besarkan|keras|keraskan|tambah|up|increase|louder|higher)\b')
          .hasMatch(text)) {
        return JarvisIntent(type: JarvisIntentType.volumeUp, rawTranscript: original);
      }
      if (RegExp(r'\b(turun|turunkan|turunin|kecil|kecilkan|pelan|pelankan|kurang|down|decrease|lower|quieter)\b')
          .hasMatch(text)) {
        return JarvisIntent(type: JarvisIntentType.volumeDown, rawTranscript: original);
      }
    }

    // 7. Screenshot (all screens first, then single primary screen)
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

    // 8. Quick Profiles (Mode Gaming / Kerja / Nonton)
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

    // 9. Monitor Switching / Window Move (Monitor 1 / Monitor 2)
    if (RegExp(r'\b(monitor|layar|display)\b').hasMatch(text)) {
      if (RegExp(r'\b(1|satu|utama|primary|kiri|left)\b').hasMatch(text)) {
        return JarvisIntent(type: JarvisIntentType.switchMonitor, rawTranscript: original, numberValue: 0);
      }
      if (RegExp(r'\b(2|dua|kedua|virtual|kanan|right)\b').hasMatch(text)) {
        return JarvisIntent(type: JarvisIntentType.switchMonitor, rawTranscript: original, numberValue: 1);
      }
    }

    // 10. Media Controls — STRICT exact short commands ONLY (never hijack "play the second video"!)
    if (RegExp(
      r'^(?:next|next song|next track|skip|skip lagu|lagu selanjutnya|lagu berikutnya|lanjut lagu)$',
    ).hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.mediaNext, rawTranscript: original);
    }
    if (RegExp(
      r'^(?:prev|previous|previous song|previous track|lagu sebelumnya|kembali lagu)$',
    ).hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.mediaPrev, rawTranscript: original);
    }
    if (RegExp(
      r'^(?:pause|play|play pause|jeda|lanjutkan|resume|putar musik|stop musik|pause musik|jeda musik|play music|pause music)$',
    ).hasMatch(text)) {
      return JarvisIntent(type: JarvisIntentType.mediaPlayPause, rawTranscript: original);
    }

    // 11. Whitelisted App Open / Focus / Close — STRICT exact short command ONLY (no extra clauses!)
    final exactApp = _matchExactAppCommand(text);
    if (exactApp != null) {
      return JarvisIntent(
        type: exactApp.type,
        rawTranscript: original,
        target: exactApp.appId,
      );
    }

    return JarvisIntent(type: JarvisIntentType.unknown, rawTranscript: original);
  }

  static String _normalizeKeyCombo(String raw) {
    final tokens = raw
        .trim()
        .toLowerCase()
        .split(RegExp(r'[\s+]+'))
        .where((t) => t.isNotEmpty)
        .map((t) => switch (t) {
              'control' => 'CTRL',
              'windows' => 'WIN',
              'escape' => 'ESC',
              'del' => 'DELETE',
              _ => t.toUpperCase(),
            })
        .toList();
    return tokens.join('+');
  }

  static bool _looksLikeMultiStepCommand(String text) {
    final connector = RegExp(
      r'\b(lalu|terus|kemudian|habis itu|trus|and then|then)\b|\b(dan|and)\s+(?:buka|bukain|tutup|cari|carikan|putar|mute|unmute|screenshot|ss|pindah|set|atur|open|close|search|play|pause|lock|click|klik|pencet)\b',
    );
    return connector.hasMatch(text);
  }

  static bool _looksLikeScreenVisionOrContextualCommand(String text) {
    return RegExp(
      r'\b(video|tombol|button|klik|click|pencet|tekan|tap|subscribe|like|comment|komentar|thumbnail|iklan|ads?|first|second|third|pertama|kedua|ketiga|paling atas|di atas|di bawah|kanan|kiri|yang ini|yang itu)\b',
    ).hasMatch(text) &&
        !RegExp(r'\b(monitor|layar|display)\s+(?:1|2|satu|dua|kiri|kanan|utama|kedua)\b').hasMatch(text);
  }

  static ({JarvisIntentType type, String appId})? _matchExactAppCommand(String text) {
    for (final entry in _appAliases.entries) {
      final esc = RegExp.escape(entry.key);
      if (RegExp('^(?:tutup|close|exit|keluar|matikan|kill)\\s+(?:aplikasi\\s+|app\\s+)?$esc\$').hasMatch(text)) {
        return (type: JarvisIntentType.closeApp, appId: entry.value);
      }
      if (RegExp('^(?:fokus|focus|pindah ke|switch to|tampilkan|show)\\s+(?:aplikasi\\s+|app\\s+)?$esc\$').hasMatch(text)) {
        return (type: JarvisIntentType.focusApp, appId: entry.value);
      }
      if (RegExp('^(?:(?:buka|bukain|open|launch|jalankan|start)\\s+(?:aplikasi\\s+|app\\s+)?)?$esc\$').hasMatch(text)) {
        return (type: JarvisIntentType.openApp, appId: entry.value);
      }
    }
    return null;
  }

  /// Resolves a transcript using the instant local parser first, and ONLY delegates to
  /// [fallback] if the local parser returns [JarvisIntentType.unknown] and fallback is enabled.
  static Future<JarvisIntent> resolve(
    String rawTranscript, {
    VoiceIntentFallback fallback = const NoOpVoiceIntentFallback(),
    String locale = 'id_ID',
    List<Map<String, String>> history = const [],
  }) async {
    final local = parseLocal(rawTranscript);
    if (local.isKnown || !fallback.isEnabled) {
      return local;
    }
    final llmResult = await fallback.resolve(rawTranscript, locale: locale, history: history);
    return llmResult ?? local;
  }

  /// Maps a safe JSON intent payload returned by Windows Agent Nara AI (Gemini Flash / Groq)
  /// into a strongly-typed [JarvisIntent] supporting both single-step and multi-step `actions[]`,
  /// while preserving heavy-command guardrails (`shutdownPc`, `restartPc`, `sleepPc`).
  static JarvisIntent? fromNaraJson(String rawTranscript, Map<String, dynamic>? json) {
    if (json == null || json['ok'] != true) return null;
    final reply = json['reply']?.toString().trim();

    // Parse optional multi-step actions[] array
    final parsedActions = <JarvisIntent>[];
    final rawActions = json['actions'];
    if (rawActions is List) {
      for (final item in rawActions) {
        if (item is Map) {
          final map = Map<String, dynamic>.from(item);
          final step = _parseSingleActionMap(rawTranscript, map, replyOverride: reply);
          if (step != null && step.type != JarvisIntentType.unknown) {
            parsedActions.add(step);
          }
        }
      }
    }

    if (parsedActions.isNotEmpty) {
      final heavy = _firstHeavyStep(parsedActions);
      final first = parsedActions.first;
      return JarvisIntent(
        type: first.type,
        rawTranscript: rawTranscript,
        target: first.target,
        secondaryTarget: first.type == JarvisIntentType.chat
            ? (reply?.isNotEmpty == true ? reply : first.secondaryTarget)
            : first.secondaryTarget,
        numberValue: first.numberValue,
        requiresConfirmation: heavy != null,
        confirmationPrompt: heavy?.confirmationPrompt,
        reply: reply,
        actions: List.unmodifiable(parsedActions),
      );
    }

    // Backward-compatible single top-level intent object
    final single = _parseSingleActionMap(rawTranscript, json, replyOverride: reply);
    if (single == null) return null;
    return JarvisIntent(
      type: single.type,
      rawTranscript: rawTranscript,
      target: single.target,
      secondaryTarget: single.secondaryTarget,
      numberValue: single.numberValue,
      requiresConfirmation: single.requiresConfirmation,
      confirmationPrompt: single.confirmationPrompt,
      reply: reply,
      actions: single.type == JarvisIntentType.chat ? const [] : List.unmodifiable([single]),
    );
  }

  /// Backward-compatible alias for [fromNaraJson].
  static JarvisIntent? fromOllamaJson(String rawTranscript, Map<String, dynamic>? json) {
    return fromNaraJson(rawTranscript, json);
  }

  static JarvisIntent? _firstHeavyStep(List<JarvisIntent> steps) {
    for (final s in steps) {
      if (s.requiresConfirmation) return s;
    }
    return null;
  }

  static JarvisIntent? _parseSingleActionMap(
    String rawTranscript,
    Map<String, dynamic> map, {
    String? replyOverride,
  }) {
    final intentName = (map['intent'] ?? '').toString().trim();
    var target = map['target']?.toString().trim();
    final secondary = map['secondaryTarget']?.toString().trim();
    final numVal = map['numberValue'] is int
        ? map['numberValue'] as int
        : int.tryParse('${map['numberValue']}');
    final reply = map['reply']?.toString().trim() ?? replyOverride;

    final type = _mapIntentType(intentName);
    if (type == JarvisIntentType.unknown) return null;

    if ((type == JarvisIntentType.openApp ||
            type == JarvisIntentType.focusApp ||
            type == JarvisIntentType.closeApp) &&
        target != null &&
        target.isNotEmpty) {
      final lower = target.toLowerCase();
      target = _appAliases[lower] ?? lower;
    }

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
      reply: reply,
    );
  }

  static JarvisIntentType _mapIntentType(String intentName) {
    return switch (intentName) {
      'muteMic' => JarvisIntentType.muteMic,
      'unmuteMic' => JarvisIntentType.unmuteMic,
      'toggleMic' => JarvisIntentType.toggleMic,
      'setVolume' => JarvisIntentType.setVolume,
      'volumeUp' => JarvisIntentType.volumeUp,
      'volumeDown' => JarvisIntentType.volumeDown,
      'setAudioOutput' || 'set_audio_output' => JarvisIntentType.setAudioOutput,
      'reloadExtension' || 'reload_extension' => JarvisIntentType.reloadExtension,
      'setAiProvider' || 'set_ai_provider' => JarvisIntentType.setAiProvider,
      'togglePhoneMic' || 'toggle_phone_mic' => JarvisIntentType.togglePhoneMic,
      'undoLastAction' || 'undo_last_action' => JarvisIntentType.undoLastAction,
      'getSystemStatus' || 'get_system_status' => JarvisIntentType.getSystemStatus,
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
      'closeTab' || 'close_tab' => JarvisIntentType.closeTab,
      'pressKey' || 'press_key' => JarvisIntentType.pressKey,
      'windowAction' || 'window_action' => JarvisIntentType.windowAction,
      'scanScreen' || 'scan_screen' => JarvisIntentType.scanScreen,
      'clickOnScreen' || 'click_on_screen' => JarvisIntentType.clickOnScreen,
      'scrollUp' || 'scroll_up' => JarvisIntentType.scrollUp,
      'scrollDown' || 'scroll_down' => JarvisIntentType.scrollDown,
      'scrollLeft' || 'scroll_left' => JarvisIntentType.scrollLeft,
      'scrollRight' || 'scroll_right' => JarvisIntentType.scrollRight,
      'scrollSensitivityUp' || 'scroll_sensitivity_up' => JarvisIntentType.scrollSensitivityUp,
      'scrollSensitivityDown' || 'scroll_sensitivity_down' => JarvisIntentType.scrollSensitivityDown,
      'webSearch' => JarvisIntentType.webSearch,
      'openUrl' || 'open_url' => JarvisIntentType.openUrl,
      'discordSearchGuild' => JarvisIntentType.discordSearchGuild,
      'discordJoinVoice' => JarvisIntentType.discordJoinVoice,
      'discordLeaveVoice' => JarvisIntentType.discordLeaveVoice,
      'reply' || 'chat' => JarvisIntentType.chat,
      _ => JarvisIntentType.unknown,
    };
  }
}
