import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speech_to_text/speech_to_text.dart';

import 'clipdrop_service.dart';
import 'connection_manager.dart';
import 'deck_service.dart';
import 'jarvis_intent_parser.dart';
import 'native_media_bridge.dart';
import 'quick_profiles.dart';

enum JarvisVisualState {
  idle,
  listening,
  thinking,
  confirming,
  speaking,
  success,
  warning,
}

/// On-demand silent Ollama fallback via Windows Agent (`/api/v1/nara/resolve`, `qwen2.5:3b`).
/// Only invoked when the local deterministic parser does not recognize the utterance.
class AgentOllamaVoiceFallback implements VoiceIntentFallback {
  final ConnectionManager connectionManager;

  AgentOllamaVoiceFallback(this.connectionManager);

  @override
  bool get isEnabled => connectionManager.status.isOnline;

  @override
  String get providerName => 'ollama:qwen2.5:3b';

  @override
  Future<JarvisIntent?> resolve(String transcript, {String locale = 'id_ID'}) async {
    if (!connectionManager.status.isOnline) return null;
    final deck = DeckService(connectionManager);
    final json = await deck.resolveNaraIntentViaOllama(transcript, locale: locale);
    return JarvisIntentParser.fromOllamaJson(transcript, json);
  }
}

/// Manages Nara Voice Assistant:
/// - Microsoft Edge Neural TTS (`id-ID-GadisNeural` / `en-GB-SoniaNeural`) via Windows Agent
///   with clean fallback to Android `flutter_tts`.
/// - Strict `isHandlingCommand` lock + debounce so 1 command is ALWAYS answered strictly ONCE.
/// - Silent on-demand Ollama (`qwen2.5:3b`) fallback when local parser misses.
/// - Optional foreground-only wake word ("Nara") that stops completely when app leaves foreground.
class JarvisController extends ChangeNotifier {
  static const _prefEnabledKey = 'coredeck_jarvis_enabled_v1';
  static const _prefPosXKey = 'coredeck_jarvis_pos_x_v1';
  static const _prefPosYKey = 'coredeck_jarvis_pos_y_v1';
  static const _prefLocaleKey = 'coredeck_jarvis_locale_v1';
  static const _prefWakeWordKey = 'coredeck_nara_wake_word_v1';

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

  bool _enabled = true;
  bool _wakeWordEnabled = false; // Opt-in, foreground-only!
  bool _appForeground = true;
  double _normX = 0.0;
  double _normY = 0.84;
  String _localeId = 'id_ID';

  bool _sttInitialized = false;
  bool _ttsInitialized = false;
  bool _wakeWordListening = false;

  JarvisVisualState _visualState = JarvisVisualState.idle;
  String _liveTranscript = '';
  String _responseText = '';
  double _soundLevel = 0.0;
  JarvisIntent? _pendingConfirmIntent;
  int _confirmCountdownSec = 0;

  // Strict single-execution & speech cancellation locks to completely prevent duplicate/cut-off TTS!
  bool _isHandlingCommand = false;
  bool _finalHandledForCurrentSession = false;
  int _sessionGen = 0;
  int _speechRequestId = 0;
  String _lastHandledKey = '';
  DateTime _lastHandledAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _speechInProgress = false;

  Timer? _autoCollapseTimer;
  Timer? _confirmTimer;
  Timer? _wakeRestartTimer;

  JarvisController(
    this.connectionManager, {
    VoiceIntentFallback? fallback,
  }) {
    this.fallback = fallback ?? AgentOllamaVoiceFallback(connectionManager);
    NativeMediaBridge.setNaraTtsDoneCallback(_onNativeSpeechCompleted);
  }

  bool get enabled => _enabled;
  bool get wakeWordEnabled => _wakeWordEnabled;
  double get normX => _normX;
  double get normY => _normY;
  String get localeId => _localeId;
  bool get isEnglish => _localeId.toLowerCase().startsWith('en');

