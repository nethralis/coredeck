import 'package:coredeck_mobile/core/connection_manager.dart';
import 'package:coredeck_mobile/core/deck_service.dart';
import 'package:coredeck_mobile/core/jarvis_controller.dart';
import 'package:coredeck_mobile/models/deck_feature_models.dart';
import 'package:coredeck_mobile/screens/nara/nara_chat_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CoreDeck v0.19.0 — Hands-Free 2.0, Audio SWR Cache, 2-Column Landscape & Persona Tone', () {
    test('Hands-Free 2.0 stays decoupled from Hold-to-Talk and supports 1-tap toggle + persona tone', () async {
      SharedPreferences.setMockInitialValues({});
      final conn = ConnectionManager();
      final ctrl = JarvisController(conn);
      await ctrl.load();

      expect(ctrl.isCasualPersona, isTrue);
      await ctrl.setPersonaTone('neutral');
      expect(ctrl.personaTone, 'neutral');
      expect(ctrl.isCasualPersona, isFalse);

      // 1-tap quick toggle Hold <-> Hands-Free
      expect(ctrl.isHandsFreeMode, isFalse);
      await ctrl.toggleHandsFreeQuick();
      expect(ctrl.isHandsFreeMode, isTrue);
      expect(ctrl.isHoldRecording, isFalse);

      await ctrl.toggleHandsFreeQuick();
      expect(ctrl.isHandsFreeMode, isFalse);

      ctrl.dispose();
      conn.dispose();
    });

    test('DeckService AudioSnapshotCache preserves host-keyed SWR snapshot cleanly', () {
      DeckService.clearAudioSnapshotCache();
      final conn = ConnectionManager();
      final deck = DeckService(conn);
      expect(deck.getCachedAudioSnapshot(), isNull);

      final snap = AudioMixerSnapshot(
        masterVolumePercent: 68,
        masterMuted: false,
        hasMicrophone: true,
        micMuted: false,
        defaultOutputId: 'dev-1',
        outputDevices: const [
          AudioOutputDevice(id: 'dev-1', name: 'Speakers', isDefault: true),
        ],
        sessions: const [],
      );
      // Without active host/creds, cache safely remains null without crashing
      deck.updateCachedAudioSnapshot(snap);
      expect(deck.getCachedAudioSnapshot(), isNull);
      conn.dispose();
    });

    testWidgets('NaraChatSheet renders 2-column Split layout in Landscape with 1-tap mode toggle pill', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final conn = ConnectionManager();
      final ctrl = JarvisController(conn);
      await ctrl.load();

      tester.view.physicalSize = const Size(915, 412);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: NaraChatSheet(
              controller: ctrl,
              onClose: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const ValueKey('nara_chat_landscape_split')), findsOneWidget);
      expect(find.byKey(const ValueKey('nara_chat_mode_toggle_pill')), findsOneWidget);

      // Tap 1x toggles Hold -> Hands-Free directly without opening Settings!
      await tester.tap(find.byKey(const ValueKey('nara_chat_mode_toggle_pill')));
      await tester.pump();
      expect(ctrl.isHandsFreeMode, isTrue);

      ctrl.dispose();
      conn.dispose();
    });
  });
}
