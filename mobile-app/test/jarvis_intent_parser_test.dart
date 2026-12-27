import 'package:coredeck_mobile/core/jarvis_intent_parser.dart';
import 'package:flutter_test/flutter_test.dart';

class _MockLlmFallback implements VoiceIntentFallback {
  int callCount = 0;

  @override
  bool get isEnabled => true;

  @override
  String get providerName => 'mock_nara_cloud';

  @override
  Future<JarvisIntent?> resolve(
    String transcript, {
    String locale = 'id_ID',
    List<Map<String, String>> history = const [],
  }) async {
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

  test('JarvisIntentParser separates closeTab from closeApp and Helium from Chrome', () {
    for (final phrase in const [
      'tutup tab',
      'tutup tab ini',
      'close tab',
      'close the tab',
      'close this tab',
      'tutup tab chrome',
      'tutup tab helium',
    ]) {
      final intent = JarvisIntentParser.parseLocal(phrase);
      expect(intent.type, JarvisIntentType.closeTab, reason: phrase);
      expect(intent.type, isNot(JarvisIntentType.closeApp), reason: phrase);
    }

    final closeChrome = JarvisIntentParser.parseLocal('tutup Chrome');
    expect(closeChrome.type, JarvisIntentType.closeApp);
    expect(closeChrome.target, 'chrome');

    final openHelium = JarvisIntentParser.parseLocal('buka Helium');
    expect(openHelium.type, JarvisIntentType.openApp);
    expect(openHelium.target, 'helium');

    final openHeliumBrowser = JarvisIntentParser.parseLocal('open helium browser');
    expect(openHeliumBrowser.type, JarvisIntentType.openApp);
    expect(openHeliumBrowser.target, 'helium');

    final closeHelium = JarvisIntentParser.parseLocal('tutup Helium');
    expect(closeHelium.type, JarvisIntentType.closeApp);
    expect(closeHelium.target, 'helium');

    final openChrome = JarvisIntentParser.parseLocal('buka Chrome');
    expect(openChrome.type, JarvisIntentType.openApp);
    expect(openChrome.target, 'chrome');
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

    // Explicit multi-step natural command defers to cloud AI resolver
    final chained = JarvisIntentParser.parseLocal('buka helium lalu cari lofi di youtube lalu tutup tab');
    expect(chained.type, JarvisIntentType.unknown);
  });

  test('JarvisIntentParser supports Nara wake word, multi-step actions[], and heavy guardrails', () {
    final naraVol = JarvisIntentParser.parseLocal('Hey Nara volume 40%');
    expect(naraVol.type, JarvisIntentType.setVolume);
    expect(naraVol.numberValue, 40);

    final multi = JarvisIntentParser.fromNaraJson(
      'buka helium lalu cari lofi di youtube lalu tutup tab',
      {
        'ok': true,
        'intent': 'openApp',
        'target': 'helium',
        'reply': 'Membuka Helium, mencari lofi di YouTube, lalu menutup tab.',
        'actions': [
          {'intent': 'openApp', 'target': 'helium browser'},
          {'intent': 'webSearch', 'target': 'youtube', 'secondaryTarget': 'lofi'},
          {'intent': 'closeTab'},
        ],
      },
    );
    expect(multi, isNotNull);
    expect(multi!.isMultiStep, isTrue);
    expect(multi.actions.length, 3);
    expect(multi.actions[0].type, JarvisIntentType.openApp);
    expect(multi.actions[0].target, 'helium');
    expect(multi.actions[1].type, JarvisIntentType.webSearch);
    expect(multi.actions[1].target, 'youtube');
    expect(multi.actions[1].secondaryTarget, 'lofi');
    expect(multi.actions[2].type, JarvisIntentType.closeTab);
    expect(multi.requiresConfirmation, isFalse);
    expect(multi.reply, contains('Helium'));

    // Multi-step chain containing a heavy command MUST still enforce confirmation guardrail!
    final multiHeavy = JarvisIntentParser.fromNaraJson(
      'tutup tab lalu matikan laptop',
      {
        'ok': true,
        'intent': 'closeTab',
        'actions': [
          {'intent': 'closeTab'},
          {'intent': 'shutdownPc'},
        ],
      },
    );
    expect(multiHeavy, isNotNull);
    expect(multiHeavy!.actions.length, 2);
    expect(multiHeavy.requiresConfirmation, isTrue);
    expect(multiHeavy.confirmationPrompt, isNotEmpty);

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

  test('JarvisIntentParser never hijacks contextual/vision sentences and maps clickOnScreen', () {
    for (final phrase in const [
      'play the second video',
      'play first video on youtube',
      'click subscribe',
      'pencet tombol skip iklan',
      'open YouTube and play the second video',
      'buka chrome cari berita hari ini',
    ]) {
      final local = JarvisIntentParser.parseLocal(phrase);
      expect(local.type, JarvisIntentType.unknown, reason: 'Must defer "$phrase" to Gemini Flash');
    }

    // Exact short media commands still work offline instantaneously
    expect(JarvisIntentParser.parseLocal('play').type, JarvisIntentType.mediaPlayPause);
    expect(JarvisIntentParser.parseLocal('pause').type, JarvisIntentType.mediaPlayPause);
    expect(JarvisIntentParser.parseLocal('next').type, JarvisIntentType.mediaNext);

    final vision = JarvisIntentParser.fromNaraJson(
      'play the second video',
      {
        'ok': true,
        'intent': 'clickOnScreen',
        'target': 'the second video thumbnail',
        'numberValue': 0,
        'reply': 'Oke, mengklik video kedua.',
        'actions': [
          {'intent': 'clickOnScreen', 'target': 'the second video thumbnail', 'numberValue': 0},
        ],
      },
    );
    expect(vision, isNotNull);
    expect(vision!.type, JarvisIntentType.clickOnScreen);
    expect(vision.target, 'the second video thumbnail');
    expect(vision.numberValue, 0);
  });

  test('JarvisIntentParser parses universal scan, instant SendInput scroll, and adaptive scroll sensitivity', () {
    expect(JarvisIntentParser.parseLocal('scan').type, JarvisIntentType.scanScreen);
    expect(JarvisIntentParser.parseLocal('scan layar').type, JarvisIntentType.scanScreen);
    expect(JarvisIntentParser.parseLocal('scroll bawah').type, JarvisIntentType.scrollDown);
    expect(JarvisIntentParser.parseLocal('scroll up').type, JarvisIntentType.scrollUp);
    expect(JarvisIntentParser.parseLocal('scroll kiri').type, JarvisIntentType.scrollLeft);
    expect(JarvisIntentParser.parseLocal('scroll kanan').type, JarvisIntentType.scrollRight);
    expect(JarvisIntentParser.parseLocal('kurang jauh').type, JarvisIntentType.scrollSensitivityUp);
    expect(JarvisIntentParser.parseLocal('naikin sensitivitas scroll').type, JarvisIntentType.scrollSensitivityUp);
    expect(JarvisIntentParser.parseLocal('kecepetan').type, JarvisIntentType.scrollSensitivityDown);
    expect(JarvisIntentParser.parseLocal('turunin sensitivitas scroll').type, JarvisIntentType.scrollSensitivityDown);
  });
}
