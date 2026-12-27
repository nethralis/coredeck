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
  confirming,
  success,
  warning,
}

/// Manages Jarvis STT (`speech_to_text`), calm TTS (`flutter_tts`), offline intent parsing,
/// heavy-command confirmation guardrail (5s countdown), and floating orb persistence.
/// Lazily initializes STT/TTS only when first activated so idle CPU/RAM overhead is zero.
class JarvisController extends ChangeNotifier {
  static const _prefEnabledKey = 'coredeck_jarvis_enabled_v1';
  static const _prefPosXKey = 'coredeck_jarvis_pos_x_v1';
  static const _prefPosYKey = 'coredeck_jarvis_pos_y_v1';
  static const _prefLocaleKey = 'coredeck_jarvis_locale_v1';

  final ConnectionManager connectionManager;
  final VoiceIntentFallback fallback;

  final SpeechToText _stt = SpeechToText();
  final FlutterTts _tts = FlutterTts();

  /// Fires when Jarvis asks to switch 2nd Monitor display (0 = Mon 1, 1 = Mon 2).
  final ValueNotifier<int?> monitorSwitchRequest = ValueNotifier<int?>(null);

  /// Optional callback wired from MaterialApp to open Discord sheet with fuzzy search.
  void Function(String? guildQuery)? onOpenDiscordSheet;

  bool _enabled = true;
  double _normX = 0.0; // Default left edge (opposite Quick Access on right edge)
  double _normY = 0.84;
  String _localeId = 'id_ID';

  bool _sttInitialized = false;
  bool _ttsInitialized = false;

  JarvisVisualState _visualState = JarvisVisualState.idle;
  String _liveTranscript = '';
  String _responseText = '';
  double _soundLevel = 0.0; // Normalized 0.0 .. 1.0 for reactive waveform
  JarvisIntent? _pendingConfirmIntent;
  int _confirmCountdownSec = 0;

  Timer? _autoCollapseTimer;
  Timer? _confirmTimer;
  bool _processingFinal = false;

  JarvisController(
    this.connectionManager, {
    this.fallback = const NoOpVoiceIntentFallback(),
  });

