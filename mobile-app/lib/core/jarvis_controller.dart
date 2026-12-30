import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speech_to_text/speech_to_text.dart';

import 'api_client.dart';
import 'clipdrop_service.dart';
import 'connection_manager.dart';
import 'deck_service.dart';
import 'hmac_signer.dart';
import 'jarvis_intent_parser.dart';
import 'native_media_bridge.dart';
import 'quick_profiles.dart';
import 'whatsapp_service.dart';

enum JarvisVisualState {
  idle,
  ready,
  listening,
  thinking,
  scanning,
  confirming,
  speaking,
  success,
  warning,
}

enum NaraInputMode {
  holdToTalk,
  handsFree,
  tapToToggle,
}

enum NaraMessageRole {
  user,
  assistant,
}

class NaraChatMessage {
  final String id;
  final NaraMessageRole role;
  final String text;
  final DateTime timestamp;
  final bool isError;
  final String? actionsSummary;
  final String? provider;
  final String? model;

  const NaraChatMessage({
    required this.id,
    required this.role,
    required this.text,
    required this.timestamp,
    this.isError = false,
    this.actionsSummary,
    this.provider,
    this.model,
  });

  String? get providerBadgeLabel => JarvisController.formatProviderBadge(provider, model);

  NaraChatMessage copyWith({
    String? text,
    bool? isError,
    String? actionsSummary,
    String? provider,
    String? model,
  }) {
    return NaraChatMessage(
      id: id,
      role: role,
      text: text ?? this.text,
      timestamp: timestamp,
      isError: isError ?? this.isError,
      actionsSummary: actionsSummary ?? this.actionsSummary,
      provider: provider ?? this.provider,
      model: model ?? this.model,
    );
  }
}

/// Cloud AI fallback via Windows Agent (`/api/v1/nara/resolve`, Gemini / Groq / OpenRouter).
/// Invoked when the local deterministic parser does not recognize the utterance or
/// detects a multi-step natural language chain.
class AgentNaraVoiceFallback implements VoiceIntentFallback {
  final ConnectionManager connectionManager;
  String? lastFailureMessage;
  String? lastProvider;
  String? lastModel;
  List<({String tool, String value})> lastClientDeckActions = const [];
  WaPendingSendAction? lastPendingWaSend;

  AgentNaraVoiceFallback(this.connectionManager);

  @override
  bool get isEnabled => connectionManager.status.isOnline;

  @override
  String get providerName => 'nara:cloud';

  static String? _pickNonEmpty(dynamic value) {
    final s = value?.toString().trim();
    return (s != null && s.isNotEmpty) ? s : null;
  }

  static List<({String tool, String value})> _extractClientDeckActions(Map<String, dynamic> json) {
    final actions = <({String tool, String value})>[];

    void inspectMap(Map<dynamic, dynamic> map) {
      final rawName = (map['tool'] ?? map['action'] ?? map['intent'] ?? map['type'] ?? '')
          .toString()
          .trim()
          .toLowerCase();
      if (rawName == 'set_audio_output' ||
          rawName == 'setaudiooutput' ||
          rawName == 'audio_output_changed') {
        final mode = _pickNonEmpty(
          map['mode'] ?? map['output'] ?? map['target'] ?? (map['args'] is Map ? (map['args'] as Map)['mode'] : null),
        );
        if (mode != null) actions.add((tool: 'set_audio_output', value: mode));
      } else if (rawName == 'toggle_phone_mic' ||
          rawName == 'togglephonemic' ||
          rawName == 'phone_mic_changed') {
        final args = map['args'] is Map ? map['args'] as Map : null;
        final rawVal = map['state'] ??
            map['enabled'] ??
            map['target'] ??
            args?['action'] ??
            args?['state'] ??
            args?['enabled'] ??
            (map['action'] != rawName ? map['action'] : null) ??
            'toggle';
        actions.add((tool: 'toggle_phone_mic', value: rawVal.toString().trim()));
      } else if (rawName == 'set_phone_mic_loopback' ||
          rawName == 'setphonemicloopback' ||
          rawName == 'phone_mic_loopback_changed') {
        final args = map['args'] is Map ? map['args'] as Map : null;
        final rawVal = map['enabled'] ??
            map['state'] ??
            map['target'] ??
            args?['enabled'] ??
            args?['state'] ??
            false;
        actions.add((tool: 'set_phone_mic_loopback', value: rawVal.toString().trim()));
      }
    }

    inspectMap(json);
    for (final listKey in const ['clientEvents', 'clientActions', 'actions']) {
      final rawList = json[listKey];
      if (rawList is List) {
        for (final item in rawList) {
          if (item is Map) inspectMap(item);
        }
      }
    }
    return actions;
  }

  @override
  Future<JarvisIntent?> resolve(
    String transcript, {
    String locale = 'id_ID',
    List<Map<String, String>> history = const [],
  }) async {
    lastFailureMessage = null;
    lastProvider = null;
    lastModel = null;
    lastClientDeckActions = const [];
    lastPendingWaSend = null;
    if (!connectionManager.status.isOnline) return null;
    final deck = DeckService(connectionManager);
    final json = await deck.resolveNaraIntent(
      transcript,
      locale: locale,
      history: history,
    );
    if (json == null) {
      lastFailureMessage = locale.toLowerCase().startsWith('en')
          ? 'AI server timed out. Try again in a moment.'
          : 'Server AI lagi sibuk atau timeout. Coba lagi sebentar.';
      return null;
    }

    final meta = json['meta'] is Map ? json['meta'] as Map : null;
    final rawProv = _pickNonEmpty(json['provider']) ??
        _pickNonEmpty(json['resolvedProvider']) ??
        _pickNonEmpty(meta?['provider']);
    final rawModel = _pickNonEmpty(json['model']) ??
        _pickNonEmpty(json['resolvedModel']) ??
        _pickNonEmpty(meta?['model']);
    final parsedMeta = JarvisController.parseProviderAndModel(rawProv, rawModel);
    lastProvider = parsedMeta.provider;
    lastModel = parsedMeta.model;
    lastClientDeckActions = _extractClientDeckActions(json);

    // Mandatory Confirmation Card for WhatsApp draft replies — NEVER auto-send!
    final rawPending = json['pendingAction'];
    if (json['requiresConfirmation'] == true &&
        rawPending is Map &&
        rawPending['type']?.toString() == 'wa_send') {
      lastPendingWaSend = WaPendingSendAction.fromJson(
        Map<String, dynamic>.from(rawPending),
      );
    }

    if (json['ok'] != true) {
      final serverReply = (json['reply'] ?? '').toString().trim();
      final prov = (json['provider'] ?? '').toString().toLowerCase();
      if (serverReply.isNotEmpty) {
        lastFailureMessage = serverReply;
      } else if (prov.contains('timeout') ||
          prov.contains('503') ||
          prov.contains('429') ||
          prov.contains('500') ||
          prov.contains('error')) {
        lastFailureMessage = locale.toLowerCase().startsWith('en')
            ? 'AI server timed out. Try again in a moment.'
            : 'Server AI lagi sibuk atau timeout. Coba lagi sebentar.';
      }
      return null;
    }

    final parsed = JarvisIntentParser.fromNaraJson(transcript, json);
    if (parsed != null) return parsed;

    // If backend executed or returned a client-side Deck tool (e.g. set_audio_output / toggle_phone_mic)
    // whose intent name is not yet in JarvisIntentType, return a clean chat intent with server reply
    // so JarvisController dispatches lastClientDeckActions and preserves the reply.
    final serverReply = (json['reply'] ?? '').toString().trim();
    if (lastClientDeckActions.isNotEmpty || serverReply.isNotEmpty) {
      return JarvisIntent(
        type: JarvisIntentType.chat,
        rawTranscript: transcript,
        reply: serverReply.isNotEmpty
            ? serverReply
            : (locale.toLowerCase().startsWith('en') ? 'Done.' : 'Selesai.'),
        secondaryTarget: serverReply.isNotEmpty ? serverReply : null,
      );
    }
    return null;
  }
}

/// Backward-compatible alias for [AgentNaraVoiceFallback].
typedef AgentOllamaVoiceFallback = AgentNaraVoiceFallback;

/// Manages Nara Voice & Chat Assistant:
/// - Microsoft Edge Neural TTS via Windows Agent with clean fallback to Android `flutter_tts`.
/// - Strict single-execution & speech dedup lock so 1 command is ALWAYS answered strictly ONCE.
/// - Cloud AI resolution (Gemini Flash / Groq) via Windows Agent with multi-step `actions[]`.
/// - In-memory chat history (`messages`) + typed text command execution (`sendTextCommand`).
/// - Optional foreground-only wake word ("Nara") that stops completely when app leaves foreground.
class JarvisController extends ChangeNotifier {
  static const _prefEnabledKey = 'coredeck_jarvis_enabled_v1';
  static const _prefPosXKey = 'coredeck_jarvis_pos_x_v1';
  static const _prefPosYKey = 'coredeck_jarvis_pos_y_v1';
  static const _prefLocaleKey = 'coredeck_jarvis_locale_v1';
  static const _prefWakeWordKey = 'coredeck_nara_wake_word_v1';
  static const _prefInputModeKey = 'coredeck_nara_input_mode_v1';
  static const _prefMuteVoiceKey = 'coredeck_nara_mute_voice_v1';
  static const _prefHandsFreeDbKey = 'coredeck_nara_handsfree_db_v1';
  static const _prefHandsFreeAutoBargeInKey = 'coredeck_nara_handsfree_bargein_v1';
  static const _prefPersonaToneKey = 'coredeck_nara_persona_tone_v1';
  static const double minHandsFreeDb = -55.0;
  static const double maxHandsFreeDb = -15.0;
  static const double defaultHandsFreeDb = -34.0;
  static const double _handsFreeHysteresisDb = 4.0;
  static const Duration _handsFreeSilenceHang = Duration(milliseconds: 900);
  // Anti-background-noise gate: >= 200ms attack (5 x 40ms voiced frames), +12 dB noise-floor margin,
  // and human vocal ZCR band (0.015..0.30) so fans/AC/clicks never false-trigger Hands-Free.
  static const int _handsFreeOnsetRequiredFrames = 5;
  static const double _handsFreeNoiseFloorMarginDb = 12.0;
  static const double _handsFreeVocalZcrMin = 0.015;
  static const double _handsFreeVocalZcrMax = 0.30;
  // Auto Barge-In (opt-in, default OFF): >= 400ms (10 x 40ms) at >= noiseFloor + 14 dB
  static const int _handsFreeBargeInRequiredFrames = 10;
  static const double _handsFreeBargeInBoostDb = 8.0;
  static const double _handsFreeBargeInNoiseMarginDb = 14.0;
  static const Duration _handsFreeBargeInGrace = Duration(milliseconds: 350);
  static const _maxHistoryMessages = 60;
  static const _multiStepDelay = Duration(milliseconds: 450);
  static const _maxPreConnectPcmBytes = 160 * 1024; // ~5s of 16kHz PCM16 mono
  static const _maxHoldSttPcmBytes = 1120 * 1024; // ~35s of 16kHz PCM16 mono
  static const _holdTailPaddingDuration = Duration(milliseconds: 480);
  static const _silencePadBytes480ms = 15360; // 480ms of 16kHz mono PCM16 silence (16000 * 2 * 0.48)
  static const _wakeWordCooldown = Duration(seconds: 5);

  /// Matches stray non-Latin scripts (Devanagari/Hindi, Indic, Arabic, Cyrillic, CJK, Hangul, Thai, Hebrew)
  /// that speech models occasionally hallucinate on ambient noise.
  static final RegExp _nonLatinScriptRegex = RegExp(
    r'[\u0900-\u097F'
    r'\u0980-\u0DFF'
    r'\u0600-\u06FF\u0750-\u077F\u08A0-\u08FF'
    r'\u0400-\u052F'
    r'\u3040-\u30FF\u3400-\u4DBF\u4E00-\u9FFF\uAC00-\uD7AF'
    r'\u0E00-\u0E7F'
    r'\u0590-\u05FF'
    r']',
  );
  static final RegExp _hiddenActiveTagRegex = RegExp(
    r'\[Active:[^\]]*\]\s*',
    caseSensitive: false,
  );

  final ConnectionManager connectionManager;
  late final VoiceIntentFallback fallback;

  final SpeechToText _stt = SpeechToText();
  final FlutterTts _tts = FlutterTts();

  /// Fires when Nara asks to switch 2nd Monitor display (0 = Mon 1, 1 = Mon 2).
  final ValueNotifier<int?> monitorSwitchRequest = ValueNotifier<int?>(null);

  /// When 2nd Monitor is open, constrains the floating Nara Orb inside the rendered video rect
  /// (never stuck in letterbox black bars) while still respecting SafeArea/punch-hole.
  final ValueNotifier<Rect?> activeVideoBounds = ValueNotifier<Rect?>(null);

  /// Fires whenever Nara captures a screenshot so ClipDrop updates its card & file list.
  final ValueNotifier<({Uint8List bytes, String title, int seq})?> latestClipDropScreenshot =
      ValueNotifier<({Uint8List bytes, String title, int seq})?>(null);
  int _screenshotSeq = 0;

  /// Optional callback wired from MaterialApp to open Discord sheet with fuzzy search.
  void Function(String? guildQuery)? onOpenDiscordSheet;

  /// Optional callback wired from MaterialApp to open fullscreen screenshot preview immediately.
  void Function(Uint8List bytes, String title)? onShowScreenshotPreview;

  /// Optional callback wired from MaterialApp / NaraChatSheet when user says "save memory" / "ingat ini".
  void Function(String? initialTrigger)? onOpenSaveMemoryPrompt;

  /// Optional client-side Deck tool hooks for syncing local controllers when Nara invokes
  /// `set_audio_output` (`pc` / `phone` / `both`), `toggle_phone_mic` (`on` / `off` / `toggle`),
  /// or `set_phone_mic_loopback` (`true` / `false`).
  Future<void> Function(String mode)? onSetAudioOutput;
  Future<void> Function(String action)? onTogglePhoneMic;
  Future<void> Function(bool enabled)? onSetPhoneMicLoopback;

  /// Reactive notifiers fired whenever Nara triggers client-side Deck audio routing, phone mic,
  /// or phone mic loopback.
  final ValueNotifier<({String mode, int seq})?> audioOutputRequest =
      ValueNotifier<({String mode, int seq})?>(null);
  final ValueNotifier<({String action, int seq})?> phoneMicRequest =
      ValueNotifier<({String action, int seq})?>(null);
  final ValueNotifier<({bool enabled, int seq})?> phoneMicLoopbackRequest =
      ValueNotifier<({bool enabled, int seq})?>(null);
  int _audioOutputSeq = 0;
  int _phoneMicSeq = 0;
  int _phoneMicLoopbackSeq = 0;
  String? _lastAudioOutputKey;
  DateTime _lastAudioOutputAt = DateTime.fromMillisecondsSinceEpoch(0);
  String? _lastPhoneMicKey;
  DateTime _lastPhoneMicAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool? _lastPhoneMicLoopbackVal;
  DateTime _lastPhoneMicLoopbackAt = DateTime.fromMillisecondsSinceEpoch(0);
  StreamSubscription<Map<String, dynamic>>? _wsDeckEventsSub;

  bool _enabled = true;
  bool _wakeWordEnabled = false; // Default OFF (opt-in, foreground-only with strict cooldown)
  bool _muteNaraVoice = false; // Default OFF (when true: text/tools still run, Nara voice audio & reply ducking suppressed)
  NaraInputMode _inputMode = NaraInputMode.holdToTalk;
  String _personaTone = 'casual'; // 'casual' (gue/lo santai) | 'neutral' (Netral)
  double _handsFreeThresholdDb = defaultHandsFreeDb;
  bool _handsFreeAutoBargeInEnabled = false;
  double _liveMicDb = -60.0;
  double _handsFreeNoiseFloorDb = -54.0;
  bool _handsFreeQuickMuted = false;
  bool _handsFreeMonitoring = false;
  int _handsFreeMonitorGen = 0;
  bool _handsFreeGateOpen = false;
  bool _isHandsFreeActiveTurn = false;
  bool _handsFreeTurnEndPending = false;
  bool _handsFreeUsesGroqStt = false;
  int _handsFreeOnsetFrames = 0;
  int _handsFreeBargeInFrames = 0;
  DateTime? _handsFreeSpeakingStartedAt;
  Timer? _handsFreeSilenceTimer;
  bool _appForeground = true;
  double _normX = 0.0;
  double _normY = 0.84;
  String _localeId = 'id_ID';
  DateTime _wakeWordCooldownUntil = DateTime.fromMillisecondsSinceEpoch(0);

  bool _sttInitialized = false;
  bool _ttsInitialized = false;
  bool _wakeWordListening = false;

  JarvisVisualState _visualState = JarvisVisualState.idle;
  String _liveTranscript = '';
  String _responseText = '';
  String _scanningAppName = '';
  double _soundLevel = 0.0;
  JarvisIntent? _pendingConfirmIntent;
  int _confirmCountdownSec = 0;
  WaPendingSendAction? _pendingWaSend;
  String? _pendingWaPrompt;

  // Live provider & model attribution (parsed from REST /api/v1/nara/resolve & WS /ws/nara-live)
  String? _activeProvider;
  String? _activeModel;
  String? _liveTurnProvider;
  String? _liveTurnModel;
  bool _configProviderPeeked = false;

  final List<NaraChatMessage> _messages = [];
  int _messageSeq = 0;

  // Live background activity (e.g., auto_scroll) rendered as ONE sleek pill (zero chat spam)
  ({String id, String label, bool canStop})? _activeLiveActivity;
  bool _isChatSheetOpen = false;
  bool _disposed = false;

  // Strict single-execution & speech cancellation locks to completely prevent duplicate/cut-off TTS!
  bool _isHandlingCommand = false;
  bool _finalHandledForCurrentSession = false;
  int _sessionGen = 0;
  int _lastHandledSessionGen = -1;
  int _speechRequestId = 0;
  String _lastHandledKey = '';
  DateTime _lastHandledAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _lastSpokenGen = -1;
  String _lastSpokenText = '';
  DateTime _lastSpokenAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _speechInProgress = false;
  bool _isFollowUpListening = false;
  bool _expectFollowUpAfterSpeech = false;
  bool _pausedByExternalMic = false;

  // Gemini Live API WebSocket proxy (/ws/nara-live) state
  WebSocket? _liveSocket;
  StreamSubscription<dynamic>? _liveWsSub;
  bool _liveActive = false;
  bool _liveConnecting = false;
  bool _liveManualVad = true;
  bool _liveAudioPlaying = false;
  bool _naraTrackStarted = false;
  bool _isHoldRecording = false;
  bool _isHoldLocked = false;
  bool _holdEndPending = false;
  String? _liveCommittedUserMessageId;
  String _liveInputBuffer = '';
  String _liveOutputBuffer = '';
  String? _pendingLiveToolSummary;
  int _liveSentPcmBytes = 0;
  int _livePreConnectBufferedBytes = 0;
  final List<Uint8List> _livePreConnectPcmQueue = [];
  // Full PCM16 buffer captured during Hold-to-Talk for Groq Whisper STT fallback/hybrid path
  final BytesBuilder _holdSttPcmBuffer = BytesBuilder(copy: false);
  bool _holdUsesGroqStt = false;
  String _configuredRoutingMode = 'smart_hybrid';
  String _configuredPreferredProvider = 'auto';
  Timer? _liveZeroByteWatchdog;
  Timer? _holdReleaseTailTimer;
  Timer? _recordingTicker;
  int _recordingSeconds = 0;
  final List<double> _waveformBars = List<double>.filled(18, 0.14, growable: true);

  Timer? _autoCollapseTimer;
  Timer? _confirmTimer;
  Timer? _wakeRestartTimer;
  Timer? _followUpSilenceTimer;
  Timer? _followUpStartTimer;
  Timer? _musicUnduckTimer;
  double _lastMusicDuckGain = 1.0;

  JarvisController(
    this.connectionManager, {
    VoiceIntentFallback? fallback,
  }) {
    this.fallback = fallback ?? AgentNaraVoiceFallback(connectionManager);
    NativeMediaBridge.setNaraTtsDoneCallback(_onNativeSpeechCompleted);
    NativeMediaBridge.setOfflineWakeWordCallback(_onOfflineWakeWordDetected);
    _wsDeckEventsSub = connectionManager.wsEvents.listen(_onGlobalWsDeckEvent);
  }

  /// Wires optional client-side Deck audio routing / phone mic / loopback handlers so Nara tool calls
  /// stay synchronized with local controllers.
  void attachDeckControllers({
    Future<void> Function(String mode)? onSetAudioOutput,
    Future<void> Function(String action)? onTogglePhoneMic,
    Future<void> Function(bool enabled)? onSetPhoneMicLoopback,
  }) {
    if (onSetAudioOutput != null) this.onSetAudioOutput = onSetAudioOutput;
    if (onTogglePhoneMic != null) this.onTogglePhoneMic = onTogglePhoneMic;
    if (onSetPhoneMicLoopback != null) {
      this.onSetPhoneMicLoopback = onSetPhoneMicLoopback;
    }
  }

  /// Parses raw `provider` and `model` fields (including compound strings like `groq:openai/gpt-oss-120b`).
  static ({String? provider, String? model}) parseProviderAndModel(
    String? rawProvider,
    String? rawModel,
  ) {
    var prov = rawProvider?.trim();
    var model = rawModel?.trim();
    if (prov != null && prov.isEmpty) prov = null;
    if (model != null && model.isEmpty) model = null;

    if (model == null && prov != null && prov.contains(':')) {
      final idx = prov.indexOf(':');
      final left = prov.substring(0, idx).trim();
      final right = prov.substring(idx + 1).trim();
      if (left.isNotEmpty && right.isNotEmpty) {
        prov = left;
        model = right;
      }
    }

    if (model != null && model.startsWith('models/')) {
      model = model.substring('models/'.length);
    }

    if (prov == null && model != null) {
      final lm = model.toLowerCase();
      if (lm.contains('native-audio')) {
        prov = 'gemini_live';
      } else if (lm.startsWith('openrouter/') || lm.endsWith(':free')) {
        prov = 'openrouter';
      } else if (lm.contains('gpt-oss') || lm.startsWith('qwen/')) {
        prov = 'groq';
      } else if (lm.contains('gemini')) {
        prov = 'gemini';
      }
    }

    return (provider: prov, model: model);
  }

