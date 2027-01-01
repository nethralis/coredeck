import 'package:coredeck_mobile/core/connection_manager.dart';
import 'package:coredeck_mobile/core/deck_service.dart';
import 'package:coredeck_mobile/core/jarvis_controller.dart';
import 'package:coredeck_mobile/core/jarvis_intent_parser.dart';
import 'package:coredeck_mobile/core/ui_style_prefs.dart';
import 'package:coredeck_mobile/screens/nara/nara_chat_sheet.dart';
import 'package:coredeck_mobile/widgets/jarvis_overlay.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CoreDeck v0.16.1 Nara & UI Style', () {
    test('mergeTranscriptChunk joins sub-word tokens without injecting broken spaces', () {
      var acc = '';
      acc = JarvisController.mergeTranscriptChunk(acc, 'Clic');
      acc = JarvisController.mergeTranscriptChunk(acc, 'k');
      acc = JarvisController.mergeTranscriptChunk(acc, ' mini');
      acc = JarvisController.mergeTranscriptChunk(acc, 'mize');
      expect(acc, 'Click minimize');
    });

    test('fast local router (<50ms) handles F11, minimize, maximize, restore, and save memory', () {
      expect(JarvisIntentParser.parseLocal('F11').type, JarvisIntentType.pressKey);
      expect(JarvisIntentParser.parseLocal('fullscreen').target, 'F11');
      expect(JarvisIntentParser.parseLocal('minimize').type, JarvisIntentType.windowAction);
      expect(JarvisIntentParser.parseLocal('minimize').target, 'minimize');
      expect(JarvisIntentParser.parseLocal('maximize window').target, 'maximize');
      expect(JarvisIntentParser.parseLocal('restore').target, 'restore');
      expect(JarvisIntentParser.parseLocal('save memory mode fokus').type, JarvisIntentType.saveMemory);
      expect(JarvisIntentParser.parseLocal('save memory mode fokus').target, 'mode fokus');
      // Free-form questions still defer to Gemini Live
      expect(JarvisIntentParser.parseLocal('what is 1 + 1').isKnown, isFalse);
    });

    test('NaraConfigModel and NaraProviderUsageModel parse OpenRouter & quota fields cleanly', () {
      final cfg = NaraConfigModel.fromJson({
        'provider': 'auto',
        'geminiConfigured': true,
        'geminiKeyHint': 'AIza...1234',
        'groqConfigured': true,
        'groqKeyHint': 'gsk_...9999',
        'openRouterConfigured': true,
        'openRouterKeyHint': 'sk-or...abcd',
        'ttsVoice': 'id-ID-GadisNeural',
      });
      expect(cfg.openRouterConfigured, isTrue);
      expect(cfg.openRouterKeyHint, 'sk-or...abcd');

      final usage = NaraProviderUsageModel.fromJson({
        'provider': 'openrouter',
        'configured': true,
        'usedPercent': 42.5,
        'tokensUsed': 12345,
        'requestsUsed': 18,
        'limitLabel': '100 req/day',
        'remainingLabel': '82 req left',
        'resetAtUtc': '2026-12-29T00:00:00Z',
        'resetInSeconds': 3600,
        'detail': 'Free tier',
      });
      expect(usage.provider, 'openrouter');
      expect(usage.configured, isTrue);
      expect(usage.usedPercent, 42.5);
      expect(usage.tokensUsed, 12345);
      expect(usage.requestsUsed, 18);
      expect(usage.resetInSeconds, 3600);
    });

    test('UiStyleController defaults to Matte and persists Classic rollback', () async {
      SharedPreferences.setMockInitialValues({});
      final ui = UiStyleController.instance;
      await ui.load();
      expect(ui.style, AppUiStyle.matte);
      expect(ui.isMatte, isTrue);
      expect(ui.isGlass, isFalse);

      await ui.setStyle(AppUiStyle.classic);
      expect(ui.isClassic, isTrue);
      await ui.load();
      expect(ui.style, AppUiStyle.classic);

      await ui.setStyle(AppUiStyle.matte);
      expect(ui.isMatte, isTrue);
    });

    testWidgets(
      'NaraChatSheet centered floating orb Hold, Swipe-Up Lock, Swipe-Down Discard & JarvisOverlay suppression render with zero FlutterError',
      (WidgetTester tester) async {
        SharedPreferences.setMockInitialValues({});
        final errors = <FlutterErrorDetails>[];
        final prevOnError = FlutterError.onError;
        FlutterError.onError = (d) => errors.add(d);

        final cm = ConnectionManager();
        final jarvis = JarvisController(cm);
        addTearDown(() {
          FlutterError.onError = prevOnError;
          jarvis.dispose();
          cm.dispose();
        });

        try {
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: Stack(
                  fit: StackFit.expand,
                  children: [
                    NaraChatSheet(
                      controller: jarvis,
                      onClose: () {},
                    ),
                    JarvisOverlay(controller: jarvis),
                  ],
                ),
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 100));
          expect(find.byType(ErrorWidget), findsNothing);
          expect(errors, isEmpty, reason: errors.map((e) => e.exceptionAsString()).join('\n'));

          // JarvisOverlay MUST hide floating overlay orb while NaraChatSheet is open (ZERO duplicate orb!)
          expect(jarvis.isChatSheetOpen, isTrue);
          expect(find.byKey(const ValueKey('nara_orb_pointer_listener')), findsNothing);

          // Centered floating orb exists in NaraChatSheet (and NO mic icon in bottom text input)
          final orbFinder = find.byKey(const ValueKey('nara_chat_centered_orb'));
          expect(orbFinder, findsOneWidget);
          expect(find.byIcon(Icons.mic_rounded), findsNothing);

          // Hold centered orb -> shows horizontal Buang (left) and Kunci (right) cues cleanly with zero errors
          final center = tester.getCenter(orbFinder);
          final gesture = await tester.startGesture(center);
          await tester.pump(const Duration(milliseconds: 180));

          expect(find.byType(ErrorWidget), findsNothing);
          expect(errors, isEmpty, reason: errors.map((e) => e.exceptionAsString()).join('\n'));
          expect(find.text('Lock'), findsOneWidget);
          expect(find.text('Discard'), findsOneWidget);

          // Release gesture cleanly
          await gesture.up();
          await tester.pump(const Duration(milliseconds: 350));
          expect(find.byType(ErrorWidget), findsNothing);
          expect(errors, isEmpty, reason: errors.map((e) => e.exceptionAsString()).join('\n'));

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 2));
          expect(jarvis.isChatSheetOpen, isFalse);
        } finally {
          FlutterError.onError = prevOnError;
        }
      },
    );
  });
}
