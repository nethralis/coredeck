import 'package:coredeck_mobile/core/auto_hide_tab_prefs.dart';
import 'package:coredeck_mobile/core/connection_manager.dart';
import 'package:coredeck_mobile/core/jarvis_controller.dart';
import 'package:coredeck_mobile/models/deck_feature_models.dart';
import 'package:coredeck_mobile/screens/media/second_screen_page.dart';
import 'package:coredeck_mobile/screens/nara/nara_chat_sheet.dart';
import 'package:coredeck_mobile/theme/coredeck_theme.dart';
import 'package:coredeck_mobile/widgets/jarvis_overlay.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const nativeChannel = MethodChannel('dev.coredeck/native_media');

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeChannel, null);
  });

  group('CoreDeck v0.19.2 — Hands-Free, Sanitizer, Horizontal Hold, Monitor & Orb Ciut', () {
    test('Hands-Free Mute -> Unmute resets gate/state and re-arms mic capture cleanly', () async {
      final methodCalls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (call) async {
        methodCalls.add(call.method);
        if (call.method == 'micStreamStart') return true;
        if (call.method == 'micStreamStop') return true;
        if (call.method == 'micGetPreRoll') return Uint8List(0);
        return true;
      });

      final conn = ConnectionManager();
      final ctrl = JarvisController(conn);
      addTearDown(() {
        ctrl.dispose();
        conn.dispose();
      });

      await ctrl.load();
      await ctrl.setInputMode(NaraInputMode.handsFree);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(ctrl.isHandsFreeMode, isTrue);
      expect(ctrl.isHandsFreeMonitoring, isTrue);

      final startsBeforeMute = methodCalls.where((m) => m == 'micStreamStart').length;
      expect(startsBeforeMute, greaterThanOrEqualTo(1));

      // Trigger an active Hands-Free turn (3 loud onset frames)
      ctrl.processHandsFreeMicLevel(0.8);
      ctrl.processHandsFreeMicLevel(0.8);
      ctrl.processHandsFreeMicLevel(0.8);
      expect(ctrl.isHandsFreeGateOpen, isTrue);
      expect(ctrl.isHandsFreeActiveTurn, isTrue);

      // Quick Mute while turn is active
      ctrl.setHandsFreeQuickMuted(true);
      expect(ctrl.handsFreeQuickMuted, isTrue);
      expect(ctrl.isHandsFreeGateOpen, isFalse);
      expect(ctrl.isHandsFreeActiveTurn, isFalse);

      // Immediately Unmute -> must NOT be killed by previous mute abort, must re-arm mic & listen!
      ctrl.setHandsFreeQuickMuted(false);
      await Future<void>.delayed(const Duration(milliseconds: 40));

      expect(ctrl.handsFreeQuickMuted, isFalse);
      expect(ctrl.isHandsFreeGateOpen, isFalse);
      expect(ctrl.isHandsFreeActiveTurn, isFalse);
      expect(ctrl.isHandsFreeMonitoring, isTrue);
      expect(
        ctrl.visualState == JarvisVisualState.idle || ctrl.visualState == JarvisVisualState.ready,
        isTrue,
        reason: 'Visual state should not stay stuck after Mute -> Unmute',
      );

      final startsAfterUnmute = methodCalls.where((m) => m == 'micStreamStart').length;
      expect(startsAfterUnmute, greaterThan(startsBeforeMute));

      // Loud speech after unmute MUST immediately re-open the Hands-Free gate!
      ctrl.processHandsFreeMicLevel(0.85);
      ctrl.processHandsFreeMicLevel(0.85);
      ctrl.processHandsFreeMicLevel(0.85);
      expect(ctrl.isHandsFreeGateOpen, isTrue);
      expect(ctrl.isHandsFreeActiveTurn, isTrue);
    });

    test('sanitizeVisibleText and live handlers strictly suppress raw JSON & snake_case tool leaks', () {
      expect(
        JarvisController.sanitizeVisibleText('{"reqId":"abc-123","ok":true,"acted":true}').trim(),
        isEmpty,
      );
      expect(
        JarvisController.sanitizeVisibleText('[{"id":1,"title":"YouTube","pinned":false}]').trim(),
        isEmpty,
      );
      expect(
        JarvisController.sanitizeVisibleText(
          'Siap, udah difullscreen! {"reqId":"r9","ok":true,"result":{"fullscreen":true}}',
        ).trim(),
        'Siap, udah difullscreen!',
      );
      expect(
        JarvisController.sanitizeVisibleText('player_control("fullscreen")').trim(),
        isEmpty,
      );
      expect(
        JarvisController.sanitizeVisibleText('switch_tab("youtube") udah pindah ke YouTube').trim(),
        'udah pindah ke YouTube',
      );
      expect(
        JarvisController.sanitizeVisibleText('```json\n{"reqId":"x1","ok":true}\n```').trim(),
        isEmpty,
      );

      final conn = ConnectionManager();
      final ctrl = JarvisController(conn);
      addTearDown(() {
        ctrl.dispose();
        conn.dispose();
      });

      ctrl.handleLiveEventForTest({
        'type': 'output_transcript',
        'text': '{"reqId":"leak-1","ok":true,"tool":"player_control"}',
      });
      ctrl.handleLiveEventForTest({'type': 'turn_complete'});
      expect(
        ctrl.messages.where((m) => m.text.contains('reqId') || m.text.contains('player_control')),
        isEmpty,
      );
    });

    test('DisplayTouchMapper.formatLatencyLabels uses Ping + Video with zero bullet dot', () {
      final res = DisplayTouchMapper.formatLatencyLabels(
        pingMs: 12,
        videoDecodeMs: 8.2,
        fallbackModeLabel: 'LAN',
      );
      expect(res.pingText, 'Ping 12ms');
      expect(res.videoText, 'Video 8ms');
      expect(res.combinedText, 'Ping 12ms  Video 8ms');
      expect(res.combinedText.contains('•'), isFalse);
      expect(res.combinedText.contains('·'), isFalse);
      expect(res.combinedText.contains('Dec'), isFalse);
    });

    test('SleepTimerStatus parses API payload & AutoHideTabController persists autoHideCursor', () async {
      final timer = SleepTimerStatus.fromJson({
        'ok': true,
        'active': true,
        'remainingSeconds': 1785,
        'totalSeconds': 1800,
        'targetUtcMs': 1798540000000,
      });
      expect(timer.active, isTrue);
      expect(timer.remainingSeconds, 1785);
      expect(timer.totalSeconds, 1800);
      expect(timer.formattedRemaining, '29:45');

      final prefs = AutoHideTabController.instance;
      await prefs.resetDefaults();
      expect(prefs.autoHideCursor, isTrue);

      await prefs.setAutoHideCursor(false);
      expect(prefs.autoHideCursor, isFalse);

      await prefs.load();
      expect(prefs.autoHideCursor, isFalse);

      await prefs.resetDefaults();
      expect(prefs.autoHideCursor, isTrue);
    });

    testWidgets(
      'NaraChatSheet horizontal Hold Orb Left=Discard / Right=Lock works cleanly with zero overflow in Portrait, 800x600, and Landscape',
      (tester) async {
        final conn = ConnectionManager();
        final ctrl = JarvisController(conn);
        addTearDown(() {
          ctrl.dispose();
          conn.dispose();
        });

        for (final size in const [Size(412, 915), Size(800, 600), Size(915, 412)]) {
          await tester.binding.setSurfaceSize(size);
          await tester.pumpWidget(
            MaterialApp(
              theme: CoreDeckTheme.buildTheme(AppThemePreset.dark),
              home: Scaffold(
                body: NaraChatSheet(
                  controller: ctrl,
                  onClose: () {},
                ),
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 120));

          final orbFinder = find.byKey(const ValueKey('nara_chat_centered_orb'));
          expect(orbFinder, findsOneWidget, reason: 'Missing orb at $size');

          // 1. Hold orb -> verify Left Discard zone & Right Lock zone appear horizontally
          final center = tester.getCenter(orbFinder);
          final gRight = await tester.startGesture(center);
          await tester.pump(const Duration(milliseconds: 140));

          final discardZone = find.byKey(const ValueKey('nara_hold_discard_zone'));
          final lockZone = find.byKey(const ValueKey('nara_hold_lock_zone'));
          expect(discardZone, findsOneWidget, reason: 'Missing left discard zone at $size');
          expect(lockZone, findsOneWidget, reason: 'Missing right lock zone at $size');
          expect(
            tester.getCenter(discardZone).dx,
            lessThan(tester.getCenter(lockZone).dx),
            reason: 'Discard zone must be LEFT of Lock zone at $size',
          );

          // Drag RIGHT -> Lock
          await gRight.moveBy(const Offset(68, 0));
          await tester.pump(const Duration(milliseconds: 80));
          await gRight.up();
          await tester.pump(const Duration(milliseconds: 120));
          expect(ctrl.isHoldLocked, isTrue, reason: 'Drag RIGHT must lock at $size');

          // Cancel locked state via the locked Discard button in UI before testing Left drag
          final lockedDiscardBtn = find.byTooltip('Buang');
          expect(lockedDiscardBtn, findsOneWidget);
          await tester.tap(lockedDiscardBtn);
          await tester.pump(const Duration(milliseconds: 350));
          expect(ctrl.isHoldLocked, isFalse);

          // 2. Hold orb -> Drag LEFT -> Discard
          final center2 = tester.getCenter(orbFinder);
          final gLeft = await tester.startGesture(center2);
          await tester.pump(const Duration(milliseconds: 140));
          await gLeft.moveBy(const Offset(-72, 0));
          await tester.pump(const Duration(milliseconds: 80));
          await gLeft.up();
          await tester.pump(const Duration(milliseconds: 350));

          expect(ctrl.isHoldRecording, isFalse, reason: 'Drag LEFT must discard at $size');
          expect(ctrl.isHoldLocked, isFalse, reason: 'Drag LEFT must not lock at $size');
          expect(tester.takeException(), isNull, reason: 'Zero overflow/FlutterError at $size');
        }

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        await tester.binding.setSurfaceSize(null);
      },
    );

    testWidgets(
      'JarvisOverlay Monitor Mode spawns strictly inside 16:9 videoRect, collapses ("ciut") when dragged to left/right black bar, and expands cleanly on tap',
      (tester) async {
        final prefs = AutoHideTabController.instance;
        await prefs.resetDefaults();

        await tester.binding.setSurfaceSize(const Size(915, 412));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final conn = ConnectionManager();
        final ctrl = JarvisController(conn);
        addTearDown(() {
          ctrl.dispose();
          conn.dispose();
        });

        const videoRect = Rect.fromLTRB(91, 4, 824, 408);

        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(size: Size(915, 412)),
            child: MaterialApp(
              theme: CoreDeckTheme.buildTheme(AppThemePreset.dark),
              home: Scaffold(
                body: JarvisOverlay(
                  controller: ctrl,
                  displayBounds: videoRect,
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 100));

        // Frame 1: Orb strictly inside 16:9 videoRect and NOT collapsed
        final orbFinder = find.byKey(const ValueKey('nara_orb_pointer_listener'));
        expect(orbFinder, findsOneWidget);
        expect(find.byKey(const ValueKey('nara_orb_collapsed_edge_pill')), findsNothing);
        final initialRect = tester.getRect(orbFinder);
        expect(initialRect.left, greaterThanOrEqualTo(videoRect.left - 0.5));
        expect(initialRect.right, lessThanOrEqualTo(videoRect.right + 0.5));

        // Drag orb into RIGHT black bar (> 824) and release -> collapses ("ciut") into slim edge pill
        final startCenter = tester.getCenter(orbFinder);
        final dragRight = await tester.startGesture(startCenter);
        await dragRight.moveTo(Offset(880, startCenter.dy));
        await tester.pump(const Duration(milliseconds: 60));
        await dragRight.up();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 260));

        expect(
          find.byKey(const ValueKey('nara_orb_collapsed_edge_pill')),
          findsOneWidget,
          reason: 'Releasing orb in right black bar must auto-collapse into slim edge pill',
        );

        // Tap collapsed edge pill -> expands cleanly back inside 16:9 videoRect!
        await tester.tap(find.byKey(const ValueKey('nara_orb_collapsed_edge_pill')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 260));

        expect(find.byKey(const ValueKey('nara_orb_collapsed_edge_pill')), findsNothing);
        final expandedRect = tester.getRect(orbFinder);
        expect(expandedRect.left, greaterThanOrEqualTo(videoRect.left - 0.5));
        expect(expandedRect.right, lessThanOrEqualTo(videoRect.right + 0.5));

        // Drag orb into LEFT black bar (< 91) and release -> collapses ("ciut") on left edge
        final curCenter = tester.getCenter(orbFinder);
        final dragLeft = await tester.startGesture(curCenter);
        await dragLeft.moveTo(Offset(28, curCenter.dy));
        await tester.pump(const Duration(milliseconds: 60));
        await dragLeft.up();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 260));

        expect(
          find.byKey(const ValueKey('nara_orb_collapsed_edge_pill')),
          findsOneWidget,
          reason: 'Releasing orb in left black bar must auto-collapse into slim edge pill',
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
      },
    );

    testWidgets(
      'SecondScreenPage enables FLAG_KEEP_SCREEN_ON on mount and disables on dispose',
      (tester) async {
        final keepScreenCalls = <bool>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(nativeChannel, (call) async {
          if (call.method == 'setKeepScreenOn') {
            keepScreenCalls.add((call.arguments as Map?)?['enabled'] == true);
            return true;
          }
          return true;
        });

        await tester.binding.setSurfaceSize(const Size(915, 412));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final conn = ConnectionManager();
        addTearDown(conn.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: CoreDeckTheme.buildTheme(AppThemePreset.dark),
            home: SecondScreenPage(connectionManager: conn),
          ),
        );
        await tester.pump(const Duration(milliseconds: 120));
        expect(keepScreenCalls, contains(true));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        expect(keepScreenCalls.last, isFalse);
      },
    );
  });
}
