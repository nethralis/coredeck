import 'package:coredeck_mobile/core/connection_manager.dart';
import 'package:coredeck_mobile/core/jarvis_controller.dart';
import 'package:coredeck_mobile/core/jarvis_intent_parser.dart';
import 'package:coredeck_mobile/core/phone_mic_controller.dart';
import 'package:coredeck_mobile/screens/media/pc_camera_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CoreDeck v0.18.2 Phase 2 — Undo, System Status, Hands-Free dB Gate & Camera PTT', () {
    test('Undo last action and system status map deterministically in local parser', () {
      expect(JarvisIntentParser.parseLocal('undo').type, JarvisIntentType.undoLastAction);
      expect(
        JarvisIntentParser.parseLocal('batalkan aksi terakhir').type,
        JarvisIntentType.undoLastAction,
      );
      expect(
        JarvisIntentParser.parseLocal('buka lagi tab tadi').type,
        JarvisIntentType.undoLastAction,
      );

      expect(
        JarvisIntentParser.parseLocal('cek status sistem').type,
        JarvisIntentType.getSystemStatus,
      );
      expect(
        JarvisIntentParser.parseLocal('suhu laptop').type,
        JarvisIntentType.getSystemStatus,
      );
      expect(
        JarvisIntentParser.parseLocal('system status').type,
        JarvisIntentType.getSystemStatus,
      );
    });

    test('Hands-Free Auto dB Gate math, persistence, and quick mute behave accurately', () async {
      SharedPreferences.setMockInitialValues({});
      expect(JarvisController.levelToDbfs(0.0), -60.0);
      expect(JarvisController.levelToDbfs(1.0), closeTo(0.0, 0.01));
      expect(JarvisController.levelToDbfs(0.1), closeTo(-20.0, 0.2));
      expect(JarvisController.dbToMeterFraction(-60.0), 0.0);
      expect(JarvisController.dbToMeterFraction(-30.0), closeTo(0.5, 0.01));
      expect(JarvisController.dbToMeterFraction(0.0), 1.0);

      final conn = ConnectionManager();
      final ctrl = JarvisController(conn);
      await ctrl.load();

      await ctrl.setInputMode(NaraInputMode.handsFree);
      await ctrl.setHandsFreeThresholdDb(-28.0);
      expect(ctrl.isHandsFreeMode, isTrue);
      expect(ctrl.handsFreeThresholdDb, closeTo(-28.0, 0.1));

      // Quick mute prevents gate from triggering even on loud input
      ctrl.setHandsFreeQuickMuted(true);
      ctrl.processHandsFreeMicLevel(0.8);
      expect(ctrl.isHandsFreeGateOpen, isFalse);
      expect(ctrl.liveMicDb, -60.0);

      // Re-load from SharedPreferences preserves Hands-Free mode + threshold
      final ctrl2 = JarvisController(conn);
      await ctrl2.load();
      expect(ctrl2.inputMode, NaraInputMode.handsFree);
      expect(ctrl2.handsFreeThresholdDb, closeTo(-28.0, 0.1));

      ctrl.dispose();
      ctrl2.dispose();
      conn.dispose();
    });

    testWidgets('Live Camera Viewer renders Push-to-Talk Mic button cleanly', (tester) async {
      final conn = ConnectionManager();
      final mic = PhoneMicController(conn);

      await tester.pumpWidget(
        MaterialApp(
          home: PcCameraScreen(
            connectionManager: conn,
            phoneMicController: mic,
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const ValueKey('camera_ptt_mic_button')), findsOneWidget);

      mic.dispose();
      conn.dispose();
    });
  });
}
