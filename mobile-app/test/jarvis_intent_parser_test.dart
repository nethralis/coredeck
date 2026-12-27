import 'package:coredeck_mobile/core/jarvis_intent_parser.dart';
import 'package:flutter_test/flutter_test.dart';

class _MockLlmFallback implements VoiceIntentFallback {
  int callCount = 0;

  @override
  bool get isEnabled => true;

  @override
  String get providerName => 'mock_ollama';

  @override
  Future<JarvisIntent?> resolve(String transcript, {String locale = 'id_ID'}) async {
    callCount++;
    return JarvisIntent(
      type: JarvisIntentType.openApp,
      rawTranscript: transcript,
      target: 'spotify',
    );
  }
}

void main() {
  test('JarvisIntentParser parses CoreDeck controls in Indonesian and English', () {
    expect(JarvisIntentParser.parseLocal('mute mic').type, JarvisIntentType.muteMic);
    expect(JarvisIntentParser.parseLocal('nyalakan mikrofon').type, JarvisIntentType.unmuteMic);

    final vol = JarvisIntentParser.parseLocal('Jarvis volume 65%');
    expect(vol.type, JarvisIntentType.setVolume);
    expect(vol.numberValue, 65);

    expect(JarvisIntentParser.parseLocal('volume naik').type, JarvisIntentType.volumeUp);
    expect(JarvisIntentParser.parseLocal('volume down').type, JarvisIntentType.volumeDown);
    expect(JarvisIntentParser.parseLocal('kunci laptop').type, JarvisIntentType.lockPc);
    expect(JarvisIntentParser.parseLocal('ambil screenshot').type, JarvisIntentType.screenshot);

    final prof = JarvisIntentParser.parseLocal('aktifkan mode gaming');
    expect(prof.type, JarvisIntentType.applyProfile);
    expect(prof.target, 'gaming');

    final mon = JarvisIntentParser.parseLocal('pindah ke monitor 2');
    expect(mon.type, JarvisIntentType.switchMonitor);
    expect(mon.numberValue, 1);

    expect(JarvisIntentParser.parseLocal('next song').type, JarvisIntentType.mediaNext);
    expect(JarvisIntentParser.parseLocal('pause musik').type, JarvisIntentType.mediaPlayPause);
  });

  test('JarvisIntentParser enforces confirmation guardrail on heavy power commands', () {
    for (final phrase in const ['matikan laptop', 'shutdown pc', 'restart laptop', 'sleep pc']) {
      final intent = JarvisIntentParser.parseLocal(phrase);
      expect(intent.isKnown, isTrue, reason: phrase);
      expect(intent.requiresConfirmation, isTrue, reason: phrase);
      expect(intent.confirmationPrompt, isNotEmpty);
    }
  });

  test('JarvisIntentParser parses whitelisted apps, safe search, and Discord commands', () {
    final openApp = JarvisIntentParser.parseLocal('buka VS Code');
    expect(openApp.type, JarvisIntentType.openApp);
    expect(openApp.target, 'vscode');

    final closeApp = JarvisIntentParser.parseLocal('tutup Chrome');
    expect(closeApp.type, JarvisIntentType.closeApp);
    expect(closeApp.target, 'chrome');

    final yt = JarvisIntentParser.parseLocal('cari lofi coding di YouTube');
    expect(yt.type, JarvisIntentType.webSearch);
    expect(yt.target, 'youtube');
    expect(yt.secondaryTarget, 'lofi coding');

    final google = JarvisIntentParser.parseLocal('cari cuaca jakarta di Google');
    expect(google.type, JarvisIntentType.webSearch);
    expect(google.target, 'google');
    expect(google.secondaryTarget, 'cuaca jakarta');

    final dcGuild = JarvisIntentParser.parseLocal('cari server mabar squad');
    expect(dcGuild.type, JarvisIntentType.discordSearchGuild);
    expect(dcGuild.target, 'mabar squad');

    final dcJoin = JarvisIntentParser.parseLocal('masuk voice valorant di server mabar');
    expect(dcJoin.type, JarvisIntentType.discordJoinVoice);
    expect(dcJoin.target, 'mabar');
    expect(dcJoin.secondaryTarget, 'valorant');

    expect(JarvisIntentParser.parseLocal('keluar voice').type, JarvisIntentType.discordLeaveVoice);
  });

  test('VoiceIntentFallback defaults to disabled no-op and only runs on unknown intents when enabled', () async {
    const defaultFallback = NoOpVoiceIntentFallback();
    expect(defaultFallback.isEnabled, isFalse);

    final unknownNoOp = await JarvisIntentParser.resolve('ceritakan lelucon random');
    expect(unknownNoOp.type, JarvisIntentType.unknown);

    final mock = _MockLlmFallback();
    // Known local command must NOT call LLM fallback
    final localKnown = await JarvisIntentParser.resolve('mute mic', fallback: mock);
    expect(localKnown.type, JarvisIntentType.muteMic);
    expect(mock.callCount, 0);

    // Unknown command delegates to enabled fallback
    final viaFallback = await JarvisIntentParser.resolve('putarin lagu santai buat belajar', fallback: mock);
    expect(viaFallback.type, JarvisIntentType.openApp);
    expect(viaFallback.target, 'spotify');
    expect(mock.callCount, 1);
  });

  test('JarvisIntentParser supports Nara wake word and safe Ollama JSON mapping with guardrails', () {
    final naraVol = JarvisIntentParser.parseLocal('Hey Nara volume 40%');
    expect(naraVol.type, JarvisIntentType.setVolume);
    expect(naraVol.numberValue, 40);

    final ollamaShutdown = JarvisIntentParser.fromOllamaJson('matikan komputer dong', {
      'ok': true,
      'intent': 'shutdownPc',
    });
    expect(ollamaShutdown, isNotNull);
    expect(ollamaShutdown!.type, JarvisIntentType.shutdownPc);
    expect(ollamaShutdown.requiresConfirmation, isTrue);

    final ollamaChat = JarvisIntentParser.fromOllamaJson('hai nara apa kabar', {
      'ok': true,
      'intent': 'chat',
      'reply': 'Halo, Nara siap membantu.',
    });
    expect(ollamaChat, isNotNull);
    expect(ollamaChat!.type, JarvisIntentType.chat);
    expect(ollamaChat.secondaryTarget, 'Halo, Nara siap membantu.');
  });
}