  bool get enabled => _enabled;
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
    _normX = (prefs.getDouble(_prefPosXKey) ?? 0.0).clamp(0.0, 1.0);
    _normY = (prefs.getDouble(_prefPosYKey) ?? 0.84).clamp(0.0, 1.0);
    _localeId = prefs.getString(_prefLocaleKey) ?? 'id_ID';
    notifyListeners();
  }

  Future<void> setEnabled(bool value) async {
    _enabled = value;
    if (!value) {
      await cancel();
    }
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefEnabledKey, value);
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
      await _tts.setPitch(0.90); // Calm, slightly deeper Jarvis cadence
      await _tts.setSpeechRate(0.49);
      await _tts.setVolume(1.0);
      await _configureTtsLanguage();
    } catch (_) {}
  }

  Future<void> _configureTtsLanguage() async {
    try {
      await _tts.setLanguage(isEnglish ? 'en-US' : 'id-ID');
    } catch (_) {}
  }

  Future<void> _speak(String text) async {
    if (text.trim().isEmpty) return;
    await _ensureTtsReady();
    try {
      await _tts.stop();
      await _tts.speak(text);
    } catch (_) {}
  }

  Future<void> startListening() async {
    if (!_enabled) return;
    _autoCollapseTimer?.cancel();
    _confirmTimer?.cancel();
    _pendingConfirmIntent = null;
    _processingFinal = false;

    HapticFeedback.mediumImpact();
    try {
      await _tts.stop();
    } catch (_) {}

    if (!_sttInitialized) {
      try {
        _sttInitialized = await _stt.initialize(
          onStatus: _onSttStatus,
          onError: (err) {
            if (_visualState == JarvisVisualState.listening && !_processingFinal) {
              if (_liveTranscript.trim().isNotEmpty) {
                _handleFinalTranscript(_liveTranscript);
              } else {
                _showResult(
                  JarvisVisualState.warning,
                  isEnglish ? 'I did not catch that.' : 'Tidak ada suara terdeteksi.',
                  speak: false,
                );
              }
            }
          },
        );
      } catch (_) {
        _sttInitialized = false;
      }
    }

    if (!_sttInitialized) {
      _showResult(
        JarvisVisualState.warning,
        isEnglish
            ? 'Microphone speech recognition is unavailable.'
            : 'Speech-to-Text HP belum siap atau izin mikrofon ditolak.',
        speak: false,
      );
      return;
    }

    _visualState = JarvisVisualState.listening;
    _liveTranscript = '';
    _responseText = '';
    _soundLevel = 0.15;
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
        pauseFor: const Duration(milliseconds: 2200),
        onSoundLevelChange: (level) {
          // Android soundLevel typically ranges around -2 .. +10 dB
          final normalized = ((level + 2.0) / 12.0).clamp(0.08, 1.0);
          if ((normalized - _soundLevel).abs() > 0.03) {
            _soundLevel = normalized;
            notifyListeners();
          }
        },
        onResult: (result) {
          _liveTranscript = result.recognizedWords;
          notifyListeners();
          if (result.finalResult && !_processingFinal) {
            _handleFinalTranscript(result.recognizedWords);
          }
        },
      );
    } catch (_) {
      _showResult(
        JarvisVisualState.warning,
        isEnglish ? 'Failed to start listening.' : 'Gagal mulai mendengarkan.',
        speak: false,
      );
    }
  }

  void _onSttStatus(String status) {
    if ((status == 'done' || status == 'notListening') &&
        _visualState == JarvisVisualState.listening &&
        !_processingFinal) {
      if (_liveTranscript.trim().isNotEmpty) {
        _handleFinalTranscript(_liveTranscript);
      } else {
        _collapseToIdle();
      }
    }
  }

  Future<void> stopListeningNow() async {
    if (_visualState != JarvisVisualState.listening) return;
    HapticFeedback.selectionClick();
    try {
      await _stt.stop();
    } catch (_) {}
    if (!_processingFinal) {
      if (_liveTranscript.trim().isNotEmpty) {
        await _handleFinalTranscript(_liveTranscript);
      } else {
        _collapseToIdle();
      }
    }
  }

  Future<void> cancel() async {
    _autoCollapseTimer?.cancel();
    _confirmTimer?.cancel();
    _pendingConfirmIntent = null;
    _processingFinal = false;
    try {
      await _stt.cancel();
    } catch (_) {}
    try {
      await _tts.stop();
    } catch (_) {}
    _collapseToIdle();
  }

  Future<void> _handleFinalTranscript(String transcript) async {
    if (_processingFinal) return;
    _processingFinal = true;

    try {
      await _stt.stop();
    } catch (_) {}

    final clean = transcript.trim();
    if (clean.isEmpty) {
      _processingFinal = false;
      _collapseToIdle();
      return;
    }

    final intent = await JarvisIntentParser.resolve(
      clean,
      fallback: fallback,
      locale: _localeId,
    );

    if (!intent.isKnown) {
      _processingFinal = false;
      _showResult(
        JarvisVisualState.warning,
        isEnglish
            ? 'Command not recognized yet.'
            : 'Perintah belum dikenali.',
        speak: true,
      );
      return;
    }

    if (!connectionManager.status.isOnline) {
      _processingFinal = false;
      _showResult(
        JarvisVisualState.warning,
        isEnglish
            ? 'PC is offline. Connect via USB or LAN first.'
            : 'PC sedang offline. Hubungkan lewat USB atau LAN dulu.',
        speak: true,
      );
      return;
    }

    // Security Guardrail: heavy commands MUST confirm via Ya / Batal (5s countdown) + voice prompt
    if (intent.requiresConfirmation) {
      _processingFinal = false;
      _enterConfirmationGuardrail(intent);
      return;
    }

    await _executeIntent(intent);
    _processingFinal = false;
  }

  void _enterConfirmationGuardrail(JarvisIntent intent) {
    HapticFeedback.heavyImpact();
    _pendingConfirmIntent = intent;
    _confirmCountdownSec = 5;
    _visualState = JarvisVisualState.confirming;
    _responseText = intent.confirmationPrompt ?? 'Konfirmasi perintah berat ini?';
    notifyListeners();
    _speak(_responseText);

    _confirmTimer?.cancel();
    _confirmTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      _confirmCountdownSec--;
      if (_confirmCountdownSec <= 0) {
        timer.cancel();
        _pendingConfirmIntent = null;
        _showResult(
          JarvisVisualState.warning,
          isEnglish ? 'Cancelled.' : 'Dibatalkan.',
          speak: true,
          autoHideMs: 1800,
        );
      } else {
        notifyListeners();
      }
    });
  }

  Future<void> confirmPendingCommand() async {
    final intent = _pendingConfirmIntent;
    if (intent == null) return;
    _confirmTimer?.cancel();
    _pendingConfirmIntent = null;
    HapticFeedback.mediumImpact();
    await _executeIntent(intent);
  }

  void cancelPendingCommand() {
    _confirmTimer?.cancel();
    _pendingConfirmIntent = null;
    HapticFeedback.selectionClick();
    _showResult(
      JarvisVisualState.warning,
      isEnglish ? 'Command cancelled.' : 'Perintah dibatalkan.',
      speak: true,
      autoHideMs: 1600,
    );
  }

  Future<void> _executeIntent(JarvisIntent intent) async {
    final deck = DeckService(connectionManager);
    try {
      switch (intent.type) {
        case JarvisIntentType.muteMic:
          await deck.toggleMicMute(mute: true, toggle: false);
          _showResult(JarvisVisualState.success, 'Mikrofon dimatikan.');
          break;

        case JarvisIntentType.unmuteMic:
          await deck.toggleMicMute(mute: false, toggle: false);
          _showResult(JarvisVisualState.success, 'Mikrofon diaktifkan.');
          break;

        case JarvisIntentType.toggleMic:
          final muted = await deck.toggleMicMute(toggle: true);
          _showResult(JarvisVisualState.success, muted ? 'Mikrofon dimatikan.' : 'Mikrofon diaktifkan.');
          break;

        case JarvisIntentType.setVolume:
          final pct = (intent.numberValue ?? 50).clamp(0, 100);
          await deck.setMasterAudio(volumePercent: pct, mute: pct == 0 ? true : false);
          _showResult(JarvisVisualState.success, 'Volume diatur ke $pct persen.');
          break;

        case JarvisIntentType.volumeUp:
          final snap = await deck.getAudioSnapshot();
          final next = (snap.masterVolumePercent + 10).clamp(0, 100);
          await deck.setMasterAudio(volumePercent: next, mute: false);
          _showResult(JarvisVisualState.success, 'Volume dinaikkan ke $next persen.');
          break;

        case JarvisIntentType.volumeDown:
          final snap = await deck.getAudioSnapshot();
          final next = (snap.masterVolumePercent - 10).clamp(0, 100);
          await deck.setMasterAudio(volumePercent: next, mute: next == 0 ? true : false);
          _showResult(JarvisVisualState.success, 'Volume diturunkan ke $next persen.');
          break;

        case JarvisIntentType.lockPc:
          await deck.sendPowerAction('lock');
          _showResult(JarvisVisualState.success, 'Laptop dikunci.');
          break;

        case JarvisIntentType.sleepPc:
          await deck.sendPowerAction('sleep');
          _showResult(JarvisVisualState.success, 'Menidurkan laptop ke mode Sleep.');
          break;

        case JarvisIntentType.shutdownPc:
          await deck.sendPowerAction('shutdown');
          _showResult(JarvisVisualState.success, 'Mematikan laptop.');
          break;

        case JarvisIntentType.restartPc:
          await deck.sendPowerAction('restart');
          _showResult(JarvisVisualState.success, 'Merestart laptop.');
          break;

        case JarvisIntentType.screenshot:
          final clip = ClipDropService(connectionManager);
          final bytes = await clip.captureScreenshot();
          await NativeMediaBridge.saveJpegToGallery(
            bytes: bytes,
            fileName: 'CoreDeck_Jarvis_${DateTime.now().millisecondsSinceEpoch}.jpg',
          );
          _showResult(JarvisVisualState.success, 'Screenshot disimpan ke galeri.');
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
          _showResult(JarvisVisualState.success, '${profile.name} diaktifkan.');
          break;

        case JarvisIntentType.mediaPlayPause:
          deck.sendKeyboardCombo(const ['MEDIA_PLAY_PAUSE']);
          _showResult(JarvisVisualState.success, 'Media play atau pause.');
          break;

        case JarvisIntentType.mediaNext:
          deck.sendKeyboardCombo(const ['MEDIA_NEXT']);
          _showResult(JarvisVisualState.success, 'Lagu berikutnya.');
          break;

        case JarvisIntentType.mediaPrev:
          deck.sendKeyboardCombo(const ['MEDIA_PREV']);
          _showResult(JarvisVisualState.success, 'Lagu sebelumnya.');
          break;

        case JarvisIntentType.switchMonitor:
          final idx = (intent.numberValue ?? 0).clamp(0, 1);
          monitorSwitchRequest.value = idx;
          // Also move active window to that side for convenience
          deck.sendKeyboardCombo(['WIN', 'SHIFT', idx == 0 ? 'LEFT' : 'RIGHT']);
          _showResult(JarvisVisualState.success, 'Pindah ke Monitor ${idx + 1}.');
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
          );
          break;

        case JarvisIntentType.discordSearchGuild:
          final q = intent.target ?? '';
          onOpenDiscordSheet?.call(q);
          _showResult(JarvisVisualState.success, 'Mencari server Discord $q.');
          break;

        case JarvisIntentType.discordJoinVoice:
          final res = await deck.selectDiscordVoice(
            guildQuery: intent.target,
            channelQuery: intent.secondaryTarget,
          );
          _showResult(
            res.ok ? JarvisVisualState.success : JarvisVisualState.warning,
            res.message,
          );
          break;

        case JarvisIntentType.discordLeaveVoice:
          final res = await deck.selectDiscordVoice(disconnect: true);
          _showResult(
            res.ok ? JarvisVisualState.success : JarvisVisualState.warning,
            res.message,
          );
          break;

        case JarvisIntentType.unknown:
          _showResult(JarvisVisualState.warning, 'Perintah belum dikenali.');
          break;
      }
    } catch (e) {
      _showResult(
        JarvisVisualState.warning,
        'Gagal menjalankan perintah: ${e.toString().replaceFirst("Exception: ", "")}',
        speak: true,
      );
    }
  }

  void _showResult(
    JarvisVisualState state,
    String message, {
    bool speak = true,
    int autoHideMs = 2600,
  }) {
    HapticFeedback.lightImpact();
    _visualState = state;
    _responseText = message;
    _soundLevel = 0.0;
    notifyListeners();
    if (speak) {
      _speak(message);
    }
    _autoCollapseTimer?.cancel();
    _autoCollapseTimer = Timer(Duration(milliseconds: autoHideMs), _collapseToIdle);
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
  }

  @override
  void dispose() {
    _autoCollapseTimer?.cancel();
    _confirmTimer?.cancel();
    monitorSwitchRequest.dispose();
    try {
      _stt.cancel();
      _tts.stop();
    } catch (_) {}
    super.dispose();
  }
}