  /// Formats a concise provider/model badge label (e.g. `Gemini Live`, `Groq · gpt-oss-120b`,
  /// `OpenRouter · free`, `Gemini · gemini-3.8-flash`, `Local`).
  static String? formatProviderBadge(String? rawProvider, String? rawModel) {
    final parsed = parseProviderAndModel(rawProvider, rawModel);
    final p = (parsed.provider ?? '').trim().toLowerCase();
    var m = (parsed.model ?? '').trim();
    if (p.isEmpty && m.isEmpty) return null;

    if (m.startsWith('models/')) {
      m = m.substring('models/'.length);
    }
    final lm = m.toLowerCase();

    if (p == 'gemini_live' ||
        p == 'gemini-live' ||
        p == 'gemini live' ||
        p == 'live' ||
        lm.contains('native-audio')) {
      return 'Gemini Live';
    }
    if (p == 'local' || p == 'offline' || p == 'local_parser') {
      return 'Local';
    }
    if (p == 'auto' || p == 'smart_hybrid') {
      return 'Auto · Smart Hybrid';
    }

    String stripOrgPrefix(String raw) {
      final slash = raw.indexOf('/');
      if (slash > 0 && slash < raw.length - 1) {
        return raw.substring(slash + 1);
      }
      return raw;
    }

    if (p.contains('groq')) {
      final shortModel = stripOrgPrefix(m);
      return shortModel.isEmpty ? 'Groq' : 'Groq · $shortModel';
    }
    if (p.contains('openrouter')) {
      if (lm == 'openrouter/free' || lm == 'free') {
        return 'OpenRouter · free';
      }
      final shortModel = stripOrgPrefix(m);
      return shortModel.isEmpty ? 'OpenRouter' : 'OpenRouter · $shortModel';
    }
    if (p.contains('gemini')) {
      final shortModel = stripOrgPrefix(m);
      return shortModel.isEmpty ? 'Gemini' : 'Gemini · $shortModel';
    }

    if (p.isNotEmpty) {
      final cap = p[0].toUpperCase() + p.substring(1);
      final shortModel = stripOrgPrefix(m);
      return shortModel.isEmpty ? cap : '$cap · $shortModel';
    }
    return stripOrgPrefix(m);
  }

  void _updateActiveProvider(String? rawProvider, String? rawModel, {bool notify = false}) {
    final parsed = parseProviderAndModel(rawProvider, rawModel);
    if (parsed.provider == null && parsed.model == null) return;
    final nextProv = parsed.provider ?? _activeProvider;
    final nextModel = parsed.model ?? (parsed.provider != _activeProvider ? null : _activeModel);
    final changed = nextProv != _activeProvider || nextModel != _activeModel;
    _activeProvider = nextProv;
    _activeModel = nextModel;
    if (changed && notify && !_disposed) {
      notifyListeners();
    }
  }

  Future<void> _peekConfigProviderIfNeeded() async {
    if (_disposed || _activeProvider != null || _configProviderPeeked) return;
    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;
    if (baseUrl == null || creds == null || !connectionManager.status.isOnline) return;
    _configProviderPeeked = true;
    try {
      final json = await connectionManager.apiClient.signedGet(
        baseUrl: baseUrl,
        pathAndQuery: '/api/v1/nara/config',
        creds: creds,
      );
      if (_disposed || _activeProvider != null) return;
      final routingMode = (json['routingMode'] ?? json['provider'] ?? 'smart_hybrid')
          .toString()
          .trim()
          .toLowerCase();
      final preferred = (json['preferredProvider'] ?? '').toString().trim().toLowerCase();
      _configuredRoutingMode = routingMode;
      _configuredPreferredProvider = preferred.isEmpty ? 'auto' : preferred;
      final hasGemini = json['hasGeminiKey'] == true || json['geminiConfigured'] == true;
      final hasGroq = json['hasGroqKey'] == true || json['groqConfigured'] == true;
      final hasOpenRouter = json['hasOpenRouterKey'] == true || json['openRouterConfigured'] == true;
      final groqModel = json['groqModel']?.toString().trim();
      final openRouterModel = json['openRouterModel']?.toString().trim();
      final geminiModel = json['geminiModel']?.toString().trim();

      if (preferred == 'groq' || (routingMode == 'groq' && hasGroq)) {
        _updateActiveProvider('groq', groqModel ?? 'openai/gpt-oss-120b', notify: true);
      } else if (preferred == 'openrouter' || (routingMode == 'openrouter' && hasOpenRouter)) {
        _updateActiveProvider('openrouter', openRouterModel ?? 'openrouter/free', notify: true);
      } else if (preferred == 'gemini' || routingMode == 'gemini') {
        _updateActiveProvider('gemini', geminiModel ?? 'gemini-3.8-flash', notify: true);
      } else if (hasGemini) {
        _updateActiveProvider('gemini_live', null, notify: true);
      } else if (hasGroq) {
        _updateActiveProvider('groq', groqModel ?? 'openai/gpt-oss-120b', notify: true);
      } else if (hasOpenRouter) {
        _updateActiveProvider('openrouter', openRouterModel ?? 'openrouter/free', notify: true);
      }
    } catch (_) {}
  }

  static String _normalizeAudioOutputMode(String raw) {
    final lower = raw.trim().toLowerCase();
    if (lower == 'phone' || lower == 'hp' || lower == 'mobile') return 'phone';
    if (lower == 'both' || lower == 'all' || lower == 'keduanya' || lower == 'pc+hp') {
      return 'both';
    }
    return 'pc';
  }

  static String _normalizePhoneMicAction(dynamic raw) {
    if (raw is bool) return raw ? 'on' : 'off';
    final lower = (raw ?? '').toString().trim().toLowerCase();
    if (lower == 'on' || lower == 'true' || lower == 'enable' || lower == 'start' || lower == 'aktif') {
      return 'on';
    }
    if (lower == 'off' || lower == 'false' || lower == 'disable' || lower == 'stop' || lower == 'mati') {
      return 'off';
    }
    return 'toggle';
  }

  void _handleClientAudioOutput(String rawMode) {
    final mode = _normalizeAudioOutputMode(rawMode);
    final now = DateTime.now();
    if (_lastAudioOutputKey == mode && now.difference(_lastAudioOutputAt).inMilliseconds < 350) {
      return;
    }
    _lastAudioOutputKey = mode;
    _lastAudioOutputAt = now;
    audioOutputRequest.value = (mode: mode, seq: ++_audioOutputSeq);
    final cb = onSetAudioOutput;
    if (cb != null) {
      unawaited(cb(mode).catchError((_) {}));
    }
  }

  void _handleClientPhoneMic(dynamic rawAction) {
    final action = _normalizePhoneMicAction(rawAction);
    final now = DateTime.now();
    if (_lastPhoneMicKey == action && now.difference(_lastPhoneMicAt).inMilliseconds < 350) {
      return;
    }
    _lastPhoneMicKey = action;
    _lastPhoneMicAt = now;
    phoneMicRequest.value = (action: action, seq: ++_phoneMicSeq);
    final cb = onTogglePhoneMic;
    if (cb != null) {
      unawaited(cb(action).catchError((_) {}));
    }
  }

  static bool _parseBoolValue(dynamic raw) {
    if (raw is bool) return raw;
    final lower = (raw ?? '').toString().trim().toLowerCase();
    return lower == 'true' ||
        lower == 'on' ||
        lower == '1' ||
        lower == 'enable' ||
        lower == 'enabled' ||
        lower == 'aktif';
  }

  void _handleClientPhoneMicLoopback(dynamic rawEnabled) {
    final enabled = _parseBoolValue(rawEnabled);
    final now = DateTime.now();
    if (_lastPhoneMicLoopbackVal == enabled &&
        now.difference(_lastPhoneMicLoopbackAt).inMilliseconds < 350) {
      return;
    }
    _lastPhoneMicLoopbackVal = enabled;
    _lastPhoneMicLoopbackAt = now;
    phoneMicLoopbackRequest.value = (
      enabled: enabled,
      seq: ++_phoneMicLoopbackSeq,
    );
    final cb = onSetPhoneMicLoopback;
    if (cb != null) {
      unawaited(cb(enabled).catchError((_) {}));
    }
  }

  void _dispatchClientDeckAction(String tool, dynamic value) {
    final name = tool.trim().toLowerCase();
    if (name == 'set_audio_output' || name == 'setaudiooutput' || name == 'audio_output_changed') {
      if (value != null && value.toString().trim().isNotEmpty) {
        _handleClientAudioOutput(value.toString());
      }
    } else if (name == 'toggle_phone_mic' || name == 'togglephonemic' || name == 'phone_mic_changed') {
      _handleClientPhoneMic(value);
    } else if (name == 'set_phone_mic_loopback' ||
        name == 'setphonemicloopback' ||
        name == 'phone_mic_loopback_changed') {
      _handleClientPhoneMicLoopback(value);
    }
  }

  void _onGlobalWsDeckEvent(Map<String, dynamic> event) {
    if (_disposed) return;
    final type = (event['type'] ?? '').toString().trim().toLowerCase();
    if (type == 'set_audio_output' || type == 'audio_output_changed') {
      final mode = (event['mode'] ?? event['output'] ?? event['target'] ?? '').toString().trim();
      if (mode.isNotEmpty) _handleClientAudioOutput(mode);
    } else if (type == 'toggle_phone_mic' || type == 'phone_mic_changed') {
      final act = event['action'] ?? event['state'] ?? event['enabled'] ?? event['target'] ?? 'toggle';
      _handleClientPhoneMic(act);
    } else if (type == 'set_phone_mic_loopback' || type == 'phone_mic_loopback_changed') {
      final val = event['enabled'] ?? event['state'] ?? event['target'] ?? false;
      _handleClientPhoneMicLoopback(val);
    } else if (type == 'provider_changed') {
      final prov = event['provider']?.toString().trim();
      final mod = event['model']?.toString().trim();
      if ((prov != null && prov.isNotEmpty) || (mod != null && mod.isNotEmpty)) {
        _updateActiveProvider(prov, mod, notify: true);
      }
    } else if (type == 'wa_confirm_send') {
      final rawPending = event['pendingAction'];
      if (rawPending is Map) {
        final action = WaPendingSendAction.fromJson(Map<String, dynamic>.from(rawPending));
        if (action.jid.isNotEmpty && action.text.isNotEmpty) {
          setPendingWaSend(
            action,
            prompt: event['prompt']?.toString(),
          );
        }
      }
    } else if (type == 'client_action' || type == 'deck_action') {
      final action = (event['action'] ?? event['tool'] ?? '').toString().trim().toLowerCase();
      if (action == 'set_audio_output') {
        final mode = (event['mode'] ?? event['output'] ?? event['target'] ?? '').toString().trim();
        if (mode.isNotEmpty) _handleClientAudioOutput(mode);
      } else if (action == 'toggle_phone_mic') {
        final act = event['state'] ?? event['enabled'] ?? event['target'] ?? 'toggle';
        _handleClientPhoneMic(act);
      } else if (action == 'set_phone_mic_loopback') {
        final val = event['enabled'] ?? event['state'] ?? event['target'] ?? false;
        _handleClientPhoneMicLoopback(val);
      }
    }
  }

  void setPausedByExternalMic(bool paused) {
    _pausedByExternalMic = paused;
    if (paused) {
      _stopWakeWordListening();
      _stopHandsFreeMonitor();
    } else {
      if (_enabled && _wakeWordEnabled && _appForeground && _visualState == JarvisVisualState.idle) {
        _scheduleWakeWordLoop(delayMs: 500);
      }
      _reconcileHandsFreeMonitor();
    }
  }

  /// Strict word-boundary wake-word check ("nara" as a standalone word, never inside other words).
  static bool matchesStrictWakeWord(String text) {
    final clean = text
        .toLowerCase()
        .replaceAll(RegExp(r'[^\w\s]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (clean.isEmpty) return false;
    return RegExp(r'(?:^|\s)nara(?:\s|$)').hasMatch(clean);
  }

  void _armWakeWordCooldown([Duration duration = _wakeWordCooldown]) {
    final until = DateTime.now().add(duration);
    if (until.isAfter(_wakeWordCooldownUntil)) {
      _wakeWordCooldownUntil = until;
    }
  }

  bool _isWakeWordAllowedNow() {
    if (!_enabled || !_wakeWordEnabled || !_appForeground || _pausedByExternalMic) return false;
    if (_visualState != JarvisVisualState.idle ||
        _isHandlingCommand ||
        _speechInProgress ||
        _liveActive ||
        _liveConnecting ||
        _isHoldRecording) {
      return false;
    }
    if (DateTime.now().isBefore(_wakeWordCooldownUntil)) return false;
    return true;
  }

  void _onOfflineWakeWordDetected() {
    if (!_isWakeWordAllowedNow()) return;
    _wakeWordListening = false;
    _armWakeWordCooldown();
    HapticFeedback.mediumImpact();
    // Open Nara listening smoothly (Tap-to-Toggle turn) with zero restart beep
    _visualState = JarvisVisualState.listening;
    _liveTranscript = '';
    _soundLevel = 0.40;
    notifyListeners();
    startListening(isFollowUp: false, skipHaptic: true);
  }

  bool get enabled => _enabled;
  bool get wakeWordEnabled => _wakeWordEnabled;
  bool get muteNaraVoice => _muteNaraVoice;
  NaraInputMode get inputMode => _inputMode;
  bool get isHoldToTalk => _inputMode == NaraInputMode.holdToTalk;
  bool get isHandsFreeMode => _inputMode == NaraInputMode.handsFree;
  double get handsFreeThresholdDb => _handsFreeThresholdDb;
  bool get handsFreeAutoBargeInEnabled => _handsFreeAutoBargeInEnabled;
  double get liveMicDb => _liveMicDb;
  double get handsFreeNoiseFloorDb => _handsFreeNoiseFloorDb;
  bool get handsFreeQuickMuted => _handsFreeQuickMuted;
  bool get isHandsFreeGateOpen => _handsFreeGateOpen;
  bool get isHandsFreeActiveTurn => _isHandsFreeActiveTurn;
  bool get isHandsFreeMonitoring => _handsFreeMonitoring;
  String get personaTone => _personaTone;
  bool get isCasualPersona => _personaTone != 'neutral';
  bool get isHoldRecording => _isHoldRecording;
  bool get isHoldLocked => _isHoldLocked;
  int get recordingSeconds => _recordingSeconds;
  bool get isRecordingNearLimit => _recordingSeconds >= 25;
  String get formattedRecordingTime {
    final m = _recordingSeconds ~/ 60;
    final s = (_recordingSeconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }
  List<double> get waveformBars => List.unmodifiable(_waveformBars);
  double get normX => _normX;
  double get normY => _normY;
  String get localeId => _localeId;
  bool get isEnglish => _localeId.toLowerCase().startsWith('en');

  JarvisVisualState get visualState => _visualState;
  bool get isActive => _visualState != JarvisVisualState.idle;
  bool get isThinking =>
      _visualState == JarvisVisualState.thinking || _visualState == JarvisVisualState.scanning;
  bool get isLiveActive => _liveActive;
  String get liveTranscript => _liveTranscript;
  String get liveOutputText => _liveOutputBuffer;
  String get responseText => _responseText;
  String get scanningAppName => _scanningAppName;
  double get soundLevel => _soundLevel;
  String? get activeProvider => _activeProvider;
  String? get activeModel => _activeModel;
  String? get activeProviderLabel => formatProviderBadge(_activeProvider, _activeModel);
  JarvisIntent? get pendingConfirmIntent => _pendingConfirmIntent;
  int get confirmCountdownSec => _confirmCountdownSec;
  WaPendingSendAction? get pendingWaSend => _pendingWaSend;
  String? get pendingWaPrompt => _pendingWaPrompt;

  /// Enters explicit Confirmation Card state for a Nara-proposed WhatsApp send. NEVER auto-sends.
  void setPendingWaSend(WaPendingSendAction action, {String? prompt}) {
    _pendingWaSend = action;
    _pendingWaPrompt = prompt ?? 'Kirim pesan WhatsApp ke ${action.contactName}?';
    _visualState = JarvisVisualState.confirming;
    _responseText = _pendingWaPrompt!;
    notifyListeners();
  }

  /// Explicitly confirms and sends the pending WhatsApp draft (optionally with edited text).
  Future<({bool ok, String? error})> confirmPendingWaSend({
    String? editedText,
    WhatsAppApi? apiOverride,
  }) async {
    final pending = _pendingWaSend;
    if (pending == null) return (ok: false, error: 'Tidak ada draft tertunda.');
    final finalText = (editedText ?? pending.text).trim();
    if (finalText.isEmpty) return (ok: false, error: 'Pesan kosong.');

    final api = apiOverride ?? WhatsAppService(connectionManager);
    final res = await api.sendText(pending.jid, finalText);
    _pendingWaSend = null;
    _pendingWaPrompt = null;
    if (res.ok) {
      _visualState = JarvisVisualState.success;
      _responseText = 'Pesan terkirim ke ${pending.contactName}.';
    } else {
      _visualState = JarvisVisualState.warning;
      _responseText = res.error ?? 'Gagal mengirim pesan WhatsApp.';
    }
    notifyListeners();
    return (ok: res.ok, error: res.error);
  }

  void cancelPendingWaSend() {
    if (_pendingWaSend == null) return;
    _pendingWaSend = null;
    _pendingWaPrompt = null;
    _visualState = JarvisVisualState.warning;
    _responseText = 'Pengiriman WhatsApp dibatalkan.';
    notifyListeners();
  }
  List<NaraChatMessage> get messages => List.unmodifiable(_messages);
  ({String id, String label, bool canStop})? get activeLiveActivity => _activeLiveActivity;
  bool get isChatSheetOpen => _isChatSheetOpen;

  void setChatSheetOpen(bool open) {
    if (_disposed || _isChatSheetOpen == open) return;
    _isChatSheetOpen = open;
    notifyListeners();
    if (open) {
      unawaited(_peekConfigProviderIfNeeded());
    }
  }

  /// Proactive short whisper in Monitor Mode (e.g. when a watched PC build/process finishes).
  /// Never interrupts an active user voice recording.
  void announceProactiveWhisper(String text) {
    if (_disposed || !_enabled || _isHoldRecording || _isHandsFreeActiveTurn) return;
    final clean = sanitizeVisibleText(text).trim();
    if (clean.isEmpty) return;
    final gen = ++_sessionGen;
    _showResult(
      JarvisVisualState.success,
      clean,
      speak: !_muteNaraVoice,
      recordInHistory: true,
      provider: 'local',
      model: 'watch_done',
      gen: gen,
      autoHideMs: 4200,
    );
  }

  Future<void> stopLiveActivity() async {
    final current = _activeLiveActivity;
    _activeLiveActivity = null;
    notifyListeners();
    if (current == null || !connectionManager.status.isOnline) return;
    try {
      final deck = DeckService(connectionManager);
      await deck.stopAutoScroll();
    } catch (_) {}
  }

  void clearHistory() {
    if (_messages.isEmpty) return;
    _messages.clear();
    _liveCommittedUserMessageId = null;
    notifyListeners();
  }

  NaraChatMessage? _appendMessage(
    NaraMessageRole role,
    String text, {
    bool isError = false,
    String? actionsSummary,
    String? provider,
    String? model,
  }) {
    final clean = sanitizeVisibleText(text).trim();
    if (clean.isEmpty) return null;
    final parsed = role == NaraMessageRole.assistant
        ? parseProviderAndModel(provider ?? _activeProvider, model ?? _activeModel)
        : (provider: null, model: null);
    final msg = NaraChatMessage(
      id: 'nara_${++_messageSeq}',
      role: role,
      text: clean,
      timestamp: DateTime.now(),
      isError: isError,
      actionsSummary: actionsSummary,
      provider: parsed.provider,
      model: parsed.model,
    );
    _messages.add(msg);
    if (_messages.length > _maxHistoryMessages) {
      _messages.removeRange(0, _messages.length - _maxHistoryMessages);
    }
    return msg;
  }

  /// Builds the conversation context payload (last 8-10 full user+assistant turns, default 10 turns = 20 messages)
  /// sent on every REST `/api/v1/nara/resolve` call, skipping transient error-only system notices.
  List<Map<String, String>> buildHistoryPayload({int maxTurns = 10}) {
    return _buildHistoryPayload(maxItems: maxTurns * 2);
  }

  List<Map<String, String>> _buildHistoryPayload({int maxItems = 20}) {
    if (_messages.isEmpty) return const [];
    final eligible = _messages.where((m) => !m.isError && m.text.trim().isNotEmpty).toList();
    if (eligible.isEmpty) return const [];
    final start = eligible.length > maxItems ? eligible.length - maxItems : 0;
    final actionTag = isEnglish ? 'Action' : 'Aksi';
    return [
      for (var i = start; i < eligible.length; i++)
        {
          'role': eligible[i].role == NaraMessageRole.user ? 'user' : 'assistant',
          'text': (eligible[i].role == NaraMessageRole.assistant &&
                  eligible[i].actionsSummary != null &&
                  eligible[i].actionsSummary!.trim().isNotEmpty)
              ? '${eligible[i].text} [$actionTag: ${eligible[i].actionsSummary!.trim()}]'
              : eligible[i].text,
        },
    ];
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _enabled = prefs.getBool(_prefEnabledKey) ?? true;
    _wakeWordEnabled = prefs.getBool(_prefWakeWordKey) ?? false;
    _muteNaraVoice = prefs.getBool(_prefMuteVoiceKey) ?? false;
    final savedMode = prefs.getString(_prefInputModeKey);
    _inputMode = switch (savedMode) {
      'handsFree' => NaraInputMode.handsFree,
      'tapToToggle' => NaraInputMode.tapToToggle,
      _ => NaraInputMode.holdToTalk,
    };
    _handsFreeThresholdDb = (prefs.getDouble(_prefHandsFreeDbKey) ?? defaultHandsFreeDb)
        .clamp(minHandsFreeDb, maxHandsFreeDb);
    _handsFreeAutoBargeInEnabled = prefs.getBool(_prefHandsFreeAutoBargeInKey) ?? false;
    _personaTone = prefs.getString(_prefPersonaToneKey) == 'neutral' ? 'neutral' : 'casual';
    _normX = (prefs.getDouble(_prefPosXKey) ?? 0.0).clamp(0.0, 1.0);
    _normY = (prefs.getDouble(_prefPosYKey) ?? 0.84).clamp(0.0, 1.0);
    _localeId = prefs.getString(_prefLocaleKey) ?? 'id_ID';
    notifyListeners();
    if (_enabled && _wakeWordEnabled && _appForeground) {
      _scheduleWakeWordLoop(delayMs: 1200);
    }
    _reconcileHandsFreeMonitor();
  }

  /// Persists `Mute Suara Nara` (`coredeck_nara_mute_voice_v1`).
  /// When enabled, Nara still listens, transcribes live, runs all tools, and shows
  /// full text replies — strictly suppressing Nara's voice audio & reply ducking.
  Future<void> setMuteNaraVoice(bool value) async {
    if (_muteNaraVoice == value) return;
    _muteNaraVoice = value;
    if (value) {
      _liveAudioPlaying = false;
      _naraTrackStarted = false;
      _speechRequestId++;
      await NativeMediaBridge.flushNaraAudioPlayback();
      await NativeMediaBridge.stopNaraAudioPlayback();
      await _stopAllSpeech();
      if (_visualState == JarvisVisualState.speaking) {
        _visualState = JarvisVisualState.ready;
      }
      _syncMusicDuck();
    }
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefMuteVoiceKey, value);
  }

  /// Centralized smooth ducking for Laptop -> HP `musicAudioPlayer`:
  /// - Mic open (`listening` / `holdRecording`) -> `0.0` (prevents speaker-to-mic echo)
  /// - Nara actively speaking (and not muted)   -> `0.15` (crisp voice intelligibility)
  /// - Otherwise                                -> `1.0` (full laptop speaker audio)
  void _syncMusicDuck({bool delayRestore = false}) {
    final bool micOpen = _isHoldRecording ||
        _isHandsFreeActiveTurn ||
        _holdReleaseTailTimer != null ||
        _visualState == JarvisVisualState.listening;
    final bool naraSpeaking = !_muteNaraVoice &&
        (_liveAudioPlaying ||
            _speechInProgress ||
            _visualState == JarvisVisualState.speaking);

    final double desiredGain;
    final int rampMs;
    if (micOpen) {
      desiredGain = 0.0;
      rampMs = 70;
    } else if (naraSpeaking) {
      desiredGain = 0.15;
      rampMs = 110;
    } else {
      desiredGain = 1.0;
      rampMs = 220;
    }

    if (desiredGain < 1.0) {
      _musicUnduckTimer?.cancel();
      _musicUnduckTimer = null;
      _applyMusicDuck(desiredGain, rampMs: rampMs);
      return;
    }

    if (delayRestore && _lastMusicDuckGain < 0.99) {
      _musicUnduckTimer?.cancel();
      _musicUnduckTimer = Timer(const Duration(milliseconds: 340), () {
        _musicUnduckTimer = null;
        if (_disposed) return;
        final stillBusy = _isHoldRecording ||
            _isHandsFreeActiveTurn ||
            _holdReleaseTailTimer != null ||
            _visualState == JarvisVisualState.listening ||
            (!_muteNaraVoice &&
                (_liveAudioPlaying ||
                    _speechInProgress ||
                    _visualState == JarvisVisualState.speaking));
        if (!stillBusy) {
          _applyMusicDuck(1.0, rampMs: 220);
        }
      });
      return;
    }

    _musicUnduckTimer?.cancel();
    _musicUnduckTimer = null;
    _applyMusicDuck(1.0, rampMs: rampMs);
  }

  void _applyMusicDuck(double gain, {int rampMs = 120}) {
    if ((_lastMusicDuckGain - gain).abs() < 0.005) return;
    _lastMusicDuckGain = gain;
    unawaited(NativeMediaBridge.setMusicAudioDuck(gain, rampMs: rampMs));
    // Smart Auto-Ducking speaker PC (18% while Nara is summoned/listening, restore on idle)
    if (connectionManager.status.isOnline) {
      final shouldDuckPc = gain < 0.5;
      unawaited(
        DeckService(connectionManager)
            .setPcSpeakerDuck(shouldDuckPc, targetPercent: 18)
            .catchError((_) {}),
      );
    }
  }

  /// Converts normalized RMS/peak mic level (`0.0..1.0`) into dBFS (`-60.0..0.0`).
  static double levelToDbfs(double level) {
    final clamped = level.clamp(0.0, 1.0);
    if (clamped <= 0.001) return -60.0;
    final db = 20.0 * (math.log(clamped) / math.ln10);
    return db.clamp(-60.0, 0.0);
  }

  /// Normalized `0.0..1.0` meter bar progress for a dBFS value in `-60..0`.
  static double dbToMeterFraction(double db) {
    return ((db.clamp(-60.0, 0.0) + 60.0) / 60.0).clamp(0.0, 1.0);
  }

  Future<void> setHandsFreeThresholdDb(double db) async {
    final clamped = db.clamp(minHandsFreeDb, maxHandsFreeDb);
    if ((_handsFreeThresholdDb - clamped).abs() < 0.1) return;
    _handsFreeThresholdDb = clamped;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefHandsFreeDbKey, clamped);
  }

  Future<void> setHandsFreeAutoBargeInEnabled(bool enabled) async {
    if (_handsFreeAutoBargeInEnabled == enabled) return;
    _handsFreeAutoBargeInEnabled = enabled;
    _handsFreeBargeInFrames = 0;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefHandsFreeAutoBargeInKey, enabled);
  }