  JarvisVisualState get visualState => _visualState;
  bool get isActive => _visualState != JarvisVisualState.idle;
  String get liveTranscript => _liveTranscript;
  String get responseText => _responseText;
  double get soundLevel => _soundLevel;
  JarvisIntent? get pendingConfirmIntent => _pendingConfirmIntent;
  int get confirmCountdownSec => _confirmCountdownSec;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _enabled = prefs.getBool(_prefEnabledKey) ?? true;
    _wakeWordEnabled = prefs.getBool(_prefWakeWordKey) ?? false;
    _normX = (prefs.getDouble(_prefPosXKey) ?? 0.0).clamp(0.0, 1.0);
    _normY = (prefs.getDouble(_prefPosYKey) ?? 0.84).clamp(0.0, 1.0);
    _localeId = prefs.getString(_prefLocaleKey) ?? 'id_ID';
    notifyListeners();
    if (_enabled && _wakeWordEnabled && _appForeground) {
      _scheduleWakeWordLoop(delayMs: 900);
    }
  }

  void setAppForeground(bool foreground) {
    _appForeground = foreground;
    if (!foreground) {
      _stopWakeWordListening();
      if (_visualState == JarvisVisualState.listening) {
        cancel();
      }
    } else if (_enabled && _wakeWordEnabled && _visualState == JarvisVisualState.idle) {
      _scheduleWakeWordLoop(delayMs: 700);
    }
  }

  Future<void> setEnabled(bool value) async {
    _enabled = value;
    if (!value) {
      _stopWakeWordListening();
      await cancel();
    } else if (_wakeWordEnabled && _appForeground) {
      _scheduleWakeWordLoop(delayMs: 500);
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
    _speechInProgress = false;
    await NativeMediaBridge.stopTtsAudio();
    try {
      await _tts.stop();
    } catch (_) {}
    // Brief settle so Android AudioFocus / MediaPlayer releases cleanly before next utterance
    await Future<void>.delayed(const Duration(milliseconds: 45));
  }

  void _onNativeSpeechCompleted() {
    _speechInProgress = false;
    if (_visualState == JarvisVisualState.speaking ||
        _visualState == JarvisVisualState.success ||
        _visualState == JarvisVisualState.warning) {
      _autoCollapseTimer?.cancel();
      _autoCollapseTimer = Timer(const Duration(milliseconds: 650), _collapseToIdle);
    }
  }

  /// Speaks strictly ONCE using Microsoft Edge Neural TTS (`id-ID-GadisNeural` / `en-GB-SoniaNeural`)
  /// via Windows Agent, falling back cleanly to `flutter_tts` ONLY if offline or unavailable.
  /// Uses [_speechRequestId] so superseded/in-flight requests are always cancelled and NEVER overlap.
  Future<void> _speakOnce(String text, {required int gen, bool enterSpeakingVisual = true}) async {
    final clean = text.trim();
    if (clean.isEmpty || gen != _sessionGen) return;

    final reqId = ++_speechRequestId;
    await _stopAllSpeech();
    if (reqId != _speechRequestId || gen != _sessionGen) return;

    _speechInProgress = true;
    if (enterSpeakingVisual && _visualState != JarvisVisualState.confirming) {
      _visualState = JarvisVisualState.speaking;
      notifyListeners();
    }

    // 1. Prefer Microsoft Edge Neural TTS from Windows Agent
    if (connectionManager.status.isOnline) {
      final deck = DeckService(connectionManager);
      final mp3 = await deck.synthesizeNaraTts(clean, locale: _localeId);
      // Cancel cleanly if a newer speech request started while edge-tts was in flight!
      if (reqId != _speechRequestId || gen != _sessionGen) return;
      if (mp3 != null && mp3.isNotEmpty) {
        final played = await NativeMediaBridge.playTtsAudioBytes(mp3);
        if (reqId != _speechRequestId || gen != _sessionGen) {
          await NativeMediaBridge.stopTtsAudio();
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
    if (reqId != _speechRequestId || gen != _sessionGen) return;
    await _ensureTtsReady();
    if (reqId != _speechRequestId || gen != _sessionGen) return;
    try {
      await _tts.stop();
      await _tts.speak(clean);
      _autoCollapseTimer?.cancel();
      _autoCollapseTimer = Timer(const Duration(seconds: 6), _collapseToIdle);
    } catch (_) {
      _speechInProgress = false;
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
            _scheduleWakeWordLoop(delayMs: 1800);
            return;
          }
          if (_visualState == JarvisVisualState.listening && !_isHandlingCommand) {
            if (_liveTranscript.trim().isNotEmpty) {
              _handleFinalTranscript(_liveTranscript, _sessionGen);
            } else {
              _showResult(
                JarvisVisualState.warning,
                isEnglish ? 'No speech detected.' : 'Tidak ada suara terdeteksi.',
                speak: false,
                gen: _sessionGen,
              );
            }
          }
        },
      );
    } catch (_) {
      _sttInitialized = false;
    }
    return _sttInitialized;
  }

  Future<void> startListening() async {
    if (!_enabled) return;
    _stopWakeWordListening();
    _autoCollapseTimer?.cancel();
    _confirmTimer?.cancel();
    _pendingConfirmIntent = null;
    _isHandlingCommand = false;
    _finalHandledForCurrentSession = false;
    _speechRequestId++;
    final gen = ++_sessionGen;

    HapticFeedback.mediumImpact();
    await _stopAllSpeech();

    final ready = await _ensureSttReady();
    if (gen != _sessionGen) return;
    if (!ready) {
      _showResult(
        JarvisVisualState.warning,
        isEnglish
            ? 'Speech recognition unavailable.'
            : 'Speech-to-Text HP belum siap atau izin mikrofon ditolak.',
        speak: false,
        gen: gen,
      );
      return;
    }

    try {
      await _stt.stop();
    } catch (_) {}

    _visualState = JarvisVisualState.listening;
    _liveTranscript = '';
    _responseText = '';
    _soundLevel = 0.16;
    notifyListeners();

    try {
      await _stt.listen(
        localeId: _localeId,
        listenOptions: SpeechListenOptions(
          partialResults: true,
          cancelOnError: true,
          listenMode: ListenMode.confirmation,
        ),
        listenFor: const Duration(seconds: 12),
        pauseFor: const Duration(milliseconds: 2100),
        onSoundLevelChange: (level) {
          if (gen != _sessionGen || _visualState != JarvisVisualState.listening) return;
          final normalized = ((level + 2.0) / 12.0).clamp(0.08, 1.0);
          if ((normalized - _soundLevel).abs() > 0.025) {
            _soundLevel = normalized;
            notifyListeners();
          }
        },
        onResult: (result) {
          if (gen != _sessionGen || _isHandlingCommand) return;
          _liveTranscript = result.recognizedWords;
          notifyListeners();
          if (result.finalResult) {
            _handleFinalTranscript(result.recognizedWords, gen);
          }
        },
      );
    } catch (_) {
      _showResult(
        JarvisVisualState.warning,
        isEnglish ? 'Failed to start listening.' : 'Gagal mulai mendengarkan.',
        speak: false,
        gen: gen,
      );
    }
  }

  void _onSttStatus(String status) {
    if (_wakeWordListening) {
      if (status == 'done' || status == 'notListening') {
        _wakeWordListening = false;
        if (_enabled && _wakeWordEnabled && _appForeground && _visualState == JarvisVisualState.idle) {
          _scheduleWakeWordLoop(delayMs: 900);
        }
      }
      return;
    }

    if ((status == 'done' || status == 'notListening') &&
        _visualState == JarvisVisualState.listening &&
        !_isHandlingCommand) {
      if (_liveTranscript.trim().isNotEmpty) {
        _handleFinalTranscript(_liveTranscript, _sessionGen);
      } else {
        _collapseToIdle();
      }
    }
  }

  void _scheduleWakeWordLoop({int delayMs = 1000}) {
    _wakeRestartTimer?.cancel();
    if (!_enabled || !_wakeWordEnabled || !_appForeground || _visualState != JarvisVisualState.idle) {
      return;
    }
    _wakeRestartTimer = Timer(Duration(milliseconds: delayMs), _startWakeWordPass);
  }

  Future<void> _startWakeWordPass() async {
    if (!_enabled || !_wakeWordEnabled || !_appForeground || _visualState != JarvisVisualState.idle) {
      return;
    }
    if (_wakeWordListening || _isHandlingCommand) return;

    final ready = await _ensureSttReady();
    if (!ready || !_appForeground || _visualState != JarvisVisualState.idle) return;

    _wakeWordListening = true;
    try {
      await _stt.listen(
        localeId: _localeId,
        listenOptions: SpeechListenOptions(
          partialResults: true,
          cancelOnError: true,
          listenMode: ListenMode.dictation,
        ),
        listenFor: const Duration(seconds: 25),
        pauseFor: const Duration(seconds: 4),
        onResult: (result) {
          if (!_wakeWordListening || !_appForeground || _visualState != JarvisVisualState.idle) return;
          final lower = result.recognizedWords.toLowerCase();
          if (RegExp(r'\bnara\b').hasMatch(lower)) {
            _stopWakeWordListening();
            final afterNara = lower.replaceFirst(RegExp(r'^.*?\bnara\b'), '').trim();
            if (afterNara.length >= 3 && result.finalResult) {
              final gen = ++_sessionGen;
              _visualState = JarvisVisualState.thinking;
              _liveTranscript = result.recognizedWords;
              notifyListeners();
              _handleFinalTranscript(result.recognizedWords, gen);
            } else {
              startListening();
            }
          }
        },
      );
    } catch (_) {
      _wakeWordListening = false;
      _scheduleWakeWordLoop(delayMs: 2500);
    }
  }

  void _stopWakeWordListening() {
    _wakeRestartTimer?.cancel();
    if (_wakeWordListening) {
      _wakeWordListening = false;
      try {
        _stt.cancel();
      } catch (_) {}
    }
  }

  Future<void> stopListeningNow() async {
    if (_visualState != JarvisVisualState.listening) return;
    HapticFeedback.selectionClick();
    try {
      await _stt.stop();
    } catch (_) {}
    if (!_isHandlingCommand) {
      if (_liveTranscript.trim().isNotEmpty) {
        await _handleFinalTranscript(_liveTranscript, _sessionGen);
      } else {
        _collapseToIdle();
      }
    }
  }

  Future<void> cancel() async {
    _sessionGen++;
    _speechRequestId++;
    _autoCollapseTimer?.cancel();
    _confirmTimer?.cancel();
    _pendingConfirmIntent = null;
    _isHandlingCommand = false;
    _finalHandledForCurrentSession = false;
    try {
      await _stt.cancel();
    } catch (_) {}
    await _stopAllSpeech();
    _collapseToIdle();
  }

  Future<void> _handleFinalTranscript(String transcript, int gen) async {
    if (_finalHandledForCurrentSession || _isHandlingCommand || gen != _sessionGen) return;

    final clean = transcript.trim();
    if (clean.isEmpty) {
      _collapseToIdle();
      return;
    }

    // Strict single-fire guard per listening session + rapid callback debounce
    final dedupKey = clean.toLowerCase();
    final now = DateTime.now();
    if (dedupKey == _lastHandledKey && now.difference(_lastHandledAt).inMilliseconds < 1800) {
      return;
    }
    _finalHandledForCurrentSession = true;
    _isHandlingCommand = true;
    _lastHandledKey = dedupKey;
    _lastHandledAt = now;

    try {
      await _stt.stop();
    } catch (_) {}

    // 1. Instant offline local parser first
    var intent = JarvisIntentParser.parseLocal(clean);

    // 2. If local parser missed, SILENTLY query on-demand Ollama (qwen2.5:3b) — NEVER speak error before trying!
    if (!intent.isKnown && fallback.isEnabled) {
      _visualState = JarvisVisualState.thinking;
      _responseText = isEnglish ? 'Nara is thinking...' : 'Nara sedang memproses...';
      notifyListeners();

      final resolved = await fallback.resolve(clean, locale: _localeId);
      if (gen != _sessionGen) {
        _isHandlingCommand = false;
        return;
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
      _showResult(
        JarvisVisualState.warning,
        isEnglish
            ? 'Sorry, I did not catch that command.'
            : 'Maaf, Nara belum menangkap perintahnya.',
        speak: true,
        gen: gen,
      );
      return;
    }

    if (intent.type == JarvisIntentType.chat) {
      final reply = (intent.secondaryTarget?.trim().isNotEmpty == true)
          ? intent.secondaryTarget!.trim()
          : (isEnglish ? 'Nara is ready.' : 'Nara siap membantu.');
      _isHandlingCommand = false;
      _showResult(JarvisVisualState.success, reply, speak: true, gen: gen);
      return;
    }

    if (!connectionManager.status.isOnline) {
      _isHandlingCommand = false;
      _showResult(
        JarvisVisualState.warning,
        isEnglish
            ? 'PC is offline. Connect via USB or LAN first.'
            : 'Laptop sedang offline. Hubungkan via USB atau LAN dulu ya.',
        speak: true,
        gen: gen,
      );
      return;
    }

    // Security Guardrail: heavy commands MUST confirm via Ya / Batal (5s countdown) + voice prompt
    if (intent.requiresConfirmation) {
      _isHandlingCommand = false;
      _enterConfirmationGuardrail(intent, gen);
      return;
    }

    await _executeIntent(intent, gen);
    _isHandlingCommand = false;
  }

  void _enterConfirmationGuardrail(JarvisIntent intent, int gen) {
    HapticFeedback.heavyImpact();
    _pendingConfirmIntent = intent;
    _confirmCountdownSec = 5;
    _visualState = JarvisVisualState.confirming;
    _responseText = intent.confirmationPrompt ?? 'Konfirmasi perintah berat ini?';
    notifyListeners();
    _speakOnce(_responseText, gen: gen, enterSpeakingVisual: false);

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
          speak: true,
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
    await _executeIntent(intent, _sessionGen);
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

  Future<void> _executeIntent(JarvisIntent intent, int gen) async {
    final deck = DeckService(connectionManager);
    try {
      switch (intent.type) {
        case JarvisIntentType.muteMic:
          await deck.toggleMicMute(mute: true, toggle: false);
          _showResult(JarvisVisualState.success, 'Mikrofon dimatikan.', gen: gen);
          break;

        case JarvisIntentType.unmuteMic:
          await deck.toggleMicMute(mute: false, toggle: false);
          _showResult(JarvisVisualState.success, 'Mikrofon diaktifkan.', gen: gen);
          break;

        case JarvisIntentType.toggleMic:
          final muted = await deck.toggleMicMute(toggle: true);
          _showResult(JarvisVisualState.success, muted ? 'Mikrofon dimatikan.' : 'Mikrofon diaktifkan.', gen: gen);
          break;

        case JarvisIntentType.setVolume:
          final pct = (intent.numberValue ?? 50).clamp(0, 100);
          await deck.setMasterAudio(volumePercent: pct, mute: pct == 0 ? true : false);
          _showResult(JarvisVisualState.success, 'Volume diatur ke $pct persen.', gen: gen);
          break;

        case JarvisIntentType.volumeUp:
          final snap = await deck.getAudioSnapshot();
          final next = (snap.masterVolumePercent + 10).clamp(0, 100);
          await deck.setMasterAudio(volumePercent: next, mute: false);
          _showResult(JarvisVisualState.success, 'Volume dinaikkan ke $next persen.', gen: gen);
          break;

        case JarvisIntentType.volumeDown:
          final snap = await deck.getAudioSnapshot();
          final next = (snap.masterVolumePercent - 10).clamp(0, 100);
          await deck.setMasterAudio(volumePercent: next, mute: next == 0 ? true : false);
          _showResult(JarvisVisualState.success, 'Volume diturunkan ke $next persen.', gen: gen);
          break;

        case JarvisIntentType.lockPc:
          await deck.sendPowerAction('lock');
          _showResult(JarvisVisualState.success, 'Laptop dikunci.', gen: gen);
          break;

        case JarvisIntentType.sleepPc:
          await deck.sendPowerAction('sleep');
          _showResult(JarvisVisualState.success, 'Menidurkan laptop ke mode Sleep.', gen: gen);
          break;

        case JarvisIntentType.shutdownPc:
          await deck.sendPowerAction('shutdown');
          _showResult(JarvisVisualState.success, 'Mematikan laptop sekarang.', gen: gen);
          break;

        case JarvisIntentType.restartPc:
          await deck.sendPowerAction('restart');
          _showResult(JarvisVisualState.success, 'Merestart laptop sekarang.', gen: gen);
          break;

        case JarvisIntentType.screenshot:
          final clip = ClipDropService(connectionManager);
          final bytes = await clip.captureScreenshot();
          await NativeMediaBridge.saveJpegToGallery(
            bytes: bytes,
            fileName: 'CoreDeck_Nara_${DateTime.now().millisecondsSinceEpoch}.jpg',
          );
          _showResult(JarvisVisualState.success, 'Screenshot disimpan ke galeri.', gen: gen);
          break;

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
          _showResult(
            JarvisVisualState.success,
            isEnglish
                ? 'All screens captured and saved to ClipDrop.'
                : 'Screenshot semua layar disimpan ke ClipDrop.',
            gen: gen,
          );
          break;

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
          _showResult(JarvisVisualState.success, '${profile.name} diaktifkan.', gen: gen);
          break;

        case JarvisIntentType.mediaPlayPause:
          deck.sendKeyboardCombo(const ['MEDIA_PLAY_PAUSE']);
          _showResult(JarvisVisualState.success, 'Media diputar atau dijeda.', gen: gen);
          break;

        case JarvisIntentType.mediaNext:
          deck.sendKeyboardCombo(const ['MEDIA_NEXT']);
          _showResult(JarvisVisualState.success, 'Lagu berikutnya.', gen: gen);
          break;

        case JarvisIntentType.mediaPrev:
          deck.sendKeyboardCombo(const ['MEDIA_PREV']);
          _showResult(JarvisVisualState.success, 'Lagu sebelumnya.', gen: gen);
          break;

        case JarvisIntentType.switchMonitor:
          final idx = (intent.numberValue ?? 0).clamp(0, 1);
          monitorSwitchRequest.value = idx;
          deck.sendKeyboardCombo(['WIN', 'SHIFT', idx == 0 ? 'LEFT' : 'RIGHT']);
          _showResult(JarvisVisualState.success, 'Pindah ke Monitor ${idx + 1}.', gen: gen);
          break;

        case JarvisIntentType.openApp:
        case JarvisIntentType.focusApp:
        case JarvisIntentType.closeApp:
          final act = switch (intent.type) {
            JarvisIntentType.closeApp => 'close',
            JarvisIntentType.focusApp => 'focus',
            _ => 'open',
          };
          final res = await deck.executeAppAction(intent.target ?? '', action: act);
          _showResult(
            res.ok ? JarvisVisualState.success : JarvisVisualState.warning,
            res.message,
            gen: gen,
          );
          break;

        case JarvisIntentType.webSearch:
          final res = await deck.openWebSearch(
            intent.secondaryTarget ?? '',
            engine: intent.target ?? 'google',
          );
          _showResult(
            res.ok ? JarvisVisualState.success : JarvisVisualState.warning,
            res.message,
            gen: gen,
          );
          break;

        case JarvisIntentType.discordSearchGuild:
          final q = intent.target ?? '';
          onOpenDiscordSheet?.call(q);
          _showResult(JarvisVisualState.success, 'Mencari server Discord $q.', gen: gen);
          break;

        case JarvisIntentType.discordJoinVoice:
          final res = await deck.selectDiscordVoice(
            guildQuery: intent.target,
            channelQuery: intent.secondaryTarget,
          );
          _showResult(
            res.ok ? JarvisVisualState.success : JarvisVisualState.warning,
            res.message,
            gen: gen,
          );
          break;

        case JarvisIntentType.discordLeaveVoice:
          final res = await deck.selectDiscordVoice(disconnect: true);
          _showResult(
            res.ok ? JarvisVisualState.success : JarvisVisualState.warning,
            res.message,
            gen: gen,
          );
          break;

        case JarvisIntentType.chat:
          _showResult(JarvisVisualState.success, intent.secondaryTarget ?? 'Nara siap.', gen: gen);
          break;

        case JarvisIntentType.unknown:
          _showResult(JarvisVisualState.warning, 'Maaf, Nara belum menangkap perintahnya.', gen: gen);
          break;
      }
    } catch (e) {
      _showResult(
        JarvisVisualState.warning,
        'Gagal menjalankan perintah: ${e.toString().replaceFirst("Exception: ", "")}',
        speak: true,
        gen: gen,
      );
    }
  }

  void _showResult(
    JarvisVisualState state,
    String message, {
    bool speak = true,
    required int gen,
    int autoHideMs = 2600,
  }) {
    if (gen != _sessionGen) return;
    HapticFeedback.lightImpact();
    _visualState = state;
    _responseText = message;
    _soundLevel = 0.0;
    notifyListeners();
    if (speak) {
      _speakOnce(message, gen: gen, enterSpeakingVisual: state == JarvisVisualState.success);
    } else {
      _autoCollapseTimer?.cancel();
      _autoCollapseTimer = Timer(Duration(milliseconds: autoHideMs), _collapseToIdle);
    }
  }

  void _collapseToIdle() {
    _autoCollapseTimer?.cancel();
    _confirmTimer?.cancel();
    _visualState = JarvisVisualState.idle;
    _liveTranscript = '';
    _responseText = '';
    _pendingConfirmIntent = null;
    _soundLevel = 0.0;
    notifyListeners();
    if (_enabled && _wakeWordEnabled && _appForeground && !_speechInProgress) {
      _scheduleWakeWordLoop(delayMs: 800);
    }
  }

  @override
  void dispose() {
    NativeMediaBridge.setNaraTtsDoneCallback(null);
    _autoCollapseTimer?.cancel();
    _confirmTimer?.cancel();
    _wakeRestartTimer?.cancel();
    monitorSwitchRequest.dispose();
    activeVideoBounds.dispose();
    latestClipDropScreenshot.dispose();
    try {
      _stt.cancel();
      _tts.stop();
    } catch (_) {}
    NativeMediaBridge.stopTtsAudio();
    super.dispose();
  }
}
