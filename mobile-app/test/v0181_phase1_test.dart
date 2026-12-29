import 'package:coredeck_mobile/core/connection_manager.dart';
import 'package:coredeck_mobile/core/jarvis_controller.dart';
import 'package:coredeck_mobile/core/jarvis_intent_parser.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CoreDeck v0.18.1 Phase 1 — Deterministic Fast-Path & Badge Sync', () {
    test('Speaker HP / audio routing maps to setAudioOutput (never mute)', () {
      for (final phrase in [
        'pindah ke speaker HP',
        'audio HP',
        'suara ke HP',
        'Nara pindah ke speaker HP',
      ]) {
        final intent = JarvisIntentParser.parseLocal(phrase);
        expect(intent.type, JarvisIntentType.setAudioOutput, reason: 'phrase=$phrase');
        expect(intent.target, 'phone', reason: 'phrase=$phrase');
      }

      expect(JarvisIntentParser.parseLocal('speaker PC').target, 'pc');
      expect(JarvisIntentParser.parseLocal('audio PC').target, 'pc');
      expect(JarvisIntentParser.parseLocal('audio both').target, 'both');
      expect(JarvisIntentParser.parseLocal('speaker pc dan hp').target, 'both');
    });

    test('Reload extension maps to reloadExtension (never restartPc)', () {
      for (final phrase in [
        'reload extension',
        'muat ulang extension',
        'restart extension',
        'refresh ekstensi',
      ]) {
        final intent = JarvisIntentParser.parseLocal(phrase);
        expect(intent.type, JarvisIntentType.reloadExtension, reason: 'phrase=$phrase');
      }
    });

    test('AI provider switching maps to setAiProvider cleanly', () {
      final autoIntent = JarvisIntentParser.parseLocal('mode auto');
      expect(autoIntent.type, JarvisIntentType.setAiProvider);
      expect(autoIntent.target, 'auto');

      final groqIntent = JarvisIntentParser.parseLocal('ganti ke groq');
      expect(groqIntent.type, JarvisIntentType.setAiProvider);
      expect(groqIntent.target, 'groq');

      final geminiIntent = JarvisIntentParser.parseLocal('mode gemini');
      expect(geminiIntent.type, JarvisIntentType.setAiProvider);
      expect(geminiIntent.target, 'gemini');

      final orIntent = JarvisIntentParser.parseLocal('ganti ke openrouter');
      expect(orIntent.type, JarvisIntentType.setAiProvider);
      expect(orIntent.target, 'openrouter');
    });

    test('Phone mic on/off maps to togglePhoneMic (never PC muteMic/unmuteMic)', () {
      final onIntent = JarvisIntentParser.parseLocal('mic HP on');
      expect(onIntent.type, JarvisIntentType.togglePhoneMic);
      expect(onIntent.target, 'on');

      final offIntent = JarvisIntentParser.parseLocal('matikan mic HP');
      expect(offIntent.type, JarvisIntentType.togglePhoneMic);
      expect(offIntent.target, 'off');

      // Regular PC mic commands still work cleanly
      expect(JarvisIntentParser.parseLocal('mute mic').type, JarvisIntentType.muteMic);
      expect(JarvisIntentParser.parseLocal('unmute mic').type, JarvisIntentType.unmuteMic);
    });

    test('Provider badge formatting & live sync reflects actual handler provider', () {
      expect(
        JarvisController.formatProviderBadge('auto', 'smart_hybrid'),
        'Auto · Smart Hybrid',
      );
      expect(
        JarvisController.formatProviderBadge('groq', 'openai/gpt-oss-120b'),
        'Groq · gpt-oss-120b',
      );
      expect(
        JarvisController.formatProviderBadge('gemini', 'gemini-3.5-flash-lite'),
        'Gemini · gemini-3.5-flash-lite',
      );
      expect(
        JarvisController.formatProviderBadge('openrouter', 'openrouter/free'),
        'OpenRouter · free',
      );
      expect(JarvisController.formatProviderBadge('local', 'fast-path'), 'Local');

      final conn = ConnectionManager();
      final ctrl = JarvisController(conn);
      ctrl.handleLiveEventForTest({
        'type': 'turn_complete',
        'provider': 'groq',
        'model': 'openai/gpt-oss-120b',
      });
      expect(ctrl.activeProviderLabel, 'Groq · gpt-oss-120b');

      ctrl.handleLiveEventForTest({
        'type': 'provider_changed',
        'provider': 'gemini',
        'model': 'gemini-3.5-flash-lite',
      });
      expect(ctrl.activeProviderLabel, 'Gemini · gemini-3.5-flash-lite');

      ctrl.dispose();
      conn.dispose();
    });
  });
}