  /// 1-tap toggle between Hands-Free 2.0 and Hold-to-Talk without opening Settings.
  Future<void> toggleHandsFreeQuick() async {
    HapticFeedback.selectionClick();
    final next = _inputMode == NaraInputMode.handsFree
        ? NaraInputMode.holdToTalk
        : NaraInputMode.handsFree;
    await setInputMode(next);
  }

  void setHandsFreeQuickMuted(bool muted) {
    if (_handsFreeQuickMuted == muted) return;
    _handsFreeQuickMuted = muted;
    _handsFreeMonitorGen++;
    if (muted) {
      final hadActiveTurn = _handsFreeGateOpen || _isHandsFreeActiveTurn;
      _resetHandsFreeTurnFlags();
      if (hadActiveTurn) {
        unawaited(_abortHandsFreeTurn(expectedGen: _handsFreeMonitorGen));
      }
      _stopHandsFreeMonitor();
      _liveMicDb = -60.0;
    } else {
      // Reset any stuck Hands-Free gate, silence/endpointing timers, and visual/command state
      // before force-rearming mic capture so Nara immediately listens after Mute -> Unmute.
      _resetHandsFreeTurnFlags();
      _handsFreeNoiseFloorDb = -54.0;
      _liveMicDb = -60.0;
      if (!_isHoldRecording) {
        _isHandlingCommand = false;
        _liveAudioPlaying = false;
        _speechInProgress = false;
        if (_visualState != JarvisVisualState.idle && _visualState != JarvisVisualState.ready) {
          _visualState = JarvisVisualState.idle;
          _liveTranscript = '';
          _soundLevel = 0.0;
        }
      }
      _reconcileHandsFreeMonitor(forceRestart: true);
    }
    notifyListeners();
  }

  void _resetHandsFreeTurnFlags() {
    _handsFreeSilenceTimer?.cancel();
    _handsFreeSilenceTimer = null;
    _handsFreeGateOpen = false;
    _isHandsFreeActiveTurn = false;
    _handsFreeTurnEndPending = false;
    _handsFreeUsesGroqStt = false;
    _handsFreeOnsetFrames = 0;
    _handsFreeBargeInFrames = 0;
    _handsFreeSpeakingStartedAt = null;
  }

  void _reconcileHandsFreeMonitor({bool forceRestart = false}) {
    final shouldMonitor = _enabled &&
        _inputMode == NaraInputMode.handsFree &&
        _appForeground &&
        !_pausedByExternalMic &&
        !_handsFreeQuickMuted &&
        !_disposed;
    if (!shouldMonitor) {
      _stopHandsFreeMonitor();
      return;
    }
    if (_isHoldRecording) {
      return;
    }
    if (_handsFreeMonitoring && !forceRestart) {
      return;
    }
    _startHandsFreeMonitor(forceRestart: forceRestart);
  }

  void _startHandsFreeMonitor({bool forceRestart = false}) {
    if (_disposed) return;
    if (_handsFreeMonitoring && !forceRestart) return;
    final gen = ++_handsFreeMonitorGen;
    _handsFreeMonitoring = true;
    _handsFreeOnsetFrames = 0;
    _handsFreeBargeInFrames = 0;
    NativeMediaBridge.setMicCallbacks(
      onPcmChunk: (pcm) {
        if (_disposed || pcm.isEmpty || !_isHandsFreeActiveTurn) return;
        _appendHoldSttPcm(pcm);
        if (_handsFreeUsesGroqStt) return;
        final s = _liveSocket;
        if (_liveActive && s != null && s.readyState == WebSocket.open) {
          try {
            s.add(pcm);
            _liveSentPcmBytes += pcm.length;
          } catch (_) {}
        } else {
          _enqueuePreConnectPcm(pcm);
        }
      },
      onVoiceMetrics: (rms, zcr) {
        if (_disposed || !_handsFreeMonitoring) return;
        if (_isHandsFreeActiveTurn) {
          final mapped = (0.14 + (rms * 4.5).clamp(0.0, 1.0) * 0.86).clamp(0.12, 1.0);
          _pushWaveformSample(mapped);
          _soundLevel = mapped;
        }
        processHandsFreeMicLevel(rms, zcr: zcr);
      },
    );
    unawaited(
      NativeMediaBridge.startPhoneMicCapture().then((ok) {
        if (!ok && !_disposed && gen == _handsFreeMonitorGen) {
          _handsFreeMonitoring = false;
          _resetHandsFreeTurnFlags();
          _liveMicDb = -60.0;
          notifyListeners();
        }
      }),
    );
  }

  void _stopHandsFreeMonitor() {
    _handsFreeMonitorGen++;
    _resetHandsFreeTurnFlags();
    if (!_handsFreeMonitoring) return;
    _handsFreeMonitoring = false;
    _liveMicDb = -60.0;
    if (!_isHoldRecording) {
      NativeMediaBridge.setMicCallbacks(onPcmChunk: null, onLevel: null, onVoiceMetrics: null);
      unawaited(NativeMediaBridge.stopPhoneMicCapture());
    }
  }

  Future<void> _abortHandsFreeTurn({int? expectedGen}) async {
    _stopRecordingTelemetry();
    _resetHandsFreeTurnFlags();
    _liveInputBuffer = '';
    _liveTranscript = '';
    _liveCommittedUserMessageId = null;
    _pendingLiveToolSummary = null;
    _clearHoldSttPcm();
    _livePreConnectPcmQueue.clear();
    _livePreConnectBufferedBytes = 0;
    final stillSameMuteEpoch = expectedGen == null || expectedGen == _handsFreeMonitorGen;
    final preserveMic = _handsFreeMonitoring || !_handsFreeQuickMuted || !stillSameMuteEpoch;
    await _stopLiveSession(keepHandsFreeMic: preserveMic);
    if (stillSameMuteEpoch) {
      _collapseToIdle();
    }
  }

  /// True Barge-In: immediately flushes Nara's audio playback, locks whatever Nara already spoke
  /// into chat history, and seamlessly opens a fresh Hands-Free turn carrying the 400ms pre-roll.
  Future<void> interruptForBargeIn() async {
    if (_disposed || _inputMode != NaraInputMode.handsFree || _handsFreeQuickMuted) return;
    _commitLiveOutputIfNeeded();
    _liveAudioPlaying = false;
    _speechRequestId++;
    await NativeMediaBridge.flushNaraAudioPlayback();
    await _stopAllSpeech();
    _handsFreeBargeInFrames = 0;
    _handsFreeSpeakingStartedAt = null;
    _handsFreeGateOpen = true;
    _isHandsFreeActiveTurn = true;
    _handsFreeSilenceTimer?.cancel();
    _handsFreeSilenceTimer = null;
    await _startHandsFreeTurn(isBargeIn: true);
  }

  /// Dedicated Hands-Free 2.0 turn starter — completely decoupled from Hold-to-Talk (`_isHoldRecording`).
  /// Keeps the persistent 16kHz PhoneMicStreamer & `onLevel` callback running so auto-endpointing
  /// and barge-in work reliably without restarting AudioRecord.
  Future<void> _startHandsFreeTurn({bool isBargeIn = false}) async {
    if (_disposed || !_enabled || _inputMode != NaraInputMode.handsFree) return;
    _stopWakeWordListening();
    _autoCollapseTimer?.cancel();
    _confirmTimer?.cancel();
    _followUpSilenceTimer?.cancel();
    _followUpStartTimer?.cancel();
    _pendingConfirmIntent = null;
    _isHandlingCommand = false;
    _finalHandledForCurrentSession = false;
    _expectFollowUpAfterSpeech = false;
    _speechRequestId++;

    _commitLiveInputIfNeeded();
    _commitLiveOutputIfNeeded();

    HapticFeedback.lightImpact();

    final preRoll = await NativeMediaBridge.getPhoneMicPreRoll();
    if (_disposed || !_handsFreeGateOpen) return;

    // Fast path: reuse existing open Live session with 0ms reconnect
    final existing = _liveSocket;
    if (_liveActive &&
        _liveManualVad &&
        !_prefersGroqWhisperHoldPath &&
        existing != null &&
        existing.readyState == WebSocket.open) {
      await NativeMediaBridge.flushNaraAudioPlayback();
      if (!_muteNaraVoice && !_naraTrackStarted) {
        _naraTrackStarted = await NativeMediaBridge.startNaraAudioPlayback(
          sampleRate: 24000,
          channels: 1,
        );
      }
      await _stopAllSpeech();
      _liveAudioPlaying = false;
      _liveInputBuffer = '';
      _liveOutputBuffer = '';
      _pendingLiveToolSummary = null;
      _liveCommittedUserMessageId = null;
      _liveTurnProvider = _activeProvider ?? 'gemini_live';
      _liveTurnModel = _activeModel;
      _liveSentPcmBytes = 0;
      _handsFreeUsesGroqStt = false;
      _handsFreeTurnEndPending = false;
      _clearHoldSttPcm();
      _livePreConnectPcmQueue.clear();
      _livePreConnectBufferedBytes = 0;
      _isHandsFreeActiveTurn = true;
      _startRecordingTelemetry();
      _visualState = JarvisVisualState.listening;
      _liveTranscript = '';
      _responseText = isBargeIn
          ? (isEnglish ? 'Listening (interrupted)...' : 'Mendengarkan...')
          : (isEnglish ? 'Listening (Hands-Free)...' : 'Mendengarkan (Hands-Free)...');
      _soundLevel = 0.30;
      _syncMusicDuck();
      notifyListeners();

      try {
        existing.add(jsonEncode({'type': 'activity_start', 'locale': _localeId}));
        if (preRoll.isNotEmpty) {
          existing.add(preRoll);
          _liveSentPcmBytes += preRoll.length;
          _appendHoldSttPcm(preRoll);
        }
      } catch (_) {}
      return;
    }

    // Fresh Live or Groq Whisper STT turn while preserving the persistent Hands-Free mic monitor!
    await _stopLiveSession(keepHandsFreeMic: true);
    if (_disposed || !_handsFreeGateOpen) return;
    final gen = ++_sessionGen;
    _isHandsFreeActiveTurn = true;
    _handsFreeTurnEndPending = false;
    _handsFreeUsesGroqStt = false;
    _clearHoldSttPcm();
    _liveInputBuffer = '';
    _liveOutputBuffer = '';
    _pendingLiveToolSummary = null;
    _liveCommittedUserMessageId = null;
    _liveSentPcmBytes = 0;
    _livePreConnectPcmQueue.clear();
    _livePreConnectBufferedBytes = 0;

    if (preRoll.isNotEmpty) {
      _appendHoldSttPcm(preRoll);
      _enqueuePreConnectPcm(preRoll);
    }

    _startRecordingTelemetry();
    _visualState = JarvisVisualState.listening;
    _liveTranscript = '';
    _responseText = isEnglish ? 'Listening (Hands-Free)...' : 'Mendengarkan (Hands-Free)...';
    _soundLevel = 0.30;
    _syncMusicDuck();
    notifyListeners();

    await _stopAllSpeech();
    if (gen != _sessionGen || _disposed) return;

    if (connectionManager.status.isOnline && !_pausedByExternalMic) {
      if (_prefersGroqWhisperHoldPath) {
        _handsFreeUsesGroqStt = true;
        if (_handsFreeTurnEndPending && !_isHandsFreeActiveTurn) {
          _handsFreeTurnEndPending = false;
          await _finalizeGroqWhisperHandsFreeTurn(gen);
        }
        return;
      }

      final liveRes = await _tryStartGeminiLiveSession(
        gen,
        manualVad: true,
        micAlreadyStarted: true,
      );
      if (liveRes.started || gen != _sessionGen) return;

      // Seamless fallback to Groq Whisper STT without breaking persistent Hands-Free mic
      _livePreConnectPcmQueue.clear();
      _livePreConnectBufferedBytes = 0;
      _handsFreeUsesGroqStt = true;
      if (!_isHandsFreeActiveTurn) {
        if (_holdSttPcmBuffer.length >= 3200) {
          await _finalizeGroqWhisperHandsFreeTurn(gen);
        } else {
          _clearHoldSttPcm();
          _collapseToIdle();
        }
      }
      return;
    }

    // Offline fallback
    _resetHandsFreeTurnFlags();
    _collapseToIdle();
  }

  /// Auto-endpointing commit for Hands-Free 2.0 (~900ms silence detected).
  /// Keeps the persistent mic monitor alive so True Barge-In & rapid re-arm work seamlessly.
  Future<void> _finishHandsFreeTurn() async {
    if (!_isHandsFreeActiveTurn && !_handsFreeGateOpen) return;
    final gen = _sessionGen;
    _handsFreeSilenceTimer?.cancel();
    _handsFreeSilenceTimer = null;
    _handsFreeGateOpen = false;
    _isHandsFreeActiveTurn = false;
    _handsFreeOnsetFrames = 0;
    _stopRecordingTelemetry();

    _commitLiveInputIfNeeded();
    _liveTranscript = '';
    _visualState = JarvisVisualState.thinking;
    _responseText = isEnglish ? 'Thinking...' : 'Memproses...';
    _soundLevel = 0.0;
    _syncMusicDuck();
    notifyListeners();

    if (_handsFreeUsesGroqStt) {
      await _finalizeGroqWhisperHandsFreeTurn(gen);
      return;
    }

    final s = _liveSocket;
    if (_liveActive && s != null && s.readyState == WebSocket.open) {
      _flushPreConnectPcm(s);
      if (_liveSentPcmBytes < 3200) {
        _clearHoldSttPcm();
        _collapseToIdle();
        return;
      }
      _sendLiveSilencePadAndActivityEnd(s);
      _clearHoldSttPcm();
      return;
    }

    if (_liveConnecting) {
      _handsFreeTurnEndPending = true;
      return;
    }

    if (_holdSttPcmBuffer.length >= 3200 && connectionManager.status.isOnline) {
      await _finalizeGroqWhisperHandsFreeTurn(gen);
      return;
    }

    _collapseToIdle();
  }

  Future<void> _finalizeGroqWhisperHandsFreeTurn(int gen) async {
    _syncMusicDuck();
    if (gen != _sessionGen) return;

    final pcmBytes = _holdSttPcmBuffer.takeBytes();
    _handsFreeUsesGroqStt = false;
    if (pcmBytes.length < 3200) {
      _collapseToIdle();
      return;
    }

    _visualState = JarvisVisualState.thinking;
    _responseText = isEnglish ? 'Transcribing...' : 'Mentranskrip...';
    _soundLevel = 0.0;
    notifyListeners();

    final sttRes = await transcribeWithGroqWhisper(pcmBytes);
    if (gen != _sessionGen) return;
    if (sttRes == null || !sttRes.ok || sttRes.text.isEmpty) {
      _collapseToIdle();
      return;
    }

    await _handleFinalTranscript(sttRes.text, gen, speakReply: true);
  }

  /// Processes a live normalized unboosted RMS sample (`0.0..1.0`) for Hands-Free 2.0:
  /// Returns true when a transcript is pure background noise (`<noise>`, `[music]`,
  /// punctuation-only, or fewer than 2 letters) and must be ignored silently with zero reply.
  static bool isGarbageUtterance(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return true;
    final strippedTags = trimmed
        .replaceAll(RegExp(r'<[^>]*>', caseSensitive: false), ' ')
        .replaceAll(RegExp(r'\[[^\]]*\]', caseSensitive: false), ' ')
        .trim();
    if (strippedTags.isEmpty) return true;
    final lettersOnly = strippedTags.replaceAll(RegExp(r'[^a-zA-Z\u00C0-\u024F]'), '');
    if (lettersOnly.length < 2) return true;
    final lower = strippedTags.toLowerCase();
    if (lower == 'noise' || lower == 'silence' || lower == 'inaudible' || lower == 'hmm' || lower == 'uh') {
      return true;
    }
    return false;
  }

  /// Checks whether per-frame Zero-Crossing Rate lies inside human vocal band (0.015..0.30)
  /// to reject steady AC/fan hiss (>0.30) and low-frequency rumble/hum (<0.015).
  static bool isVocalZcr(double zcr) =>
      zcr >= _handsFreeVocalZcrMin && zcr <= _handsFreeVocalZcrMax;

  /// Processes a live normalized unboosted RMS sample (`0.0..1.0`) + optional ZCR for Hands-Free 2.0:
  /// - Tracks adaptive ambient noise floor (`_handsFreeNoiseFloorDb`) while idle.
  /// - Requires >= 200ms attack (5 consecutive 40ms voiced frames) above `max(threshold, noiseFloor + 12 dB)`
  ///   AND vocal ZCR band to trigger.
  /// - Auto Barge-In is opt-in (default OFF); when ON, requires >= 400ms (10 frames) at `>= noiseFloor + 14 dB`
  ///   and vocal ZCR so nearby speech / Reels on another phone won't cut Nara off.
  @visibleForTesting
  void processHandsFreeMicLevel(double normalizedLevel, {double zcr = 0.08}) {
    if (_disposed || _inputMode != NaraInputMode.handsFree || _handsFreeQuickMuted) {
      _liveMicDb = -60.0;
      return;
    }

    final db = levelToDbfs(normalizedLevel);
    final changed = (db - _liveMicDb).abs() >= 0.6;
    _liveMicDb = db;
    final bool vocalOk = isVocalZcr(zcr);

    final bool naraSpeaking = _liveAudioPlaying ||
        _speechInProgress ||
        _visualState == JarvisVisualState.speaking;

    // Optional Auto Barge-In while Nara is speaking (default OFF; strict +14 dB / >= 400ms when ON)
    if (naraSpeaking && !_handsFreeGateOpen) {
      if (!_handsFreeAutoBargeInEnabled) {
        _handsFreeBargeInFrames = 0;
        if (changed) notifyListeners();
        return;
      }
      final now = DateTime.now();
      _handsFreeSpeakingStartedAt ??= now;
      if (now.difference(_handsFreeSpeakingStartedAt!) >= _handsFreeBargeInGrace) {
        final bargeInThreshold = math
            .max(
              _handsFreeThresholdDb + _handsFreeBargeInBoostDb,
              _handsFreeNoiseFloorDb + _handsFreeBargeInNoiseMarginDb,
            )
            .clamp(minHandsFreeDb, -4.0);
        if (db >= bargeInThreshold && vocalOk) {
          _handsFreeBargeInFrames++;
          if (_handsFreeBargeInFrames >= _handsFreeBargeInRequiredFrames) {
            unawaited(interruptForBargeIn());
          }
        } else {
          _handsFreeBargeInFrames = 0;
        }
      }
      if (changed) notifyListeners();
      return;
    }

    _handsFreeSpeakingStartedAt = null;
    _handsFreeBargeInFrames = 0;

    if (_isHandlingCommand || _visualState == JarvisVisualState.confirming) {
      if (changed) notifyListeners();
      return;
    }

    if (!_handsFreeGateOpen) {
      final onsetThreshold = math
          .max(_handsFreeThresholdDb, _handsFreeNoiseFloorDb + _handsFreeNoiseFloorMarginDb)
          .clamp(minHandsFreeDb, -6.0);
      if (db >= onsetThreshold && vocalOk) {
        _handsFreeOnsetFrames++;
        if (_handsFreeOnsetFrames >= _handsFreeOnsetRequiredFrames) {
          _handsFreeOnsetFrames = 0;
          _handsFreeGateOpen = true;
          _isHandsFreeActiveTurn = true;
          _handsFreeSilenceTimer?.cancel();
          _handsFreeSilenceTimer = null;
          unawaited(_startHandsFreeTurn());
        }
      } else {
        _handsFreeOnsetFrames = 0;
        if (db < _handsFreeThresholdDb || !vocalOk) {
          _handsFreeNoiseFloorDb =
              (_handsFreeNoiseFloorDb * 0.94 + db * 0.06).clamp(-60.0, -22.0);
        }
      }
    } else {
      if (db >= _handsFreeThresholdDb - _handsFreeHysteresisDb && vocalOk) {
        _handsFreeSilenceTimer?.cancel();
        _handsFreeSilenceTimer = null;
      } else {
        _handsFreeSilenceTimer ??= Timer(_handsFreeSilenceHang, () {
          _handsFreeSilenceTimer = null;
          if (_disposed || !_handsFreeGateOpen) return;
          unawaited(_finishHandsFreeTurn());
        });
      }
    }

    if (changed) notifyListeners();
  }

  Future<void> setInputMode(NaraInputMode mode) async {
    if (_inputMode == mode) return;
    _inputMode = mode;
    if (mode != NaraInputMode.handsFree) {
      _stopHandsFreeMonitor();
      _handsFreeGateOpen = false;
    } else {
      _reconcileHandsFreeMonitor();
    }
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefInputModeKey, mode.name);
  }

  void setAppForeground(bool foreground) {
    _appForeground = foreground;
    if (!foreground) {
      _stopWakeWordListening();
      _stopHandsFreeMonitor();
      if (_liveActive || _visualState == JarvisVisualState.listening) {
        cancel();
      }
    } else {
      if (_enabled && _wakeWordEnabled && _visualState == JarvisVisualState.idle) {
        _scheduleWakeWordLoop(delayMs: 700);
      }
      _reconcileHandsFreeMonitor();
    }
  }

  Future<void> setEnabled(bool value) async {
    _enabled = value;
    if (!value) {
      _stopWakeWordListening();
      _stopHandsFreeMonitor();
      await cancel();
    } else {
      if (_wakeWordEnabled && _appForeground) {
        _scheduleWakeWordLoop(delayMs: 500);
      }
      _reconcileHandsFreeMonitor();
    }
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefEnabledKey, value);
  }

  Future<void> setWakeWordEnabled(bool value) async {
    _wakeWordEnabled = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefWakeWordKey, value);
    if (value && _enabled && _appForeground && _visualState == JarvisVisualState.idle) {
      _scheduleWakeWordLoop(delayMs: 400);
    } else if (!value) {
      _stopWakeWordListening();
    }
  }

  Future<void> setPersonaTone(String tone) async {
    final normalized = tone.trim().toLowerCase() == 'neutral' ? 'neutral' : 'casual';
    if (_personaTone == normalized) return;
    _personaTone = normalized;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefPersonaToneKey, normalized);
    if (connectionManager.status.isOnline) {
      unawaited(
        DeckService(connectionManager)
            .setNaraPersonaTone(normalized)
            .catchError((_) => false),
      );
    }
  }

  Future<void> setLocale(String locale) async {
    _localeId = locale;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefLocaleKey, locale);
    if (_ttsInitialized) {
      await _configureTtsLanguage();
    }
  }

  Future<void> toggleLocale() {
    return setLocale(isEnglish ? 'id_ID' : 'en_US');
  }

  Future<void> savePosition(double normX, double normY) async {
    _normX = normX.clamp(0.0, 1.0);
    _normY = normY.clamp(0.0, 1.0);
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefPosXKey, _normX);
    await prefs.setDouble(_prefPosYKey, _normY);
  }

  Future<void> resetPosition() async {
    await savePosition(0.0, 0.84);
  }

  Future<void> _ensureTtsReady() async {
    if (_ttsInitialized) return;
    _ttsInitialized = true;
    try {
      await _tts.setPitch(0.95);
      await _tts.setSpeechRate(0.50);
      await _tts.setVolume(1.0);
      _tts.setCompletionHandler(_onNativeSpeechCompleted);
      _tts.setCancelHandler(() => _speechInProgress = false);
      await _configureTtsLanguage();
    } catch (_) {}
  }

  Future<void> _configureTtsLanguage() async {
    try {
      await _tts.setLanguage(isEnglish ? 'en-GB' : 'id-ID');
    } catch (_) {
      try {
        await _tts.setLanguage(isEnglish ? 'en-US' : 'id-ID');
      } catch (_) {}
    }
  }

  Future<void> _stopAllSpeech() async {
    final wasSpeaking = _speechInProgress;
    _speechInProgress = false;
    await NativeMediaBridge.stopTtsAudio();
    try {
      await _tts.stop();
    } catch (_) {}
    _syncMusicDuck();
    if (wasSpeaking) {
      // Brief settle so Android AudioFocus / MediaPlayer releases cleanly before next utterance
      await Future<void>.delayed(const Duration(milliseconds: 45));
    }
  }

  void _onNativeSpeechCompleted() {
    _speechInProgress = false;
    _syncMusicDuck();
    if (_visualState == JarvisVisualState.speaking ||
        _visualState == JarvisVisualState.success ||
        _visualState == JarvisVisualState.warning) {
      _autoCollapseTimer?.cancel();
      if (_expectFollowUpAfterSpeech && _enabled && _appForeground) {
        _expectFollowUpAfterSpeech = false;
        _followUpStartTimer?.cancel();
        // Brief breath after TTS ends so Android AudioFocus releases & mic won't catch TTS echo
        _followUpStartTimer = Timer(const Duration(milliseconds: 280), () {
          if (_enabled &&
              _appForeground &&
              !_speechInProgress &&
              _visualState != JarvisVisualState.idle &&
              _visualState != JarvisVisualState.confirming) {
            startListening(isFollowUp: true);
          }
        });
      } else {
        _expectFollowUpAfterSpeech = false;
        _resetHandsFreeTurnFlags();
        final delayMs = _inputMode == NaraInputMode.handsFree ? 280 : 650;
        _autoCollapseTimer = Timer(Duration(milliseconds: delayMs), _collapseToIdle);
      }
    }
  }

  static String _sanitizeForSpeech(String text) {
    return text
        .replaceAll(RegExp(r'[*_`#]'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  /// Speaks strictly ONCE using Microsoft Edge Neural TTS via Windows Agent,
  /// falling back cleanly to `flutter_tts` ONLY if offline or Edge-TTS failed.
  /// Guarded by both [_speechRequestId] cancellation and `(gen, text)` dedup so TTS NEVER repeats 2x.
  Future<void> _speakOnce(String text, {required int gen, bool enterSpeakingVisual = true}) async {
    final clean = _sanitizeForSpeech(text);
    if (clean.isEmpty || gen != _sessionGen) return;

    // Mute Suara Nara: skip voice audio & never duck laptop speaker audio; keep text replies intact!
    if (_muteNaraVoice) {
      _speechInProgress = false;
      _syncMusicDuck();
      if (_visualState != JarvisVisualState.confirming) {
        _autoCollapseTimer?.cancel();
        _autoCollapseTimer = Timer(const Duration(milliseconds: 2800), _collapseToIdle);
      }
      return;
    }

    final now = DateTime.now();
    if (_lastSpokenGen == gen &&
        _lastSpokenText == clean &&
        now.difference(_lastSpokenAt).inMilliseconds < 3500) {
      return;
    }
    _lastSpokenGen = gen;
    _lastSpokenText = clean;
    _lastSpokenAt = now;

    final reqId = ++_speechRequestId;
    await _stopAllSpeech();
    if (reqId != _speechRequestId || gen != _sessionGen || _muteNaraVoice) return;

    _speechInProgress = true;
    if (enterSpeakingVisual && _visualState != JarvisVisualState.confirming) {
      _visualState = JarvisVisualState.speaking;
      notifyListeners();
    }
    _syncMusicDuck();

    // 1. Prefer Microsoft Edge Neural TTS from Windows Agent
    if (connectionManager.status.isOnline) {
      final deck = DeckService(connectionManager);
      final mp3 = await deck.synthesizeNaraTts(clean, locale: _localeId);
      if (reqId != _speechRequestId || gen != _sessionGen || _muteNaraVoice) {
        _speechInProgress = false;
        _syncMusicDuck();
        return;
      }
      if (mp3 != null && mp3.isNotEmpty) {
        final played = await NativeMediaBridge.playTtsAudioBytes(mp3);
        if (reqId != _speechRequestId || gen != _sessionGen || _muteNaraVoice) {
          await NativeMediaBridge.stopTtsAudio();
          _speechInProgress = false;
          _syncMusicDuck();
          return;
        }
        if (played) {
          _autoCollapseTimer?.cancel();
          _autoCollapseTimer = Timer(const Duration(seconds: 9), _collapseToIdle);
          return;
        }
      }
    }

    // 2. Fallback to Android local flutter_tts ONLY when offline or Edge-TTS failed
    if (reqId != _speechRequestId || gen != _sessionGen || _muteNaraVoice) {
      _speechInProgress = false;
      _syncMusicDuck();
      return;
    }
    await _ensureTtsReady();
    if (reqId != _speechRequestId || gen != _sessionGen || _muteNaraVoice) {
      _speechInProgress = false;
      _syncMusicDuck();
      return;
    }
    try {
      await _tts.stop();
      await _tts.speak(clean);
      _autoCollapseTimer?.cancel();
      _autoCollapseTimer = Timer(const Duration(seconds: 6), _collapseToIdle);
    } catch (_) {
      _speechInProgress = false;
      _syncMusicDuck();
      _autoCollapseTimer?.cancel();
      _autoCollapseTimer = Timer(const Duration(milliseconds: 1600), _collapseToIdle);
    }
  }

  Future<bool> _ensureSttReady() async {
    if (_sttInitialized) return true;
    try {
      _sttInitialized = await _stt.initialize(
        onStatus: _onSttStatus,
        onError: (_) {
          if (_wakeWordListening) {
            _wakeWordListening = false;
            _scheduleWakeWordLoop(delayMs: 1200);
            return;
          }
          if (_visualState == JarvisVisualState.listening &&
              !_isHandlingCommand &&
              !_finalHandledForCurrentSession) {
            if (_liveTranscript.trim().isNotEmpty) {
              _handleFinalTranscript(_liveTranscript, _sessionGen, speakReply: true);
            } else if (_isFollowUpListening) {
              // Silent 7s follow-up expiry -> close cleanly back to Idle without warning
              _collapseToIdle();
            } else {
              _showResult(
                JarvisVisualState.warning,
                isEnglish ? 'No speech detected.' : 'Tidak ada suara terdeteksi.',
                speak: false,
                recordInHistory: false,
                gen: _sessionGen,
              );
            }
          } else if (_enabled &&
              _wakeWordEnabled &&
              _appForeground &&
              _visualState == JarvisVisualState.idle &&
              !_speechInProgress) {
            _scheduleWakeWordLoop(delayMs: 1400);
          }
        },
      );
    } catch (_) {
      _sttInitialized = false;
    }
    return _sttInitialized;
  }

  /// Executes a typed text command from NaraChatSheet through the exact same
  /// local parser -> AI fallback -> guardrail -> multi-step execution pipeline.
  Future<void> sendTextCommand(String text, {bool speakReply = false}) async {
    final clean = text.trim();
    if (clean.isEmpty) return;

    // Bug #6: Never wipe an in-progress spoken Nara bubble when user starts a new typed turn.
    _commitLiveInputIfNeeded();
    _commitLiveOutputIfNeeded();

    _stopWakeWordListening();
    _autoCollapseTimer?.cancel();
    _confirmTimer?.cancel();
    _pendingConfirmIntent = null;
    _isHandlingCommand = false;
    _finalHandledForCurrentSession = false;
    _speechRequestId++;
    final gen = ++_sessionGen;

    if (_sttInitialized) {
      try {
        await _stt.cancel();
      } catch (_) {}
    }
    if (_speechInProgress) {
      await _stopAllSpeech();
    }
    if (gen != _sessionGen) return;

    // Bug #5: NEVER echo user text into the left thinking pill; keep liveTranscript empty
    // while user text lives strictly on the right-aligned user bubble.
    _liveTranscript = '';
    _visualState = JarvisVisualState.thinking;
    _responseText = isEnglish ? 'Thinking...' : 'Memproses...';
    notifyListeners();

    await _handleFinalTranscript(clean, gen, speakReply: speakReply);
  }

  static bool _isFollowUpDismissal(String text) {
    final clean = text
        .toLowerCase()
        .replaceAll(RegExp(r'[^\w\s]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (clean.isEmpty) return false;
    return RegExp(
      r'^(?:udah|sudah|cukup|cukup deh|udah deh|sudah cukup|makasih|terima kasih|thanks|thank you|done|stop|tutup|selesai|bye|nggak|tidak|engga|gak|gak ada|tidak ada|ga ada|nope|no thanks)$',
    ).hasMatch(clean);
  }

  /// Opens Nara in calm bottom-center standby (used when user quick-taps idle orb in Hold-to-Talk mode).
  void openReadyPanel() {
    if (!_enabled) return;
    _stopWakeWordListening();
    _autoCollapseTimer?.cancel();
    HapticFeedback.selectionClick();
    _visualState = JarvisVisualState.ready;
    _liveTranscript = '';
    _responseText = isEnglish ? 'Hold orb to speak' : 'Tahan orb untuk bicara';
    _soundLevel = 0.0;
    notifyListeners();
    _autoCollapseTimer = Timer(const Duration(seconds: 5), () {
      if (_visualState == JarvisVisualState.ready && !_isHoldRecording) {
        cancel();
      }
    });
  }

  /// Returns true when [text] contains stray non-Latin scripts (Devanagari/Hindi,
  /// Arabic, Cyrillic, CJK, Hangul, Thai, Hebrew).
  static bool containsNonLatinScript(String text) {
    if (text.isEmpty) return false;
    return _nonLatinScriptRegex.hasMatch(text);
  }

  /// Strips stray non-Latin script hallucinations while preserving intentional
  /// leading/trailing spaces on valid Latin chunks. Returns `''` if the chunk was
  /// exclusively non-Latin.
  static String stripNonLatinScript(String text) {
    if (text.isEmpty) return '';
    if (!_nonLatinScriptRegex.hasMatch(text)) return text;
    final stripped = text.replaceAll(_nonLatinScriptRegex, '');
    if (stripped.trim().isEmpty) return '';
    return stripped.replaceAll(RegExp(r' {2,}'), ' ');
  }

  static final RegExp _fencedJsonBlockRegex = RegExp(
    r'```(?:json)?\s*[\{\[][\s\S]*?[\}\]]\s*```',
    caseSensitive: false,
  );
  static final RegExp _knownSnakeToolCallRegex = RegExp(
    r'\b(?:player_control|switch_tab|open_url|click_element|get_page_snapshot|scan_screen|click_on_screen|scroll_container|show_som_badges|hide_som_badges|auto_scroll|set_audio_output|toggle_phone_mic|set_phone_mic_loopback|list_tabs|close_tab|window_action|press_key|type_text|sleep_timer|skip_ad|skip_intro)\b(?:\s*\([^)]*\))?',
    caseSensitive: false,
  );
  static final RegExp _genericSnakeCallRegex = RegExp(
    r'\b[a-z][a-z0-9]*(?:_[a-z0-9]+)+\s*\([^)]*\)',
  );
  static final RegExp _jsonLeakKeyHintRegex = RegExp(
    r'"(?:reqId|ok|tool|action|result|args|tabId|acted|needsTrustedClick|elements|snapshot|pinned|status|error|message|command|payload)"\s*:',
    caseSensitive: false,
  );

  static String _stripEmbeddedJsonPayloads(String input) {
    if (!input.contains('{') && !input.contains('[')) return input;

    // Fast path: if entire trimmed payload parses as a JSON object or JSON array, suppress it.
    final trimmed = input.trim();
    if ((trimmed.startsWith('{') && trimmed.endsWith('}')) ||
        (trimmed.startsWith('[') && trimmed.endsWith(']'))) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map || decoded is List) return '';
      } catch (_) {
        if (_jsonLeakKeyHintRegex.hasMatch(trimmed)) return '';
      }
    }

    final out = StringBuffer();
    int i = 0;
    while (i < input.length) {
      final ch = input[i];
      if (ch == '{' || ch == '[') {
        final open = ch;
        final close = ch == '{' ? '}' : ']';
        int depth = 0;
        bool inStr = false;
        bool escape = false;
        int end = -1;
        for (int j = i; j < input.length; j++) {
          final c = input[j];
          if (inStr) {
            if (escape) {
              escape = false;
            } else if (c == r'\') {
              escape = true;
            } else if (c == '"') {
              inStr = false;
            }
            continue;
          }
          if (c == '"') {
            inStr = true;
          } else if (c == open) {
            depth++;
          } else if (c == close) {
            depth--;
            if (depth == 0) {
              end = j;
              break;
            }
          }
        }
        if (end != -1) {
          final slice = input.substring(i, end + 1);
          bool isJsonPayload = false;
          if (_jsonLeakKeyHintRegex.hasMatch(slice)) {
            isJsonPayload = true;
          } else if (slice.contains('":')) {
            try {
              final decoded = jsonDecode(slice);
              if (decoded is Map || (decoded is List && decoded.isNotEmpty && decoded.first is Map)) {
                isJsonPayload = true;
              }
            } catch (_) {}
          }
          if (isJsonPayload) {
            i = end + 1;
            continue;
          }
        } else if (_jsonLeakKeyHintRegex.hasMatch(input.substring(i))) {
          // Truncated streaming JSON payload like `{"reqId":"abc"...` — drop the leaked tail.
          break;
        }
      }
      out.write(ch);
      i++;
    }
    return out.toString();
  }

  /// Removes hidden internal tags (`[Active: ...]`), raw JSON tool payloads (`{"reqId":...}`),
  /// raw `snake_case` tool names/calls, and stray non-Latin scripts before displaying text to the user.
  static String sanitizeVisibleText(String text) {
    if (text.isEmpty) return '';
    var cleaned = text
        .replaceAll(_hiddenActiveTagRegex, '')
        .replaceAll(_fencedJsonBlockRegex, '');
    cleaned = _stripEmbeddedJsonPayloads(cleaned);
    cleaned = cleaned
        .replaceAll(_knownSnakeToolCallRegex, '')
        .replaceAll(_genericSnakeCallRegex, '');
    cleaned = stripNonLatinScript(cleaned);
    if (cleaned.trim().isEmpty) return '';
    return cleaned
        .replaceAll(RegExp(r'\s+([,.;!?])'), r'$1')
        .replaceAll(RegExp(r' {2,}'), ' ')
        .trim();
  }

  /// Appends incremental Gemini Live transcription chunks cleanly:
  /// - Preserves intentional leading/trailing spaces so words NEVER glue together
  ///   (`sekarangsudahteruka`, `telahdiminimalkan`).
  /// - Joins sub-word tokens without injecting fake spaces (`Clic` + `k` + ` mini` + `mize` -> `Click minimize`).
  /// - Filters stray non-Latin script hallucinations and hidden `[Active: ...]` tags.
  /// - Inserts a clean space after sentence/clause punctuation when followed directly by a letter.
  static String mergeTranscriptChunk(String existing, String chunk) {
    if (chunk.isEmpty) return existing;
    final cleaned = chunk
        .replaceAll('\u200B', '')
        .replaceAll('\uFEFF', '')
        .replaceAll('\u00A0', ' ')
        .replaceAll('\t', ' ')
        .replaceAll(_hiddenActiveTagRegex, '');
    final filtered = stripNonLatinScript(cleaned);
    if (filtered.isEmpty) return existing;
    if (existing.isEmpty) return filtered.trimLeft();

    var sep = '';
    final lastChar = existing[existing.length - 1];
    final firstChar = filtered[0];
    final lastIsPunct = lastChar == '.' ||
        lastChar == ',' ||
        lastChar == '!' ||
        lastChar == '?' ||
        lastChar == ';' ||
        lastChar == ':';
    final firstIsLetter = RegExp(r'[A-Za-z]').hasMatch(firstChar);
    if (lastIsPunct && firstIsLetter) {
      sep = ' ';
    }

    final combined = '$existing$sep$filtered';
    return combined.replaceAll(RegExp(r' {2,}'), ' ');
  }

  void _appendHoldSttPcm(Uint8List pcm) {
    if (pcm.isEmpty) return;
    if (_holdSttPcmBuffer.length + pcm.length <= _maxHoldSttPcmBytes) {
      _holdSttPcmBuffer.add(pcm);
    }
  }

  void _clearHoldSttPcm() {
    _holdSttPcmBuffer.clear();
  }

  bool get _prefersGroqWhisperHoldPath {
    if (_configuredRoutingMode == 'single' &&
        (_configuredPreferredProvider == 'groq' ||
            _configuredPreferredProvider == 'openrouter')) {
      return true;
    }
    return false;
  }

  /// Posts captured 16kHz mono PCM16 audio to `POST /api/v1/nara/stt` (Groq Whisper
  /// `whisper-large-v3-turbo`) for fast, accurate Indonesian/English dictation.
  Future<({bool ok, String text, bool rejectedNonLatin, String? provider, String? model})?>
      transcribeWithGroqWhisper(Uint8List pcmBytes) async {
    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;
    if (baseUrl == null ||
        creds == null ||
        !connectionManager.status.isOnline ||
        pcmBytes.length < 3200) {
      return null;
    }

    Map<String, dynamic>? json;
    final pathWithLocale =
        '/api/v1/nara/stt?locale=${Uri.encodeQueryComponent(_localeId)}';
    try {
      json = await connectionManager.apiClient.signedPostBytes(
        baseUrl: baseUrl,
        pathAndQuery: pathWithLocale,
        creds: creds,
        bytes: pcmBytes,
        contentType: 'audio/pcm',
        timeout: const Duration(seconds: 15),
      );
    } catch (_) {
      try {
        json = await connectionManager.apiClient.signedPost(
          baseUrl: baseUrl,
          pathAndQuery: '/api/v1/nara/stt',
          creds: creds,
          payload: {
            'audioBase64': base64Encode(pcmBytes),
            'locale': _localeId,
          },
          timeout: const Duration(seconds: 15),
        );
      } catch (_) {
        return null;
      }
    }

    final rejected = json['rejectedNonLatin'] == true;
    final rawText = (json['text'] ?? '').toString();
    final cleanText = sanitizeVisibleText(rawText).trim();
    final ok = json['ok'] == true && !rejected && cleanText.isNotEmpty;
    return (
      ok: ok,
      text: cleanText,
      rejectedNonLatin: rejected,
      provider: json['provider']?.toString(),
      model: json['model']?.toString(),
    );
  }

  void _startRecordingTelemetry() {
    _recordingTicker?.cancel();
    _recordingSeconds = 0;
    _waveformBars
      ..clear()
      ..addAll(List<double>.filled(18, 0.16));
    _recordingTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!_isHoldRecording && _visualState != JarvisVisualState.listening) {
        _recordingTicker?.cancel();
        return;
      }
      _recordingSeconds++;
      if (_recordingSeconds == 25) {
        HapticFeedback.lightImpact();
      }
      if (_recordingSeconds >= 30) {
        if (_isHoldRecording) {
          // Gentle auto-finish at 30s safety cap
          finishHoldToTalk(forceImmediate: true);
          return;
        }
        if (_isHandsFreeActiveTurn) {
          unawaited(_finishHandsFreeTurn());
          return;
        }
      }
      notifyListeners();
    });
  }

  void _stopRecordingTelemetry() {
    _recordingTicker?.cancel();
    _recordingTicker = null;
    _recordingSeconds = 0;
  }

  void _pushWaveformSample(double level) {
    if (_waveformBars.length >= 18) {
      _waveformBars.removeAt(0);
    }
    _waveformBars.add(level.clamp(0.12, 1.0));
  }

  /// Slide-up gesture: locks Hold-to-Talk recording hands-free until user taps Send or Cancel.
  void lockHoldToTalk() {
    if (!_isHoldRecording || _isHoldLocked) return;
    _isHoldLocked = true;
    HapticFeedback.heavyImpact();
    _responseText = isEnglish
        ? 'Locked · tap send when done'
        : 'Terkunci · tap kirim jika selesai';
    notifyListeners();
  }

  /// Slide-down / Trash Bin gesture: cleanly discards the CURRENT voice recording without
  /// sending any turn, while preserving any previously locked Nara replies in chat history.
  Future<void> cancelHoldToTalk() async {
    _holdReleaseTailTimer?.cancel();
    _holdReleaseTailTimer = null;
    _stopRecordingTelemetry();
    _isHoldRecording = false;
    _isHoldLocked = false;
    _holdEndPending = false;
    // Discard ONLY the aborted user recording buffer; lock any prior assistant output first.
    _liveInputBuffer = '';
    _liveTranscript = '';
    _liveCommittedUserMessageId = null;
    _pendingLiveToolSummary = null;
    _holdUsesGroqStt = false;
    _clearHoldSttPcm();
    _livePreConnectPcmQueue.clear();
    _livePreConnectBufferedBytes = 0;
    HapticFeedback.mediumImpact();
    await NativeMediaBridge.stopPhoneMicCapture();
    // Close active live session cleanly so zero partial audio leaks as a turn
    await _stopLiveSession();
    try {
      await _stt.cancel();
    } catch (_) {}
    _collapseToIdle();
  }

  void _upsertLiveUserMessage(String raw) {
    final clean = sanitizeVisibleText(raw).trim();
    if (clean.isEmpty) return;
    if (_liveCommittedUserMessageId != null) {
      final idx = _messages.lastIndexWhere((m) => m.id == _liveCommittedUserMessageId);
      if (idx >= 0) {
        _messages[idx] = _messages[idx].copyWith(text: clean);
        return;
      }
    }
    final appended = _appendMessage(NaraMessageRole.user, clean);
    if (appended != null) {
      _liveCommittedUserMessageId = appended.id;
    }
  }

  void _commitLiveInputIfNeeded() {
    final clean = _liveInputBuffer.trim();
    if (clean.isEmpty) return;
    _upsertLiveUserMessage(clean);
  }

  /// Bug #6: Permanently locks/commits any in-progress spoken or displayed Nara live reply
  /// into chat history so holding the Orb again ONLY stops audio playback and NEVER overwrites
  /// or wipes the previous assistant bubble.
  void _commitLiveOutputIfNeeded() {
    final clean = sanitizeVisibleText(_liveOutputBuffer).trim();
    if (clean.isEmpty) {
      _liveOutputBuffer = '';
      return;
    }
    final last = _messages.isNotEmpty ? _messages.last : null;
    final alreadyCommitted = last != null &&
        last.role == NaraMessageRole.assistant &&
        last.text == clean &&
        DateTime.now().difference(last.timestamp).inSeconds < 12;
    if (!alreadyCommitted) {
      final prov = _liveTurnProvider ?? _activeProvider ?? 'gemini_live';
      final model = _liveTurnModel ?? _activeModel;
      _appendMessage(
        NaraMessageRole.assistant,
        clean,
        provider: prov,
        model: model,
      );
    }
    _liveOutputBuffer = '';
  }

  void _enqueuePreConnectPcm(Uint8List pcm) {
    if (pcm.isEmpty) return;
    _livePreConnectPcmQueue.add(pcm);
    _livePreConnectBufferedBytes += pcm.length;
    while (_livePreConnectBufferedBytes > _maxPreConnectPcmBytes &&
        _livePreConnectPcmQueue.isNotEmpty) {
      final removed = _livePreConnectPcmQueue.removeAt(0);
      _livePreConnectBufferedBytes -= removed.length;
    }
  }

  void _flushPreConnectPcm(WebSocket socket) {
    if (_livePreConnectPcmQueue.isEmpty || socket.readyState != WebSocket.open) return;
    for (final chunk in _livePreConnectPcmQueue) {
      try {
        socket.add(chunk);
        _liveSentPcmBytes += chunk.length;
      } catch (_) {}
    }
    _livePreConnectPcmQueue.clear();
    _livePreConnectBufferedBytes = 0;
  }

  void _sendLiveSilencePadAndActivityEnd(WebSocket socket) {
    if (socket.readyState != WebSocket.open) return;
    try {
      // Append ~480ms of zero-PCM16 silence padding right before activity_end
      // so Gemini Live VAD / endpointing NEVER cuts off the final word.
      socket.add(Uint8List(_silencePadBytes480ms));
    } catch (_) {}
    try {
      socket.add(jsonEncode({'type': _liveManualVad ? 'activity_end' : 'audio_stream_end'}));
    } catch (_) {}
  }

  void nudgeLiveTurnEnd() {
    final s = _liveSocket;
    if (_liveActive && s != null && s.readyState == WebSocket.open) {
      HapticFeedback.selectionClick();
      NativeMediaBridge.stopPhoneMicCapture();
      _sendLiveSilencePadAndActivityEnd(s);
      _commitLiveInputIfNeeded();
      _liveTranscript = '';
      _visualState = JarvisVisualState.thinking;
      _responseText = isEnglish ? 'Thinking...' : 'Memproses...';
      _soundLevel = 0.0;
      _syncMusicDuck();
      notifyListeners();
    }
  }

  /// Hold-to-Talk (WhatsApp voice-note style):
  /// - Instant 0ms visual feedback + immediate AudioRecord capture into pre-connect buffer
  /// - Parallel fast handshake to `/ws/nara-live?manualVad=true` (reuses open session if available)
  /// - Bug #6: If Nara is currently speaking or displaying an uncommitted live bubble, permanently
  ///   locks/commits that assistant bubble in history and ONLY stops audio playback.
  Future<void> startHoldToTalk({bool skipHaptic = false}) async {
    if (!_enabled || _isHoldRecording) return;
    _stopWakeWordListening();
    _autoCollapseTimer?.cancel();
    _confirmTimer?.cancel();
    _followUpSilenceTimer?.cancel();
    _followUpStartTimer?.cancel();
    _pendingConfirmIntent = null;
    _isHandlingCommand = false;
    _finalHandledForCurrentSession = false;
    _expectFollowUpAfterSpeech = false;
    _speechRequestId++;

    // Bug #6: Lock/commit any existing live user/assistant bubbles BEFORE starting the new hold turn!
    _commitLiveInputIfNeeded();
    _commitLiveOutputIfNeeded();

    if (!skipHaptic) HapticFeedback.mediumImpact();

    // Fast path: reuse existing open manualVad session for 0ms turn start!
    final existing = _liveSocket;
    if (_liveActive &&
        _liveManualVad &&
        !_prefersGroqWhisperHoldPath &&
        existing != null &&
        existing.readyState == WebSocket.open) {
      await NativeMediaBridge.flushNaraAudioPlayback();
      if (!_muteNaraVoice && !_naraTrackStarted) {
        _naraTrackStarted = await NativeMediaBridge.startNaraAudioPlayback(
          sampleRate: 24000,
          channels: 1,
        );
      }
      await _stopAllSpeech();
      _liveAudioPlaying = false;
      _liveInputBuffer = '';
      _liveOutputBuffer = '';
      _pendingLiveToolSummary = null;
      _liveCommittedUserMessageId = null;
      _liveTurnProvider = _activeProvider ?? 'gemini_live';
      _liveTurnModel = _activeModel;
      _liveSentPcmBytes = 0;
      _holdUsesGroqStt = false;
      _clearHoldSttPcm();
      _livePreConnectPcmQueue.clear();
      _livePreConnectBufferedBytes = 0;
      _isHoldRecording = true;
      _isHoldLocked = false;
      _holdEndPending = false;
      _holdReleaseTailTimer?.cancel();
      _startRecordingTelemetry();
      _visualState = JarvisVisualState.listening;
      _liveTranscript = '';
      _responseText = isEnglish ? 'Hold & speak...' : 'Tahan & bicara...';
      _soundLevel = 0.28;
      _syncMusicDuck();
      notifyListeners();

      final holdPreRoll = await NativeMediaBridge.getPhoneMicPreRoll();
      try {
        existing.add(jsonEncode({'type': 'activity_start', 'locale': _localeId}));
        if (holdPreRoll.isNotEmpty) {
          existing.add(holdPreRoll);
          _liveSentPcmBytes += holdPreRoll.length;
          _appendHoldSttPcm(holdPreRoll);
        }
      } catch (_) {}

      final micOk = await NativeMediaBridge.startPhoneMicCapture();
      if (!micOk) {
        _isHoldRecording = false;
        _syncMusicDuck();
        _showResult(
          JarvisVisualState.warning,
          isEnglish
              ? 'Microphone permission required. Allow mic then try again.'
              : 'Izin mikrofon diperlukan. Izinkan mic lalu coba lagi.',
          speak: false,
          recordInHistory: false,
          gen: _sessionGen,
        );
      }
      return;
    }

    // Fresh Hold-to-Talk session: show listening UI INSTANTLY (0ms delay!)
    await _stopLiveSession();
    final gen = ++_sessionGen;
    _isHoldRecording = true;
    _isHoldLocked = false;
    _holdEndPending = false;
    _holdUsesGroqStt = false;
    _clearHoldSttPcm();
    _holdReleaseTailTimer?.cancel();
    _startRecordingTelemetry();
    _liveInputBuffer = '';
    _liveOutputBuffer = '';
    _pendingLiveToolSummary = null;
    _liveCommittedUserMessageId = null;
    _liveSentPcmBytes = 0;
    _livePreConnectPcmQueue.clear();
    _livePreConnectBufferedBytes = 0;
    _visualState = JarvisVisualState.listening;
    _liveTranscript = '';
    _responseText = isEnglish ? 'Hold & speak...' : 'Tahan & bicara...';
    _soundLevel = 0.28;
    _syncMusicDuck();
    notifyListeners();

    await _stopAllSpeech();
    try {
      await _stt.cancel();
    } catch (_) {}
    if (gen != _sessionGen) return;

    if (connectionManager.status.isOnline && !_pausedByExternalMic) {
      // Wire mic callbacks and begin AudioRecord BEFORE/DURING WS handshake so zero first words are lost,
      // while simultaneously buffering PCM16 for Groq Whisper STT fallback/hybrid dictation!
      NativeMediaBridge.setMicCallbacks(
        onPcmChunk: (pcm) {
          if (pcm.isEmpty || gen != _sessionGen || (!_isHoldRecording && _holdReleaseTailTimer == null)) return;
          _appendHoldSttPcm(pcm);
          if (_holdUsesGroqStt) return;
          final s = _liveSocket;
          if (_liveActive && s != null && s.readyState == WebSocket.open) {
            try {
              s.add(pcm);
              _liveSentPcmBytes += pcm.length;
            } catch (_) {}
          } else {
            _enqueuePreConnectPcm(pcm);
          }
        },
        onLevel: (lvl) {
          if (gen == _sessionGen && _isHoldRecording) {
            final visualLvl = (lvl * 4.5).clamp(0.0, 1.0);
            final mapped = (0.14 + visualLvl * 0.86).clamp(0.12, 1.0);
            _pushWaveformSample(mapped);
            if ((mapped - _soundLevel).abs() > 0.015) {
              _soundLevel = mapped;
              notifyListeners();
            }
          }
        },
      );

      final micOk = await NativeMediaBridge.startPhoneMicCapture();
      if (gen != _sessionGen) {
        await NativeMediaBridge.stopPhoneMicCapture();
        return;
      }
      if (!micOk) {
        _isHoldRecording = false;
        _holdEndPending = false;
        _clearHoldSttPcm();
        _syncMusicDuck();
        _showResult(
          JarvisVisualState.warning,
          isEnglish
              ? 'Microphone permission required. Allow mic then hold Nara again.'
              : 'Izin mikrofon diperlukan. Izinkan mic lalu tahan Nara lagi.',
          speak: false,
          recordInHistory: false,
          gen: gen,
        );
        return;
      }

      // If routing prefers Groq/OpenRouter (non-Gemini-Live), record PCM16 directly for Groq Whisper STT
      if (_prefersGroqWhisperHoldPath) {
        _holdUsesGroqStt = true;
        if (_holdEndPending && !_isHoldRecording) {
          _holdEndPending = false;
          await _finalizeGroqWhisperHoldTurn(gen);
        }
        return;
      }

      final liveRes = await _tryStartGeminiLiveSession(
        gen,
        manualVad: true,
        micAlreadyStarted: true,
      );
      if (liveRes.started || gen != _sessionGen) return;

      // Gemini Live unavailable: seamlessly switch this active hold to Groq Whisper STT
      // WITHOUT stopping AudioRecord or losing a single spoken word!
      _livePreConnectPcmQueue.clear();
      _livePreConnectBufferedBytes = 0;
      _holdUsesGroqStt = true;

      if (!_isHoldRecording) {
        if (_holdSttPcmBuffer.length >= 3200) {
          await _finalizeGroqWhisperHoldTurn(gen);
        } else {
          await NativeMediaBridge.stopPhoneMicCapture();
          NativeMediaBridge.setMicCallbacks(onPcmChunk: null, onLevel: null);
          _clearHoldSttPcm();
          _showResult(
            JarvisVisualState.warning,
            liveRes.error ??
                (isEnglish ? 'Nara connection failed.' : 'Koneksi Nara gagal.'),
            speak: false,
            recordInHistory: false,
            gen: gen,
          );
        }
        return;
      }
      // User is still holding -> keep recording PCM16 cleanly until release -> POST /api/v1/nara/stt
      return;
    }

    // Offline or Phone-as-Mic active -> Android STT fallback
    await _startAndroidSttListening(gen, isFollowUp: false);
  }

  Future<void> _finalizeGroqWhisperHoldTurn(int gen) async {
    await NativeMediaBridge.stopPhoneMicCapture();
    NativeMediaBridge.setMicCallbacks(onPcmChunk: null, onLevel: null);
    _syncMusicDuck();
    if (gen != _sessionGen) return;

    final pcmBytes = _holdSttPcmBuffer.takeBytes();
    _holdUsesGroqStt = false;
    if (pcmBytes.length < 3200) {
      _visualState = JarvisVisualState.ready;
      _responseText = isEnglish ? 'Hold longer to speak' : 'Tahan lebih lama untuk bicara';
      _soundLevel = 0.0;
      notifyListeners();
      _autoCollapseTimer?.cancel();
      _autoCollapseTimer = Timer(const Duration(seconds: 4), () {
        if (_visualState == JarvisVisualState.ready && !_isHoldRecording) {
          cancel();
        }
      });
      return;
    }

    _visualState = JarvisVisualState.thinking;
    _responseText = isEnglish ? 'Transcribing...' : 'Mentranskrip...';
    _soundLevel = 0.0;
    notifyListeners();

    final sttRes = await transcribeWithGroqWhisper(pcmBytes);
    if (gen != _sessionGen) return;
    if (sttRes == null || !sttRes.ok || sttRes.text.isEmpty) {
      _showResult(
        JarvisVisualState.warning,
        sttRes?.rejectedNonLatin == true
            ? (isEnglish ? 'Speech not clear. Try again.' : 'Suara kurang jelas. Coba lagi.')
            : (isEnglish ? 'No speech detected.' : 'Tidak ada suara terdeteksi.'),
        speak: false,
        recordInHistory: false,
        gen: gen,
      );
      return;
    }

    await _handleFinalTranscript(sttRes.text, gen, speakReply: true);
  }

  /// Releases Hold-to-Talk with ~480ms tail audio + zero-PCM silence padding so final
  /// syllables/words are NEVER cut off, then sends 1 complete turn (Gemini Live or Groq Whisper STT).
  Future<void> finishHoldToTalk({bool forceImmediate = false}) async {
    if (!_isHoldRecording) return;
    final gen = _sessionGen;
    _isHoldRecording = false;
    _isHoldLocked = false;
    _stopRecordingTelemetry();
    HapticFeedback.selectionClick();

    // Commit any live user transcript onto the right-aligned user bubble right away,
    // and clear _liveTranscript so the left thinking pill NEVER echoes user text (Bug #5).
    _commitLiveInputIfNeeded();
    _liveTranscript = '';
    _visualState = JarvisVisualState.thinking;
    _responseText = isEnglish ? 'Thinking...' : 'Memproses...';
    _soundLevel = 0.0;
    notifyListeners();

    Future<void> finalizeSend() async {
      _holdReleaseTailTimer = null;
      if (gen != _sessionGen) return;

      if (_holdUsesGroqStt) {
        await _finalizeGroqWhisperHoldTurn(gen);
        return;
      }

      await NativeMediaBridge.stopPhoneMicCapture();
      _syncMusicDuck();
      if (gen != _sessionGen) return;

      final s = _liveSocket;
      if (_liveActive && s != null && s.readyState == WebSocket.open) {
        _flushPreConnectPcm(s);
        if (_liveSentPcmBytes < 3200) {
          _clearHoldSttPcm();
          _visualState = JarvisVisualState.ready;
          _responseText = isEnglish ? 'Hold longer to speak' : 'Tahan lebih lama untuk bicara';
          _soundLevel = 0.0;
          notifyListeners();
          _autoCollapseTimer?.cancel();
          _autoCollapseTimer = Timer(const Duration(seconds: 4), () {
            if (_visualState == JarvisVisualState.ready && !_isHoldRecording) {
              cancel();
            }
          });
          return;
        }
        _sendLiveSilencePadAndActivityEnd(s);
        _clearHoldSttPcm();
        _visualState = JarvisVisualState.thinking;
        _responseText = isEnglish ? 'Thinking...' : 'Memproses...';
        _soundLevel = 0.0;
        notifyListeners();
        return;
      }

      if (_liveConnecting) {
        _holdEndPending = true;
        return;
      }

      // If we captured raw PCM16 while online, use Groq Whisper STT before Android STT
      if (_holdSttPcmBuffer.length >= 3200 && connectionManager.status.isOnline) {
        await _finalizeGroqWhisperHoldTurn(gen);
        return;
      }

      // Android STT fallback path
      await stopListeningNow();
    }

    _holdReleaseTailTimer?.cancel();
    if (forceImmediate) {
      await finalizeSend();
    } else {
      // Keep mic recording ~480ms tail after release so final words never clip!
      _holdReleaseTailTimer = Timer(_holdTailPaddingDuration, () {
        unawaited(finalizeSend());
      });
    }
  }

  Future<({bool started, String? error, bool micPermissionNeeded})> _tryStartGeminiLiveSession(
    int gen, {
    bool manualVad = false,
    bool micAlreadyStarted = false,
  }) async {
    if (!connectionManager.status.isOnline || _pausedByExternalMic) {
      return (started: false, error: null, micPermissionNeeded: false);
    }
    final baseUrl = connectionManager.status.activeBaseUrl;
    final creds = connectionManager.credentials;
    if (baseUrl == null || creds == null) {
      return (started: false, error: null, micPermissionNeeded: false);
    }

    if (!micAlreadyStarted) {
      await _stopLiveSession();
    }
    if (gen != _sessionGen) {
      return (started: false, error: null, micPermissionNeeded: false);
    }

    _liveConnecting = true;
    final readyCompleter = Completer<({bool started, String? error, bool micPermissionNeeded})>();
    try {
      final path =
          '/ws/nara-live?locale=${Uri.encodeQueryComponent(_localeId)}&manualVad=${manualVad ? "true" : "false"}';
      final wsUri = Uri.parse(baseUrl.replaceFirst('http://', 'ws://') + path);
      final headers = HmacSigner.buildAuthHeaders(
        clientId: creds.clientId,
        clientSecretBase64: creds.clientSecretBase64,
        method: 'GET',
        pathAndQuery: path,
      );

      final socket = await WebSocket.connect(wsUri.toString(), headers: headers)
          .timeout(const Duration(seconds: 4));
      if (gen != _sessionGen) {
        _liveConnecting = false;
        try {
          await socket.close();
        } catch (_) {}
        return (started: false, error: null, micPermissionNeeded: false);
      }

      socket.pingInterval = const Duration(seconds: 20);
      _liveSocket = socket;
      _liveManualVad = manualVad;
      _liveInputBuffer = '';
      _liveOutputBuffer = '';
      _liveCommittedUserMessageId = null;
      _liveSentPcmBytes = 0;
      _liveZeroByteWatchdog?.cancel();

      if (!micAlreadyStarted) {
        try {
          await _stt.cancel();
        } catch (_) {}
      }

      _liveWsSub = socket.listen(
        (event) async {
          if (gen != _sessionGen) return;
          if (event is List<int>) {
            // While user is actively holding to speak a new turn, ignore stale residual audio
            // from any previous interrupted turn so audio never glitches over the user's mic.
            if (_isHoldRecording) return;
            final bytes = event is Uint8List ? event : Uint8List.fromList(event);
            _commitLiveInputIfNeeded();
            if (_muteNaraVoice) {
              // Mute Suara Nara active: skip PCM playback & never duck laptop speaker audio
              return;
            }
            if (!_naraTrackStarted) {
              _naraTrackStarted = await NativeMediaBridge.startNaraAudioPlayback(
                sampleRate: 24000,
                channels: 1,
              );
            }
            if (!_liveAudioPlaying) {
              _liveAudioPlaying = true;
              _visualState = JarvisVisualState.speaking;
              _syncMusicDuck();
              notifyListeners();
            }
            await NativeMediaBridge.enqueueNaraAudioPcm(bytes);
            return;
          }
          if (event is String) {
            try {
              final map = jsonDecode(event);
              if (map is! Map<String, dynamic>) return;
              final type = (map['type'] ?? '').toString();

              // Extract live provider/model metadata whenever present on any WS event
              final evtProv = map['provider']?.toString().trim();
              final evtModel = map['model']?.toString().trim();
              if ((evtProv != null && evtProv.isNotEmpty) || (evtModel != null && evtModel.isNotEmpty)) {
                final parsedMeta = parseProviderAndModel(evtProv, evtModel);
                if (parsedMeta.provider != null) _liveTurnProvider = parsedMeta.provider;
                if (parsedMeta.model != null) _liveTurnModel = parsedMeta.model;
                _updateActiveProvider(parsedMeta.provider, parsedMeta.model);
              }

              if (type == 'live_ready') {
                _liveManualVad = map['manualVad'] == true;
                final readyMeta = parseProviderAndModel(
                  (evtProv != null && evtProv.isNotEmpty) ? evtProv : 'gemini_live',
                  evtModel,
                );
                _liveTurnProvider = readyMeta.provider ?? 'gemini_live';
                _liveTurnModel = readyMeta.model;
                _updateActiveProvider(_liveTurnProvider, _liveTurnModel);

                // Strictly isolated 24kHz MONO PCM16 player for Nara (ZERO conflict with 48kHz stereo laptop audio!)
                if (!_muteNaraVoice) {
                  _naraTrackStarted = await NativeMediaBridge.startNaraAudioPlayback(
                    sampleRate: 24000,
                    channels: 1,
                  );
                }

                if (!micAlreadyStarted) {
                  NativeMediaBridge.setMicCallbacks(
                    onPcmChunk: (pcm) {
                      if (pcm.isEmpty) return;
                      final s = _liveSocket;
                      if (_liveActive && s != null && s.readyState == WebSocket.open) {
                        try {
                          s.add(pcm);
                          _liveSentPcmBytes += pcm.length;
                        } catch (_) {}
                      }
                    },
                    onLevel: (lvl) {
                      if (gen == _sessionGen && _liveActive && _visualState == JarvisVisualState.listening) {
                        final visualLvl = (lvl * 4.5).clamp(0.0, 1.0);
                        final mapped = (0.14 + visualLvl * 0.86).clamp(0.12, 1.0);
                        if ((mapped - _soundLevel).abs() > 0.02) {
                          _soundLevel = mapped;
                          notifyListeners();
                        }
                      }
                    },
                  );
                }

                _liveActive = true;
                _liveConnecting = false;

                if (!micAlreadyStarted) {
                  final micOk = await NativeMediaBridge.startPhoneMicCapture();
                  if (!micOk) {
                    _liveActive = false;
                    if (!readyCompleter.isCompleted) {
                      readyCompleter.complete((
                        started: false,
                        error: isEnglish
                            ? 'Microphone permission required. Allow mic then try Nara again.'
                            : 'Izin mikrofon diperlukan. Izinkan mic lalu coba Nara lagi.',
                        micPermissionNeeded: true,
                      ));
                    }
                    await _stopLiveSession();
                    return;
                  }
                }

                // Signal manual turn start & flush full pre-roll + handshake PCM buffer
                if (_liveManualVad && socket.readyState == WebSocket.open) {
                  try {
                    socket.add(jsonEncode({'type': 'activity_start', 'locale': _localeId}));
                  } catch (_) {}
                }
                final extraPreRoll = await NativeMediaBridge.getPhoneMicPreRoll();
                if (extraPreRoll.isNotEmpty && socket.readyState == WebSocket.open) {
                  try {
                    socket.add(extraPreRoll);
                    _liveSentPcmBytes += extraPreRoll.length;
                    _appendHoldSttPcm(extraPreRoll);
                  } catch (_) {}
                }
                _flushPreConnectPcm(socket);

                if (_holdEndPending || _handsFreeTurnEndPending) {
                  final wasHandsFree = _handsFreeTurnEndPending && !_holdEndPending;
                  _holdEndPending = false;
                  _handsFreeTurnEndPending = false;
                  if (!wasHandsFree) {
                    await NativeMediaBridge.stopPhoneMicCapture();
                  }
                  if (_liveSentPcmBytes < 3200) {
                    _clearHoldSttPcm();
                    if (wasHandsFree) {
                      _collapseToIdle();
                    } else {
                      _visualState = JarvisVisualState.ready;
                      _responseText = isEnglish ? 'Hold longer to speak' : 'Tahan lebih lama untuk bicara';
                      _soundLevel = 0.0;
                      notifyListeners();
                      _autoCollapseTimer?.cancel();
                      _autoCollapseTimer = Timer(const Duration(seconds: 4), () {
                        if (_visualState == JarvisVisualState.ready && !_isHoldRecording) {
                          cancel();
                        }
                      });
                    }
                  } else {
                    _sendLiveSilencePadAndActivityEnd(socket);
                    _clearHoldSttPcm();
                    _commitLiveInputIfNeeded();
                    _liveTranscript = '';
                    _visualState = JarvisVisualState.thinking;
                    _responseText = isEnglish ? 'Thinking...' : 'Memproses...';
                    _soundLevel = 0.0;
                    notifyListeners();
                  }
                } else {
                  _visualState = JarvisVisualState.listening;
                  _responseText = _isHandsFreeActiveTurn
                      ? (isEnglish ? 'Listening (Hands-Free)...' : 'Mendengarkan (Hands-Free)...')
                      : (_isHoldRecording
                          ? (isEnglish ? 'Hold & speak...' : 'Tahan & bicara...')
                          : (isEnglish ? 'Nara · Speak now' : 'Nara · Silakan bicara'));
                  _soundLevel = 0.28;
                  notifyListeners();

                  // 2.2s zero-byte watchdog: detect silent mic capture failures immediately
                  _liveZeroByteWatchdog?.cancel();
                  _liveZeroByteWatchdog = Timer(const Duration(milliseconds: 2200), () async {
                    if (gen == _sessionGen &&
                        _liveActive &&
                        _visualState == JarvisVisualState.listening &&
                        _liveSentPcmBytes == 0) {
                      await _stopLiveSession();
                      if (gen == _sessionGen) {
                        _showResult(
                          JarvisVisualState.warning,
                          isEnglish
                              ? 'Mic sent 0 bytes. Check mic permission or other apps using mic.'
                              : 'Mic HP mengirim 0 byte. Cek izin mic atau app lain yang memakai mic.',
                          speak: false,
                          recordInHistory: false,
                          gen: gen,
                        );
                      }
                    }
                  });
                }

                if (!readyCompleter.isCompleted) {
                  readyCompleter.complete((started: true, error: null, micPermissionNeeded: false));
                }
              } else if (type == 'provider_changed' || type == 'provider_info') {
                notifyListeners();
              } else if (type == 'interrupted') {
                _liveAudioPlaying = false;
                // Bug #6: Lock any spoken output so far permanently in history before stopping audio.
                _commitLiveInputIfNeeded();
                _commitLiveOutputIfNeeded();
                await NativeMediaBridge.flushNaraAudioPlayback();
                if (_isHoldRecording || !_liveManualVad) {
                  _visualState = JarvisVisualState.listening;
                }
                _syncMusicDuck();
                notifyListeners();
              } else if (type == 'input_transcript') {
                final txt = (map['text'] ?? '').toString();
                if (txt.isNotEmpty) {
                  final nextInput = mergeTranscriptChunk(_liveInputBuffer, txt);
                  if (nextInput != _liveInputBuffer) {
                    _liveInputBuffer = nextInput;
                    if (_visualState == JarvisVisualState.listening) {
                      _liveTranscript = _liveInputBuffer;
                    } else {
                      // Bug #5: After release (thinking/speaking), commit/update strictly on the
                      // right-aligned user bubble — NEVER leak user text into the left thinking pill!
                      _upsertLiveUserMessage(_liveInputBuffer);
                      _liveTranscript = '';
                    }
                    notifyListeners();
                  }
                }
              } else if (type == 'output_transcript') {
                if (_isHoldRecording) return;
                final txt = (map['text'] ?? '').toString();
                if (txt.isNotEmpty) {
                  _commitLiveInputIfNeeded();
                  _liveTranscript = '';
                  final nextOut = mergeTranscriptChunk(_liveOutputBuffer, txt);
                  if (nextOut != _liveOutputBuffer) {
                    _liveOutputBuffer = nextOut;
                    final visibleOut = sanitizeVisibleText(_liveOutputBuffer);
                    if (visibleOut.isNotEmpty) {
                      _responseText = visibleOut;
                      if (_visualState == JarvisVisualState.thinking) {
                        _visualState = JarvisVisualState.speaking;
                      }
                      notifyListeners();
                    }
                  }
                }
              } else if (type == 'set_audio_output' || type == 'audio_output_changed') {
                final mode = (map['mode'] ?? map['output'] ?? map['target'] ?? '').toString().trim();
                if (mode.isNotEmpty) _handleClientAudioOutput(mode);
              } else if (type == 'toggle_phone_mic' || type == 'phone_mic_changed') {
                final act = map['action'] ?? map['state'] ?? map['enabled'] ?? map['target'] ?? 'toggle';
                _handleClientPhoneMic(act);
              } else if (type == 'set_phone_mic_loopback' || type == 'phone_mic_loopback_changed') {
                final val = map['enabled'] ?? map['state'] ?? map['target'] ?? false;
                _handleClientPhoneMicLoopback(val);
              } else if (type == 'provider_changed') {
                final prov = map['provider']?.toString().trim();
                final mod = map['model']?.toString().trim();
                if ((prov != null && prov.isNotEmpty) || (mod != null && mod.isNotEmpty)) {
                  _liveTurnProvider = prov ?? _liveTurnProvider;
                  _liveTurnModel = mod;
                  _updateActiveProvider(prov, mod, notify: true);
                }
              } else if (type == 'wa_confirm_send') {
                final rawPending = map['pendingAction'];
                if (rawPending is Map) {
                  final action = WaPendingSendAction.fromJson(Map<String, dynamic>.from(rawPending));
                  if (action.jid.isNotEmpty && action.text.isNotEmpty) {
                    setPendingWaSend(
                      action,
                      prompt: map['prompt']?.toString(),
                    );
                  }
                }
              } else if (type == 'client_action' || type == 'deck_action') {
                final act = (map['action'] ?? map['tool'] ?? '').toString().trim().toLowerCase();
                if (act == 'set_audio_output') {
                  final mode = (map['mode'] ?? map['output'] ?? map['target'] ?? '').toString().trim();
                  if (mode.isNotEmpty) _handleClientAudioOutput(mode);
                } else if (act == 'toggle_phone_mic') {
                  final val = map['state'] ?? map['enabled'] ?? map['target'] ?? 'toggle';
                  _handleClientPhoneMic(val);
                } else if (act == 'set_phone_mic_loopback') {
                  final val = map['enabled'] ?? map['state'] ?? map['target'] ?? false;
                  _handleClientPhoneMicLoopback(val);
                }
              } else if (type == 'live_activity') {
                final activeNow = map['active'] == true;
                final id = (map['id'] ?? 'activity').toString().trim();
                if (activeNow) {
                  final label = (map['label'] ?? (isEnglish ? 'Running...' : 'Berjalan...'))
                      .toString()
                      .trim();
                  final canStop = map['canStop'] != false;
                  _activeLiveActivity = (
                    id: id.isEmpty ? 'activity' : id,
                    label: label.isEmpty ? (isEnglish ? 'Running...' : 'Berjalan...') : label,
                    canStop: canStop,
                  );
                } else {
                  if (id.isEmpty || _activeLiveActivity?.id == id) {
                    _activeLiveActivity = null;
                    // Task finished: if Nara was waiting in ready state, arm gentle collapse now.
                    if (_visualState == JarvisVisualState.ready &&
                        !_isHoldRecording &&
                        !_isHandsFreeActiveTurn &&
                        !_liveAudioPlaying &&
                        !_isHandlingCommand) {
                      final keepHandsFree =
                          _inputMode == NaraInputMode.handsFree && !_handsFreeQuickMuted;
                      _autoCollapseTimer?.cancel();
                      _autoCollapseTimer = Timer(
                        Duration(milliseconds: keepHandsFree ? 1800 : 4200),
                        () {
                          if (!_isHoldRecording &&
                              !_isHandsFreeActiveTurn &&
                              !_liveAudioPlaying &&
                              _activeLiveActivity == null &&
                              !_isHandlingCommand &&
                              _visualState == JarvisVisualState.ready) {
                            if (keepHandsFree) {
                              _collapseToIdle();
                            } else {
                              cancel();
                            }
                          }
                        },
                      );
                    }
                  }
                }
                notifyListeners();
              } else if (type == 'tool_executed') {
                final toolName = (map['tool'] ?? '').toString().trim().toLowerCase();
                final args = map['args'] is Map ? map['args'] as Map : null;
                final resObj = map['result'] is Map ? map['result'] as Map : null;

                // Sync client-side Deck tools seamlessly when Nara triggers them
                if (toolName == 'set_audio_output') {
                  final mode = (map['mode'] ??
                          map['output'] ??
                          map['target'] ??
                          args?['mode'] ??
                          resObj?['mode'] ??
                          '')
                      .toString()
                      .trim();
                  if (mode.isNotEmpty) _handleClientAudioOutput(mode);
                } else if (toolName == 'toggle_phone_mic') {
                  final act = map['action'] ??
                      map['state'] ??
                      map['enabled'] ??
                      args?['action'] ??
                      args?['state'] ??
                      args?['enabled'] ??
                      resObj?['action'] ??
                      resObj?['enabled'] ??
                      'toggle';
                  _handleClientPhoneMic(act);
                } else if (toolName == 'set_phone_mic_loopback') {
                  final val = map['enabled'] ??
                      map['state'] ??
                      args?['enabled'] ??
                      args?['state'] ??
                      resObj?['enabled'] ??
                      resObj?['loopbackEnabled'] ??
                      false;
                  _handleClientPhoneMicLoopback(val);
                } else if (toolName == 'switch_display' || toolName == 'switch_monitor') {
                  final rawIdx = map['displayIndex'] ??
                      map['index'] ??
                      args?['displayIndex'] ??
                      args?['index'] ??
                      resObj?['displayIndex'];
                  final idx = rawIdx is int ? rawIdx : int.tryParse('$rawIdx');
                  if (idx != null) monitorSwitchRequest.value = idx.clamp(0, 1);
                }

                // 1 Clean Bubble Policy: NEVER append a separate raw tool summary bubble here!
                // Buffer it only as fallback in case the turn completes without a natural reply.
                final silent = map['silent'] == true ||
                    map['isLiveActivity'] == true ||
                    toolName == 'auto_scroll';
                final summary = sanitizeVisibleText((map['summary'] ?? '').toString()).trim();
                _commitLiveInputIfNeeded();
                if (!silent && summary.isNotEmpty) {
                  _pendingLiveToolSummary = summary;
                  if (_liveOutputBuffer.trim().isEmpty) {
                    _responseText = summary;
                    notifyListeners();
                  }
                }
              } else if (type == 'turn_complete') {
                final hadLiveAudio = _liveAudioPlaying;
                _liveAudioPlaying = false;
                _commitLiveInputIfNeeded();
                final finalReply = sanitizeVisibleText(_liveOutputBuffer).trim();
                final fallbackSummary = _pendingLiveToolSummary?.trim();
                _pendingLiveToolSummary = null;
                if (finalReply.isNotEmpty) {
                  _commitLiveOutputIfNeeded();
                  _responseText = finalReply;
                } else if (fallbackSummary != null && fallbackSummary.isNotEmpty) {
                  _liveOutputBuffer = fallbackSummary;
                  _commitLiveOutputIfNeeded();
                  _responseText = fallbackSummary;
                }
                _liveInputBuffer = '';
                _liveCommittedUserMessageId = null;

                // Reset Hands-Free turn state cleanly so next utterance can re-arm immediately!
                _resetHandsFreeTurnFlags();

                // Strictly 1 reply per turn (anti-spam): stop mic capture (except persistent Hands-Free)
                // & move to calm ready/armed state!
                if (!_isHoldRecording) {
                  final keepHandsFree = _inputMode == NaraInputMode.handsFree && !_handsFreeQuickMuted;
                  if (!keepHandsFree) {
                    await NativeMediaBridge.stopPhoneMicCapture();
                  }
                  _visualState = JarvisVisualState.ready;
                  _soundLevel = 0.0;
                  _syncMusicDuck(delayRestore: hadLiveAudio);
                  if (_responseText.trim().isEmpty) {
                    _responseText = keepHandsFree
                        ? (isEnglish ? 'Hands-Free ready · speak anytime' : 'Hands-Free siaga · langsung bicara')
                        : (isHoldToTalk
                            ? (isEnglish ? 'Hold orb to speak again' : 'Tahan orb untuk bicara lagi')
                            : (isEnglish ? 'Tap orb to speak again' : 'Tap orb untuk bicara lagi'));
                  }
                  notifyListeners();
                  if (keepHandsFree) {
                    _reconcileHandsFreeMonitor();
                  }
                  _autoCollapseTimer?.cancel();
                  // Keep active/ready state while a background task/tool is still running!
                  if (_activeLiveActivity == null && !_isHandlingCommand) {
                    _autoCollapseTimer = Timer(
                      Duration(milliseconds: keepHandsFree ? 1800 : 5200),
                      () {
                        if (gen == _sessionGen &&
                            !_isHoldRecording &&
                            !_isHandsFreeActiveTurn &&
                            !_liveAudioPlaying &&
                            _activeLiveActivity == null &&
                            !_isHandlingCommand &&
                            _visualState == JarvisVisualState.ready) {
                          if (keepHandsFree) {
                            _collapseToIdle();
                          } else {
                            cancel();
                          }
                        }
                      },
                    );
                  }
                }
              } else if (type == 'live_error') {
                final msg = (map['message'] ?? 'Koneksi Nara terputus.').toString();
                final wasAlreadyReady = readyCompleter.isCompleted;
                if (!wasAlreadyReady) {
                  readyCompleter.complete((started: false, error: msg, micPermissionNeeded: false));
                }
                await _stopLiveSession();
                if (wasAlreadyReady && gen == _sessionGen) {
                  _showResult(JarvisVisualState.warning, msg, speak: false, recordInHistory: false, gen: gen);
                }
              } else if (type == 'live_idle_timeout') {
                await _stopLiveSession();
                if (gen == _sessionGen) _collapseToIdle();
              }
            } catch (_) {}
          }
        },
        onDone: () {
          _liveConnecting = false;
          if (!readyCompleter.isCompleted) {
            readyCompleter.complete((
              started: false,
              error: isEnglish ? 'Nara connection closed.' : 'Koneksi Nara tertutup.',
              micPermissionNeeded: false,
            ));
          }
          if (_liveActive) {
            _stopLiveSession();
            if (gen == _sessionGen && _visualState != JarvisVisualState.idle) {
              _showResult(
                JarvisVisualState.warning,
                isEnglish ? 'Nara disconnected.' : 'Koneksi Nara terputus.',
                speak: false,
                recordInHistory: false,
                gen: gen,
              );
            }
          }
        },
        onError: (err) {
          _liveConnecting = false;
          final msg = isEnglish ? 'Nara connection error.' : 'Koneksi Nara gagal.';
          if (!readyCompleter.isCompleted) {
            readyCompleter.complete((started: false, error: msg, micPermissionNeeded: false));
          }
          if (_liveActive) {
            _stopLiveSession();
            if (gen == _sessionGen) {
              _showResult(JarvisVisualState.warning, msg, speak: false, recordInHistory: false, gen: gen);
            }
          }
        },
      );

      final result = await readyCompleter.future.timeout(
        const Duration(seconds: 6),
        onTimeout: () => (
          started: false,
          error: isEnglish
              ? 'Nara timed out, switching to standard mode.'
              : 'Nara timeout, beralih ke mode standar.',
          micPermissionNeeded: false,
        ),
      );
      _liveConnecting = false;
      if (!result.started) {
        await _stopLiveSession();
      }
      return result;
    } catch (_) {
      _liveConnecting = false;
      await _stopLiveSession();
      return (
        started: false,
        error: isEnglish
            ? 'Nara unavailable, using standard mode.'
            : 'Nara tidak tersedia, memakai mode standar.',
        micPermissionNeeded: false,
      );
    }
  }

  Future<void> _stopLiveSession({bool keepHandsFreeMic = false}) async {
    // Bug #6: Lock any uncommitted spoken reply permanently into history before tearing down session.
    _commitLiveInputIfNeeded();
    _commitLiveOutputIfNeeded();

    _liveZeroByteWatchdog?.cancel();
    _liveZeroByteWatchdog = null;
    _holdReleaseTailTimer?.cancel();
    _holdReleaseTailTimer = null;
    _stopRecordingTelemetry();
    final wasActive = _liveActive || _liveConnecting || _liveSocket != null || _isHoldRecording || _isHandsFreeActiveTurn;
    _liveActive = false;
    _liveConnecting = false;
    _liveAudioPlaying = false;
    _naraTrackStarted = false;
    _isHoldRecording = false;
    _isHoldLocked = false;
    _holdEndPending = false;
    if (!keepHandsFreeMic) {
      _resetHandsFreeTurnFlags();
    } else {
      _handsFreeSilenceTimer?.cancel();
      _handsFreeSilenceTimer = null;
      _handsFreeTurnEndPending = false;
      _handsFreeUsesGroqStt = false;
    }
    _liveInputBuffer = '';
    _liveOutputBuffer = '';
    _pendingLiveToolSummary = null;
    _liveCommittedUserMessageId = null;
    _liveSentPcmBytes = 0;
    _livePreConnectPcmQueue.clear();
    _livePreConnectBufferedBytes = 0;
    _holdUsesGroqStt = false;
    _clearHoldSttPcm();

    if (wasActive) {
      _armWakeWordCooldown();
      if (!keepHandsFreeMic) {
        NativeMediaBridge.setMicCallbacks(onPcmChunk: null, onLevel: null);
        await NativeMediaBridge.stopPhoneMicCapture();
      }
      await NativeMediaBridge.stopNaraAudioPlayback();
      _syncMusicDuck();
    }

    await _liveWsSub?.cancel();
    _liveWsSub = null;
    final s = _liveSocket;
    _liveSocket = null;
    if (s != null) {
      try {
        if (s.readyState == WebSocket.open) {
          s.add(jsonEncode({'type': 'close'}));
        }
        await s.close();
      } catch (_) {}
    }
  }

  Future<void> startListening({bool isFollowUp = false, bool skipHaptic = false}) async {
    if (!_enabled) return;
    _stopWakeWordListening();
    await _stopLiveSession();
    _autoCollapseTimer?.cancel();
    _confirmTimer?.cancel();
    _followUpSilenceTimer?.cancel();
    _followUpStartTimer?.cancel();
    _pendingConfirmIntent = null;
    _isHandlingCommand = false;
    _finalHandledForCurrentSession = false;
    _isFollowUpListening = isFollowUp;
    _expectFollowUpAfterSpeech = false;
    _speechRequestId++;
    final gen = ++_sessionGen;

    if (!skipHaptic) {
      if (isFollowUp) {
        HapticFeedback.selectionClick();
      } else {
        HapticFeedback.mediumImpact();
      }
    }

    // Instant visual feedback (0ms perceived delay)
    _visualState = JarvisVisualState.listening;
    _liveTranscript = '';
    _responseText = isEnglish ? 'Nara · Listening...' : 'Nara · Mendengarkan...';
    _soundLevel = 0.24;
    _syncMusicDuck();
    notifyListeners();

    await _stopAllSpeech();
    if (gen != _sessionGen) return;

    // Prefer Gemini Live API bidirectional audio stream when PC is online (automatic fallback to STT)
    String? liveFallbackNotice;
    if (!isFollowUp && connectionManager.status.isOnline && !_pausedByExternalMic) {
      final liveRes = await _tryStartGeminiLiveSession(gen, manualVad: false);
      if (liveRes.started || gen != _sessionGen) return;
      if (liveRes.micPermissionNeeded) {
        _showResult(
          JarvisVisualState.warning,
          liveRes.error ?? 'Izin mikrofon diperlukan.',
          speak: false,
          recordInHistory: false,
          gen: gen,
        );
        return;
      }
      liveFallbackNotice = liveRes.error;
    }

    await _startAndroidSttListening(gen, isFollowUp: isFollowUp, notice: liveFallbackNotice);
  }

  Future<void> _startAndroidSttListening(
    int gen, {
    required bool isFollowUp,
    String? notice,
  }) async {
    final ready = await _ensureSttReady();
    if (gen != _sessionGen) return;
    if (!ready) {
      if (isFollowUp) {
        _collapseToIdle();
      } else {
        _showResult(
          JarvisVisualState.warning,
          notice ??
              (isEnglish
                  ? 'Speech recognition unavailable.'
                  : 'Speech-to-Text HP belum siap atau izin mikrofon ditolak.'),
          speak: false,
          recordInHistory: false,
          gen: gen,
        );
      }
      return;
    }

    try {
      await _stt.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 90));
    } catch (_) {}
    if (gen != _sessionGen) return;

    _visualState = JarvisVisualState.listening;
    _liveTranscript = '';
    _responseText = notice ?? '';
    _soundLevel = isFollowUp ? 0.22 : 0.26;
    _syncMusicDuck();
    notifyListeners();

    if (isFollowUp) {
      _followUpSilenceTimer = Timer(const Duration(seconds: 7), () {
        if (gen == _sessionGen &&
            _visualState == JarvisVisualState.listening &&
            _liveTranscript.trim().isEmpty &&
            !_isHandlingCommand) {
          try {
            _stt.cancel();
          } catch (_) {}
          _collapseToIdle();
        }
      });
    }

    try {
      await _stt.listen(
        localeId: _localeId,
        listenOptions: SpeechListenOptions(
          partialResults: true,
          cancelOnError: true,
          listenMode: ListenMode.confirmation,
        ),
        listenFor: isFollowUp ? const Duration(seconds: 15) : const Duration(seconds: 30),
        pauseFor: const Duration(seconds: 5),
        onSoundLevelChange: (level) {
          if (gen != _sessionGen || _visualState != JarvisVisualState.listening) return;
          final normalized = ((level + 2.0) / 12.0).clamp(0.10, 1.0);
          if ((normalized - _soundLevel).abs() > 0.02) {
            _soundLevel = normalized;
            notifyListeners();
          }
        },
        onResult: (result) {
          if (gen != _sessionGen || _isHandlingCommand || _finalHandledForCurrentSession) return;
          final filteredWords = sanitizeVisibleText(result.recognizedWords).trim();
          if (filteredWords.isNotEmpty) {
            _followUpSilenceTimer?.cancel();
          }
          _liveTranscript = filteredWords;
          notifyListeners();
          if (result.finalResult) {
            _handleFinalTranscript(filteredWords, gen, speakReply: true);
          }
        },
      );
    } catch (_) {
      if (isFollowUp) {
        _collapseToIdle();
      } else {
        _showResult(
          JarvisVisualState.warning,
          isEnglish ? 'Failed to start listening.' : 'Gagal mulai mendengarkan.',
          speak: false,
          recordInHistory: false,
          gen: gen,
        );
      }
    }
  }

  void _onSttStatus(String status) {
    if (_wakeWordListening) {
      if (status == 'done' || status == 'notListening') {
        _wakeWordListening = false;
        if (_enabled &&
            _wakeWordEnabled &&
            _appForeground &&
            _visualState == JarvisVisualState.idle &&
            !_speechInProgress) {
          _scheduleWakeWordLoop(delayMs: 750);
        }
      }
      return;
    }

    if ((status == 'done' || status == 'notListening') &&
        _visualState == JarvisVisualState.listening &&
        !_isHandlingCommand &&
        !_finalHandledForCurrentSession) {
      if (_liveTranscript.trim().isNotEmpty) {
        _handleFinalTranscript(_liveTranscript, _sessionGen, speakReply: true);
      } else {
        _collapseToIdle();
      }
      return;
    }

    if ((status == 'done' || status == 'notListening') &&
        _enabled &&
        _wakeWordEnabled &&
        _appForeground &&
        _visualState == JarvisVisualState.idle &&
        !_speechInProgress &&
        !_isHandlingCommand) {
      _scheduleWakeWordLoop(delayMs: 900);
    }
  }

  void _scheduleWakeWordLoop({int delayMs = 600}) {
    _wakeRestartTimer?.cancel();
    if (!_enabled ||
        !_wakeWordEnabled ||
        !_appForeground ||
        _pausedByExternalMic ||
        _visualState != JarvisVisualState.idle ||
        _speechInProgress ||
        _liveActive ||
        _liveConnecting) {
      return;
    }
    final remainingMs = _wakeWordCooldownUntil.difference(DateTime.now()).inMilliseconds;
    final waitMs = remainingMs > delayMs ? remainingMs + 150 : delayMs;
    _wakeRestartTimer = Timer(Duration(milliseconds: waitMs), _startWakeWordPass);
  }

  Future<void> _startWakeWordPass() async {
    if (!_isWakeWordAllowedNow()) return;
    if (_wakeWordListening) return;

    // Silent native offline AudioRecord wake-word detector (foreground-only, zero SpeechRecognizer beeps!)
    _wakeWordListening = true;
    final ok = await NativeMediaBridge.startOfflineWakeWord();
    if (!ok) {
      _wakeWordListening = false;
    }
  }

  void _stopWakeWordListening() {
    _wakeRestartTimer?.cancel();
    _wakeWordListening = false;
    NativeMediaBridge.stopOfflineWakeWord();
  }

  Future<void> stopListeningNow() async {
    if (_visualState != JarvisVisualState.listening) return;
    HapticFeedback.selectionClick();
    try {
      await _stt.stop();
    } catch (_) {}
    if (!_isHandlingCommand && !_finalHandledForCurrentSession) {
      if (_liveTranscript.trim().isNotEmpty) {
        await _handleFinalTranscript(_liveTranscript, _sessionGen, speakReply: true);
      } else {
        _collapseToIdle();
      }
    }
  }

  Future<void> cancel() async {
    _sessionGen++;
    _speechRequestId++;
    await _stopLiveSession();
    _autoCollapseTimer?.cancel();
    _confirmTimer?.cancel();
    _followUpSilenceTimer?.cancel();
    _followUpStartTimer?.cancel();
    _pendingConfirmIntent = null;
    _isHandlingCommand = false;
    _finalHandledForCurrentSession = false;
    _isFollowUpListening = false;
    _expectFollowUpAfterSpeech = false;
    try {
      await _stt.cancel();
    } catch (_) {}
    await _stopAllSpeech();
    _collapseToIdle(force: true);
  }

  Future<void> _handleFinalTranscript(
    String transcript,
    int gen, {
    required bool speakReply,
  }) async {
    if (gen == _lastHandledSessionGen ||
        _finalHandledForCurrentSession ||
        _isHandlingCommand ||
        gen != _sessionGen) {
      return;
    }

    _followUpSilenceTimer?.cancel();
    final clean = transcript.trim();
    if (clean.isEmpty || isGarbageUtterance(clean)) {
      _collapseToIdle();
      return;
    }

    // Conversational dismissal ("udah", "cukup", "makasih", "done", "stop", etc.) -> exit cleanly to Idle
    if (_isFollowUpDismissal(clean)) {
      _lastHandledSessionGen = gen;
      _finalHandledForCurrentSession = true;
      _expectFollowUpAfterSpeech = false;
      _isFollowUpListening = false;
      try {
        await _stt.stop();
      } catch (_) {}
      _collapseToIdle();
      return;
    }

    // Strict single-fire guard per listening session + rapid callback debounce
    final dedupKey = clean.toLowerCase();
    final now = DateTime.now();
    if (speakReply && dedupKey == _lastHandledKey && now.difference(_lastHandledAt).inMilliseconds < 1800) {
      return;
    }
    _lastHandledSessionGen = gen;
    _finalHandledForCurrentSession = true;
    _isHandlingCommand = true;
    _lastHandledKey = dedupKey;
    _lastHandledAt = now;

    // Record user turn before invoking AI fallback (history payload keeps last 10 full turns = 20 messages)
    final priorHistory = _buildHistoryPayload(maxItems: 20);
    _appendMessage(NaraMessageRole.user, clean);
    // Bug #5: Clear liveTranscript immediately once committed to the right-aligned user bubble
    // so the left thinking pill NEVER duplicates user text!
    _liveTranscript = '';
    notifyListeners();

    if (_sttInitialized) {
      try {
        await _stt.stop();
      } catch (_) {}
    }
    if (_visualState == JarvisVisualState.listening) {
      _visualState = JarvisVisualState.thinking;
      _responseText = isEnglish ? 'Thinking...' : 'Memproses...';
      _syncMusicDuck();
      notifyListeners();
    }

    // 1. Instant offline local parser first
    var intent = JarvisIntentParser.parseLocal(clean);
    String? resolvedProvider = intent.isKnown ? 'local' : null;
    String? resolvedModel = intent.isKnown ? 'fast-path' : null;
    if (intent.isKnown && intent.type != JarvisIntentType.setAiProvider) {
      _updateActiveProvider(resolvedProvider, resolvedModel);
    }

    // 2. If local parser missed (or multi-step chain), SILENTLY query Nara AI (Groq / OpenRouter / Gemini)
    if (!intent.isKnown && fallback.isEnabled) {
      _visualState = JarvisVisualState.thinking;
      _responseText = isEnglish ? 'Thinking...' : 'Memproses...';
      notifyListeners();

      final resolved = await fallback.resolve(
        clean,
        locale: _localeId,
        history: priorHistory,
      );
      if (gen != _sessionGen) {
        _isHandlingCommand = false;
        return;
      }

      if (fallback is AgentNaraVoiceFallback) {
        final cloudFb = fallback as AgentNaraVoiceFallback;
        if (cloudFb.lastProvider != null || cloudFb.lastModel != null) {
          resolvedProvider = cloudFb.lastProvider;
          resolvedModel = cloudFb.lastModel;
          _updateActiveProvider(resolvedProvider, resolvedModel);
        }
        for (final act in cloudFb.lastClientDeckActions) {
          _dispatchClientDeckAction(act.tool, act.value);
        }
        if (cloudFb.lastPendingWaSend != null) {
          _isHandlingCommand = false;
          setPendingWaSend(
            cloudFb.lastPendingWaSend!,
            prompt: resolved?.reply,
          );
          return;
        }
      }

      if (resolved != null && resolved.isKnown) {
        intent = resolved;
      }
    }

    if (gen != _sessionGen) {
      _isHandlingCommand = false;
      return;
    }

    if (!intent.isKnown) {
      _isHandlingCommand = false;
      final aiFailure = fallback is AgentNaraVoiceFallback
          ? (fallback as AgentNaraVoiceFallback).lastFailureMessage
          : null;
      _showResult(
        JarvisVisualState.warning,
        aiFailure ??
            (isEnglish
                ? 'Sorry, I did not catch that command.'
                : 'Maaf, Nara belum menangkap perintahnya.'),
        speak: speakReply,
        gen: gen,
        provider: resolvedProvider,
        model: resolvedModel,
      );
      return;
    }

    if (intent.type == JarvisIntentType.chat && !intent.isMultiStep) {
      final reply = (intent.reply?.trim().isNotEmpty == true)
          ? intent.reply!.trim()
          : ((intent.secondaryTarget?.trim().isNotEmpty == true)
              ? intent.secondaryTarget!.trim()
              : (isEnglish ? 'Nara is ready.' : 'Nara siap membantu.'));
      _isHandlingCommand = false;
      _showResult(
        JarvisVisualState.success,
        reply,
        speak: speakReply,
        gen: gen,
        provider: resolvedProvider,
        model: resolvedModel,
      );
      return;
    }

    if (!connectionManager.status.isOnline) {
      _isHandlingCommand = false;
      _showResult(
        JarvisVisualState.warning,
        isEnglish
            ? 'PC is offline. Connect via USB or LAN first.'
            : 'Laptop sedang offline. Hubungkan via USB atau LAN dulu ya.',
        speak: speakReply,
        gen: gen,
        provider: 'local',
      );
      return;
    }

    // Security Guardrail: heavy commands MUST confirm via Ya / Batal (5s countdown) + voice prompt
    if (intent.requiresConfirmation) {
      _isHandlingCommand = false;
      _enterConfirmationGuardrail(intent, gen, speakPrompt: speakReply);
      return;
    }

    await _executeIntent(
      intent,
      gen,
      speakReply: speakReply,
      provider: resolvedProvider,
      model: resolvedModel,
    );
    _isHandlingCommand = false;
  }

  void _enterConfirmationGuardrail(JarvisIntent intent, int gen, {required bool speakPrompt}) {
    HapticFeedback.heavyImpact();
    _pendingConfirmIntent = intent;
    _confirmCountdownSec = 5;
    _visualState = JarvisVisualState.confirming;
    _responseText = intent.confirmationPrompt ?? 'Konfirmasi perintah berat ini?';
    notifyListeners();
    if (speakPrompt) {
      _speakOnce(_responseText, gen: gen, enterSpeakingVisual: false);
    }

    _confirmTimer?.cancel();
    _confirmTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (gen != _sessionGen) {
        timer.cancel();
        return;
      }
      _confirmCountdownSec--;
      if (_confirmCountdownSec <= 0) {
        timer.cancel();
        _pendingConfirmIntent = null;
        _showResult(
          JarvisVisualState.warning,
          isEnglish ? 'Cancelled.' : 'Perintah dibatalkan.',
          speak: speakPrompt,
          gen: gen,
          autoHideMs: 1800,
        );
      } else {
        notifyListeners();
      }
    });
  }

  Future<void> confirmPendingCommand() async {
    final intent = _pendingConfirmIntent;
    if (intent == null || _isHandlingCommand) return;
    _confirmTimer?.cancel();
    _pendingConfirmIntent = null;
    _isHandlingCommand = true;
    HapticFeedback.mediumImpact();
    await _executeIntent(intent, _sessionGen, speakReply: true);
    _isHandlingCommand = false;
  }

  void cancelPendingCommand() {
    _confirmTimer?.cancel();
    _pendingConfirmIntent = null;
    HapticFeedback.selectionClick();
    _showResult(
      JarvisVisualState.warning,
      isEnglish ? 'Command cancelled.' : 'Oke, dibatalkan.',
      speak: true,
      gen: _sessionGen,
      autoHideMs: 1600,
    );
  }

  Future<void> _executeIntent(
    JarvisIntent intent,
    int gen, {
    required bool speakReply,
    String? provider,
    String? model,
  }) async {
    final deck = DeckService(connectionManager);
    try {
      // Multi-step sequential execution (e.g. openApp(helium) -> webSearch(youtube, ...) -> closeTab)
      if (intent.actions.length > 1) {
        final stepLabels = <String>[];
        var anyFailed = false;
        String? lastErrorMessage;

        for (var i = 0; i < intent.actions.length; i++) {
          if (gen != _sessionGen) return;
          final step = intent.actions[i];
          final outcome = await _executeSingleAction(step, deck);
          if (outcome.label.isNotEmpty) {
            stepLabels.add(outcome.label);
          }
          if (!outcome.ok) {
            anyFailed = true;
            lastErrorMessage = outcome.message;
          }
          if (i < intent.actions.length - 1) {
            await Future<void>.delayed(_multiStepDelay);
          }
        }

        if (gen != _sessionGen) return;
        final summary = stepLabels.join(' · ');
        final customReply = intent.reply?.trim();
        final finalReply = (customReply != null && customReply.isNotEmpty)
            ? customReply
            : (anyFailed && lastErrorMessage != null
                ? lastErrorMessage
                : (isEnglish
                    ? 'Completed ${intent.actions.length} actions.'
                    : 'Selesai menjalankan ${intent.actions.length} langkah.'));

        _showResult(
          anyFailed ? JarvisVisualState.warning : JarvisVisualState.success,
          finalReply,
          speak: speakReply,
          gen: gen,
          actionsSummary: summary.isNotEmpty ? summary : null,
          provider: provider,
          model: model,
        );
        return;
      }

      // Single-step execution
      final single = intent.actions.length == 1 ? intent.actions.first : intent;
      final outcome = await _executeSingleAction(single, deck);
      if (gen != _sessionGen) return;
      final effectiveProvider = single.type == JarvisIntentType.setAiProvider
          ? (_activeProvider ?? provider)
          : provider;
      final effectiveModel = single.type == JarvisIntentType.setAiProvider
          ? (_activeModel ?? model)
          : model;
      final customReply = intent.reply?.trim();
      final msg = (outcome.ok && customReply != null && customReply.isNotEmpty)
          ? customReply
          : outcome.message;
      _showResult(
        outcome.ok ? JarvisVisualState.success : JarvisVisualState.warning,
        msg,
        speak: speakReply,
        gen: gen,
        actionsSummary: outcome.label.isNotEmpty ? outcome.label : null,
        provider: effectiveProvider,
        model: effectiveModel,
      );
    } catch (e) {
      _showResult(
        JarvisVisualState.warning,
        formatUserFriendlyError(e, isEnglish: isEnglish),
        speak: speakReply,
        gen: gen,
        provider: provider,
        model: model,
      );
    }
  }

  /// Extracts a clean human-readable message from [CoreDeckApiException] JSON payloads
  /// (or wrapped exception strings) so raw `CoreDeckApiException(400): {...}` never leaks
  /// into Nara chat bubbles.
  static String formatUserFriendlyError(Object error, {bool isEnglish = false}) {
    int? statusCode;
    String rawBody;

    if (error is CoreDeckApiException) {
      statusCode = error.statusCode;
      rawBody = error.message.trim();
    } else {
      rawBody = error.toString().trim();
      final apiMatch = RegExp(r'^Exception:\s*').firstMatch(rawBody);
      if (apiMatch != null) {
        rawBody = rawBody.substring(apiMatch.end).trim();
      }
      final wrappedApi = RegExp(
        r'^CoreDeckApiException\((\d+)\):\s*(.*)$',
        dotAll: true,
      ).firstMatch(rawBody);
      if (wrappedApi != null) {
        statusCode = int.tryParse(wrappedApi.group(1) ?? '');
        rawBody = (wrappedApi.group(2) ?? '').trim();
      }
    }

    // Attempt to parse JSON error payload (either full body or embedded {...})
    final jsonStart = rawBody.indexOf('{');
    final jsonEnd = rawBody.lastIndexOf('}');
    if (jsonStart >= 0 && jsonEnd > jsonStart) {
      final candidate = rawBody.substring(jsonStart, jsonEnd + 1);
      try {
        final decoded = jsonDecode(candidate);
        if (decoded is Map) {
          for (final key in const ['message', 'error', 'reply', 'detail', 'title']) {
            final val = decoded[key]?.toString().trim();
            if (val != null && val.isNotEmpty && !val.startsWith('{')) {
              return val;
            }
          }
        }
      } catch (_) {}
    }

    if (statusCode != null) {
      // If plain non-JSON short message exists, surface it cleanly
      if (rawBody.isNotEmpty && !rawBody.contains('{') && rawBody.length <= 160) {
        return rawBody;
      }
      return switch (statusCode) {
        400 => isEnglish
            ? 'Command could not be run because parameters are incomplete.'
            : 'Perintah tidak dapat dijalankan karena target belum lengkap.',
        401 || 403 => isEnglish
            ? 'Session expired. Reconnect to your PC.'
            : 'Sesi otorisasi tidak valid. Hubungkan ulang ke PC.',
        404 => isEnglish
            ? 'Requested feature is not available on the PC agent.'
            : 'Fitur yang diminta belum tersedia di agent PC.',
        >= 500 => isEnglish
            ? 'PC agent encountered an internal error. Try again.'
            : 'Agent PC mengalami kendala sementara. Coba lagi sebentar.',
        _ => isEnglish
            ? 'Command failed (HTTP $statusCode).'
            : 'Perintah gagal dijalankan (HTTP $statusCode).',
      };
    }

    if (rawBody.isNotEmpty && !rawBody.contains('{')) {
      return isEnglish
          ? 'Failed to run command: $rawBody'
          : 'Gagal menjalankan perintah: $rawBody';
    }
    return isEnglish
        ? 'Failed to run command. Please try again.'
        : 'Gagal menjalankan perintah. Coba lagi ya.';
  }

  Future<({bool ok, String label, String message})> _executeSingleAction(
    JarvisIntent intent,
    DeckService deck,
  ) async {
    switch (intent.type) {
      case JarvisIntentType.muteMic:
        await deck.toggleMicMute(mute: true, toggle: false);
        return (
          ok: true,
          label: 'Mute Mic',
          message: isEnglish ? 'Microphone muted.' : 'Mikrofon dimatikan.',
        );

      case JarvisIntentType.unmuteMic:
        await deck.toggleMicMute(mute: false, toggle: false);
        return (
          ok: true,
          label: 'Unmute Mic',
          message: isEnglish ? 'Microphone enabled.' : 'Mikrofon diaktifkan.',
        );

      case JarvisIntentType.toggleMic:
        final muted = await deck.toggleMicMute(toggle: true);
        return (
          ok: true,
          label: muted ? 'Mute Mic' : 'Unmute Mic',
          message: muted
              ? (isEnglish ? 'Microphone muted.' : 'Mikrofon dimatikan.')
              : (isEnglish ? 'Microphone enabled.' : 'Mikrofon diaktifkan.'),
        );

      case JarvisIntentType.setVolume:
        final pct = (intent.numberValue ?? 50).clamp(0, 100);
        await deck.setMasterAudio(volumePercent: pct, mute: pct == 0 ? true : false);
        return (
          ok: true,
          label: 'Volume $pct%',
          message: isEnglish ? 'Volume set to $pct percent.' : 'Volume diatur ke $pct persen.',
        );

      case JarvisIntentType.volumeUp:
        final snap = await deck.getAudioSnapshot();
        final next = (snap.masterVolumePercent + 10).clamp(0, 100);
        await deck.setMasterAudio(volumePercent: next, mute: false);
        return (
          ok: true,
          label: 'Volume $next%',
          message: isEnglish ? 'Volume raised to $next percent.' : 'Volume dinaikkan ke $next persen.',
        );

      case JarvisIntentType.volumeDown:
        final snap = await deck.getAudioSnapshot();
        final next = (snap.masterVolumePercent - 10).clamp(0, 100);
        await deck.setMasterAudio(volumePercent: next, mute: next == 0 ? true : false);
        return (
          ok: true,
          label: 'Volume $next%',
          message: isEnglish ? 'Volume lowered to $next percent.' : 'Volume diturunkan ke $next persen.',
        );

      case JarvisIntentType.setAudioOutput:
        final mode = _normalizeAudioOutputMode(intent.target ?? 'pc');
        _handleClientAudioOutput(mode);
        final modeLabel = switch (mode) {
          'phone' => isEnglish ? 'Phone Speaker' : 'Speaker HP',
          'both' => 'PC + HP',
          _ => isEnglish ? 'PC Speaker' : 'Speaker PC',
        };
        return (
          ok: true,
          label: 'Audio · $modeLabel',
          message: isEnglish
              ? 'Switched audio output to $modeLabel.'
              : 'Output audio dipindah ke $modeLabel.',
        );

      case JarvisIntentType.reloadExtension:
        final res = await deck.reloadBrowserExtension();
        return (
          ok: res.ok,
          label: 'Reload Extension',
          message: res.ok
              ? (isEnglish
                  ? 'Reloading CoreDeck browser extension cleanly.'
                  : 'Extension CoreDeck lagi direload tanpa nutup tab.')
              : res.message,
        );

      case JarvisIntentType.setAiProvider:
        final rawProv = (intent.target ?? 'auto').trim().toLowerCase();
        final res = await deck.setNaraProvider(rawProv);
        if (res.ok) {
          _configuredRoutingMode = res.routingMode;
          _configuredPreferredProvider = res.provider;
          _updateActiveProvider(res.provider, res.model, notify: true);
        }
        final provLabel = switch (res.provider) {
          'groq' => 'Groq',
          'gemini' => 'Gemini',
          'openrouter' => 'OpenRouter',
          _ => 'Auto (Smart Hybrid)',
        };
        return (
          ok: res.ok,
          label: 'AI · $provLabel',
          message: res.ok
              ? (isEnglish
                  ? 'Switched AI provider to $provLabel.'
                  : 'Provider AI diganti ke $provLabel.')
              : (isEnglish
                  ? 'Failed to switch AI provider.'
                  : 'Gagal mengganti provider AI.'),
        );

      case JarvisIntentType.togglePhoneMic:
        final state = _normalizePhoneMicAction(intent.target ?? 'toggle');
        _handleClientPhoneMic(state);
        final msg = switch (state) {
          'on' => isEnglish ? 'Phone microphone turned on.' : 'Mic HP dinyalakan.',
          'off' => isEnglish ? 'Phone microphone turned off.' : 'Mic HP dimatikan.',
          _ => isEnglish ? 'Toggled phone microphone.' : 'Status mic HP diubah.',
        };
        return (
          ok: true,
          label: state == 'off' ? 'Mic HP Off' : 'Mic HP On',
          message: msg,
        );

      case JarvisIntentType.undoLastAction:
        final undoRes = await deck.undoLastAction(locale: _localeId);
        return (
          ok: undoRes.ok,
          label: 'Undo',
          message: undoRes.message,
        );

      case JarvisIntentType.getSystemStatus:
        final sysRes = await deck.getSystemStatus(locale: _localeId);
        return (
          ok: sysRes.ok,
          label: 'System Status',
          message: sysRes.message,
        );

      case JarvisIntentType.lockPc:
        await deck.sendPowerAction('lock');
        return (
          ok: true,
          label: 'Lock PC',
          message: isEnglish ? 'PC locked.' : 'Laptop dikunci.',
        );

      case JarvisIntentType.sleepPc:
        await deck.sendPowerAction('sleep');
        return (
          ok: true,
          label: 'Sleep PC',
          message: isEnglish ? 'Putting PC to sleep.' : 'Menidurkan laptop ke mode Sleep.',
        );

      case JarvisIntentType.shutdownPc:
        await deck.sendPowerAction('shutdown');
        return (
          ok: true,
          label: 'Shutdown PC',
          message: isEnglish ? 'Shutting down PC now.' : 'Mematikan laptop sekarang.',
        );

      case JarvisIntentType.restartPc:
        await deck.sendPowerAction('restart');
        return (
          ok: true,
          label: 'Restart PC',
          message: isEnglish ? 'Restarting PC now.' : 'Merestart laptop sekarang.',
        );

      case JarvisIntentType.screenshot:
        final clip = ClipDropService(connectionManager);
        final bytes = await clip.captureScreenshot();
        await NativeMediaBridge.saveJpegToGallery(
          bytes: bytes,
          fileName: 'CoreDeck_Nara_${DateTime.now().millisecondsSinceEpoch}.jpg',
        );
        return (
          ok: true,
          label: 'Screenshot',
          message: isEnglish ? 'Screenshot saved to gallery.' : 'Screenshot disimpan ke galeri.',
        );

      case JarvisIntentType.screenshotAll:
        final clip = ClipDropService(connectionManager);
        final bytes = await clip.captureScreenshot(
          maxWidth: 3840,
          quality: 84,
          allScreens: true,
          saveToClipDrop: true,
        );
        try {
          await NativeMediaBridge.saveJpegToGallery(
            bytes: bytes,
            fileName: 'CoreDeck_AllScreens_${DateTime.now().millisecondsSinceEpoch}.jpg',
          );
        } catch (_) {}
        latestClipDropScreenshot.value = (
          bytes: bytes,
          title: 'Semua Layar PC',
          seq: ++_screenshotSeq,
        );
        onShowScreenshotPreview?.call(bytes, 'Semua Layar PC');
        return (
          ok: true,
          label: 'Screenshot Semua Layar',
          message: isEnglish
              ? 'All screens captured and saved to Files.'
              : 'Screenshot semua layar disimpan ke Files.',
        );

      case JarvisIntentType.applyProfile:
        final id = intent.target ?? 'work';
        final profiles = await QuickProfilesStore.loadProfiles();
        final profile = profiles.firstWhere(
          (p) => p.id == id,
          orElse: () => profiles.first,
        );
        try {
          final audio = await deck.getAudioSnapshot();
          final targetOut = profile.resolveAudioOutput(audio.outputDevices);
          if (targetOut != null && !targetOut.isDefault) {
            await deck.switchAudioOutput(targetOut.id);
          }
        } catch (_) {}
        try {
          await deck.toggleMicMute(mute: profile.muteMic, toggle: false);
        } catch (_) {}
        if (profile.masterVolume != null) {
          try {
            await deck.setMasterAudio(volumePercent: profile.masterVolume, mute: false);
          } catch (_) {}
        }
        final hk = profile.parseHotkeyTokens();
        if (hk.isNotEmpty) deck.sendKeyboardCombo(hk);
        return (
          ok: true,
          label: profile.name,
          message: '${profile.name} diaktifkan.',
        );

      case JarvisIntentType.mediaPlayPause:
        deck.sendKeyboardCombo(const ['MEDIA_PLAY_PAUSE']);
        return (
          ok: true,
          label: 'Play/Pause',
          message: isEnglish ? 'Toggled media playback.' : 'Media diputar atau dijeda.',
        );

      case JarvisIntentType.mediaNext:
        deck.sendKeyboardCombo(const ['MEDIA_NEXT']);
        return (
          ok: true,
          label: 'Next Track',
          message: isEnglish ? 'Next track.' : 'Lagu berikutnya.',
        );

      case JarvisIntentType.mediaPrev:
        deck.sendKeyboardCombo(const ['MEDIA_PREV']);
        return (
          ok: true,
          label: 'Previous Track',
          message: isEnglish ? 'Previous track.' : 'Lagu sebelumnya.',
        );

      case JarvisIntentType.switchMonitor:
        final idx = (intent.numberValue ?? 0).clamp(0, 1);
        monitorSwitchRequest.value = idx;
        deck.sendKeyboardCombo(['WIN', 'SHIFT', idx == 0 ? 'LEFT' : 'RIGHT']);
        return (
          ok: true,
          label: 'Monitor ${idx + 1}',
          message: isEnglish ? 'Switched to Monitor ${idx + 1}.' : 'Pindah ke Monitor ${idx + 1}.',
        );

      case JarvisIntentType.openApp:
      case JarvisIntentType.focusApp:
      case JarvisIntentType.closeApp:
        final act = switch (intent.type) {
          JarvisIntentType.closeApp => 'close',
          JarvisIntentType.focusApp => 'focus',
          _ => 'open',
        };
        final appName = intent.target ?? '';
        final res = await deck.executeAppAction(appName, action: act);
        final verb = switch (act) {
          'close' => 'Tutup',
          'focus' => 'Fokus',
          _ => 'Buka',
        };
        return (
          ok: res.ok,
          label: '$verb ${res.displayName}',
          message: res.message,
        );

      case JarvisIntentType.closeTab:
        deck.sendKeyboardCombo(const ['CTRL', 'W']);
        return (
          ok: true,
          label: 'Tutup Tab',
          message: isEnglish ? 'Tab closed.' : 'Tab ditutup.',
        );

      case JarvisIntentType.pressKey:
        final rawKey = (intent.target ?? '').trim().toUpperCase();
        final tokens = rawKey
            .split(RegExp(r'[+,\s]+'))
            .where((t) => t.isNotEmpty)
            .toList();
        if (tokens.isEmpty) {
          return (ok: false, label: '', message: 'Tombol tidak dikenali.');
        }
        deck.sendKeyboardCombo(tokens);
        final combo = tokens.join('+');
        return (
          ok: true,
          label: combo,
          message: isEnglish ? 'Pressed $combo.' : 'Tombol $combo ditekan.',
        );

      case JarvisIntentType.windowAction:
        final act = (intent.target ?? 'minimize').trim().toLowerCase();
        final res = await deck.quickWindowAction(act, app: intent.secondaryTarget);
        return (
          ok: res.ok,
          label: act[0].toUpperCase() + act.substring(1),
          message: res.message,
        );

      case JarvisIntentType.saveMemory:
        onOpenSaveMemoryPrompt?.call(intent.target);
        return (
          ok: true,
          label: 'Save Memory',
          message: isEnglish
              ? 'Opening Nara Memory. Name your trigger or hold mic.'
              : 'Form Nara Memory dibuka. Beri nama trigger atau tahan mic.',
        );

      case JarvisIntentType.scanScreen:
        final dispIdx = (intent.numberValue ?? 0).clamp(0, 3);
        final appName = await deck.getActiveAppName();
        _scanningAppName = appName;
        _visualState = JarvisVisualState.scanning;
        _responseText = isEnglish ? 'Scanning $appName...' : 'Scan $appName...';
        notifyListeners();
        final scan = await deck.scanScreen(displayIndex: dispIdx);
        _scanningAppName = '';
        return (
          ok: scan.ok,
          label: 'Scan ${scan.appName} (${scan.elementCount})',
          message: scan.ok
              ? (isEnglish
                  ? 'Scan done (${scan.elementCount} elements)'
                  : 'Scan selesai (${scan.elementCount} elemen)')
              : scan.message,
        );

      case JarvisIntentType.clickOnScreen:
        final desc = (intent.target ?? intent.secondaryTarget ?? intent.rawTranscript).trim();
        final dispIdx = (intent.numberValue ?? 0).clamp(0, 3);
        final res = await deck.clickOnScreen(desc, displayIndex: dispIdx);
        return (
          ok: res.ok,
          label: res.label?.isNotEmpty == true
              ? (res.fromCache ? 'Klik ${res.label} (cache)' : 'Klik ${res.label}')
              : 'Klik Layar',
          message: res.message,
        );

      case JarvisIntentType.scrollUp:
      case JarvisIntentType.scrollDown:
      case JarvisIntentType.scrollLeft:
      case JarvisIntentType.scrollRight:
        final dir = switch (intent.type) {
          JarvisIntentType.scrollUp => 'up',
          JarvisIntentType.scrollLeft => 'left',
          JarvisIntentType.scrollRight => 'right',
          _ => 'down',
        };
        final mult = (intent.numberValue ?? 1).clamp(1, 5);
        await deck.sendScroll(dir, multiplier: mult);
        final dirLabel = switch (dir) {
          'up' => 'atas',
          'left' => 'kiri',
          'right' => 'kanan',
          _ => 'bawah',
        };
        return (
          ok: true,
          label: 'Scroll $dirLabel',
          message: isEnglish ? 'Scrolled $dir.' : 'Scroll $dirLabel.',
        );

      case JarvisIntentType.scrollSensitivityUp:
        final res = await deck.adjustScrollSensitivity('increase');
        return (
          ok: res.ok,
          label: 'Scroll ${res.scrollStep}',
          message: res.message,
        );

      case JarvisIntentType.scrollSensitivityDown:
        final res = await deck.adjustScrollSensitivity('decrease');
        return (
          ok: res.ok,
          label: 'Scroll ${res.scrollStep}',
          message: res.message,
        );

      case JarvisIntentType.webSearch:
        final engine = intent.target ?? 'google';
        final query = intent.secondaryTarget ?? '';
        final lowerRaw = intent.rawTranscript.toLowerCase();
        final explicitChrome = RegExp(r'\b(di|in|on|pakai|via|using)\s+(google\s+)?chrome\b').hasMatch(lowerRaw);
        final res = await deck.openWebSearch(
          query,
          engine: engine,
          browser: explicitChrome ? 'chrome' : null,
        );
        final engLabel = engine.toLowerCase() == 'youtube' ? 'YouTube' : 'Google';
        return (
          ok: res.ok,
          label: query.isEmpty ? 'Buka $engLabel' : 'Cari $engLabel',
          message: res.message,
        );

      case JarvisIntentType.openUrl:
        final url = (intent.target ?? '').trim();
        final browser = intent.secondaryTarget?.trim();
        final res = await deck.openUrlOnPc(url, browser: browser);
        return (
          ok: res.ok,
          label: 'Buka Link',
          message: res.message,
        );

      case JarvisIntentType.discordSearchGuild:
        final q = intent.target ?? '';
        onOpenDiscordSheet?.call(q);
        return (
          ok: true,
          label: 'Cari Discord',
          message: isEnglish ? 'Searching Discord server $q.' : 'Mencari server Discord $q.',
        );

      case JarvisIntentType.discordJoinVoice:
        final res = await deck.selectDiscordVoice(
          guildQuery: intent.target,
          channelQuery: intent.secondaryTarget,
        );
        return (
          ok: res.ok,
          label: 'Join Voice',
          message: res.message,
        );

      case JarvisIntentType.discordLeaveVoice:
        final res = await deck.selectDiscordVoice(disconnect: true);
        return (
          ok: res.ok,
          label: 'Leave Voice',
          message: res.message,
        );

      case JarvisIntentType.chat:
        return (
          ok: true,
          label: '',
          message: intent.secondaryTarget ?? intent.reply ?? (isEnglish ? 'Nara is ready.' : 'Nara siap.'),
        );

      case JarvisIntentType.unknown:
        return (
          ok: false,
          label: '',
          message: isEnglish
              ? 'Sorry, I did not catch that command.'
              : 'Maaf, Nara belum menangkap perintahnya.',
        );
    }
  }

  void _showResult(
    JarvisVisualState state,
    String message, {
    bool speak = true,
    bool recordInHistory = true,
    String? actionsSummary,
    String? provider,
    String? model,
    required int gen,
    int autoHideMs = 2800,
  }) {
    if (gen != _sessionGen) return;
    HapticFeedback.lightImpact();
    final cleanMsg = sanitizeVisibleText(message).trim();
    _visualState = state;
    _responseText = cleanMsg;
    _soundLevel = 0.0;
    if (recordInHistory && cleanMsg.isNotEmpty) {
      _appendMessage(
        NaraMessageRole.assistant,
        cleanMsg,
        isError: state == JarvisVisualState.warning,
        actionsSummary: actionsSummary,
        provider: provider,
        model: model,
      );
    }
    notifyListeners();
    if (speak && cleanMsg.isNotEmpty) {
      // Single-reply anti-spam: in Hold-to-Talk never auto-reopen mic; in Tap-to-Toggle stay calm too
      _expectFollowUpAfterSpeech = false;
      _speakOnce(cleanMsg, gen: gen, enterSpeakingVisual: state == JarvisVisualState.success);
    } else {
      _expectFollowUpAfterSpeech = false;
      _autoCollapseTimer?.cancel();
      _autoCollapseTimer = Timer(Duration(milliseconds: autoHideMs), _collapseToIdle);
    }
  }

  void _collapseToIdle({bool force = false}) {
    if (!force && (_activeLiveActivity != null || _isHandlingCommand)) {
      return;
    }
    _autoCollapseTimer?.cancel();
    _confirmTimer?.cancel();
    _followUpSilenceTimer?.cancel();
    _followUpStartTimer?.cancel();
    _resetHandsFreeTurnFlags();
    _armWakeWordCooldown();
    _visualState = JarvisVisualState.idle;
    _liveTranscript = '';
    _responseText = '';
    _scanningAppName = '';
    _pendingConfirmIntent = null;
    _soundLevel = 0.0;
    _isFollowUpListening = false;
    _expectFollowUpAfterSpeech = false;
    _syncMusicDuck();
    notifyListeners();
    if (_enabled && _wakeWordEnabled && _appForeground && !_speechInProgress) {
      _scheduleWakeWordLoop(delayMs: 1200);
    }
    _reconcileHandsFreeMonitor();
  }

  /// Exposes live WebSocket JSON event processing for unit testing provider/model
  /// attribution, Bug #5, Bug #6, and client-side Deck tool hooks.
  @visibleForTesting
  void handleLiveEventForTest(Map<String, dynamic> map) {
    final type = (map['type'] ?? '').toString();
    final evtProv = map['provider']?.toString().trim();
    final evtModel = map['model']?.toString().trim();
    if ((evtProv != null && evtProv.isNotEmpty) || (evtModel != null && evtModel.isNotEmpty)) {
      final parsedMeta = parseProviderAndModel(evtProv, evtModel);
      if (parsedMeta.provider != null) _liveTurnProvider = parsedMeta.provider;
      if (parsedMeta.model != null) _liveTurnModel = parsedMeta.model;
      _updateActiveProvider(parsedMeta.provider, parsedMeta.model);
    }
    if (type == 'live_ready') {
      final readyMeta = parseProviderAndModel(
        (evtProv != null && evtProv.isNotEmpty) ? evtProv : 'gemini_live',
        evtModel,
      );
      _liveTurnProvider = readyMeta.provider ?? 'gemini_live';
      _liveTurnModel = readyMeta.model;
      _updateActiveProvider(_liveTurnProvider, _liveTurnModel, notify: true);
    } else if (type == 'input_transcript') {
      final txt = (map['text'] ?? '').toString();
      if (txt.isNotEmpty) {
        _liveInputBuffer = mergeTranscriptChunk(_liveInputBuffer, txt);
        if (_visualState == JarvisVisualState.listening) {
          _liveTranscript = _liveInputBuffer;
        } else {
          _upsertLiveUserMessage(_liveInputBuffer);
          _liveTranscript = '';
        }
        notifyListeners();
      }
    } else if (type == 'output_transcript') {
      if (_isHoldRecording) return;
      final txt = (map['text'] ?? '').toString();
      if (txt.isNotEmpty) {
        _commitLiveInputIfNeeded();
        _liveTranscript = '';
        _liveOutputBuffer = mergeTranscriptChunk(_liveOutputBuffer, txt);
        final visibleOut = sanitizeVisibleText(_liveOutputBuffer);
        if (visibleOut.isNotEmpty) {
          _responseText = visibleOut;
          _visualState = JarvisVisualState.speaking;
          notifyListeners();
        }
      }
    } else if (type == 'interrupted') {
      _liveAudioPlaying = false;
      _commitLiveInputIfNeeded();
      _commitLiveOutputIfNeeded();
      notifyListeners();
    } else if (type == 'turn_complete') {
      _liveAudioPlaying = false;
      _commitLiveInputIfNeeded();
      final finalReply = sanitizeVisibleText(_liveOutputBuffer).trim();
      final fallbackSummary = _pendingLiveToolSummary?.trim();
      _pendingLiveToolSummary = null;
      if (finalReply.isNotEmpty) {
        _commitLiveOutputIfNeeded();
      } else if (fallbackSummary != null && fallbackSummary.isNotEmpty) {
        _liveOutputBuffer = fallbackSummary;
        _commitLiveOutputIfNeeded();
      }
      _liveInputBuffer = '';
      _liveCommittedUserMessageId = null;
      _visualState = JarvisVisualState.ready;
      notifyListeners();
    } else if (type == 'tool_executed') {
      final toolName = (map['tool'] ?? '').toString().trim().toLowerCase();
      final args = map['args'] is Map ? map['args'] as Map : null;
      if (toolName == 'set_audio_output') {
        final mode = (map['mode'] ?? map['target'] ?? args?['mode'] ?? '').toString().trim();
        if (mode.isNotEmpty) _handleClientAudioOutput(mode);
      } else if (toolName == 'toggle_phone_mic') {
        final act = map['action'] ?? map['state'] ?? args?['action'] ?? args?['state'] ?? 'toggle';
        _handleClientPhoneMic(act);
      } else if (toolName == 'set_phone_mic_loopback') {
        final val = map['enabled'] ?? map['state'] ?? args?['enabled'] ?? args?['state'] ?? false;
        _handleClientPhoneMicLoopback(val);
      }
      final silent = map['silent'] == true || map['isLiveActivity'] == true;
      final summary = sanitizeVisibleText((map['summary'] ?? '').toString()).trim();
      if (!silent && summary.isNotEmpty) {
        _pendingLiveToolSummary = summary;
      }
    } else if (type == 'set_audio_output' ||
        type == 'toggle_phone_mic' ||
        type == 'set_phone_mic_loopback' ||
        type == 'client_action') {
      _onGlobalWsDeckEvent(map);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _stopHandsFreeMonitor();
    _wsDeckEventsSub?.cancel();
    NativeMediaBridge.setNaraTtsDoneCallback(null);
    _autoCollapseTimer?.cancel();
    _confirmTimer?.cancel();
    _wakeRestartTimer?.cancel();
    _followUpSilenceTimer?.cancel();
    _followUpStartTimer?.cancel();
    _musicUnduckTimer?.cancel();
    unawaited(NativeMediaBridge.setMusicAudioDuck(1.0, rampMs: 0));
    unawaited(NativeMediaBridge.stopNaraAudioPlayback());
    monitorSwitchRequest.dispose();
    activeVideoBounds.dispose();
    latestClipDropScreenshot.dispose();
    audioOutputRequest.dispose();
    phoneMicRequest.dispose();
    phoneMicLoopbackRequest.dispose();
    try {
      unawaited(_stt.cancel().catchError((_) {}));
      unawaited(_tts.stop().catchError((_) {}));
    } catch (_) {}
    unawaited(NativeMediaBridge.stopTtsAudio().catchError((_) {}));
    super.dispose();
  }
}
