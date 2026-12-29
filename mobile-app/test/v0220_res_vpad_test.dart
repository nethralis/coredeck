import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:coredeck_mobile/core/auto_hide_tab_prefs.dart';
import 'package:coredeck_mobile/models/virtual_gamepad_layout.dart';
import 'package:coredeck_mobile/screens/media/second_screen_page.dart';
import 'package:coredeck_mobile/screens/settings/monitor_ui_settings_screen.dart';
import 'package:coredeck_mobile/screens/settings/virtual_gamepad_editor_screen.dart';
import 'package:coredeck_mobile/widgets/virtual_gamepad_overlay.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

double _contrastRatio(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  final lighter = math.max(la, lb);
  final darker = math.min(la, lb);
  return (lighter + 0.05) / (darker + 0.05);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CoreDeck v0.22.0 — Resolution Picker, Pro Virtual Pad & Editor Polish', () {
    test('AutoHideTabController persists monitorResolution (480p/720p/900p/1080p) and defaultFullVpadMode', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = AutoHideTabController.instance;
      await prefs.load();

      expect(prefs.monitorResolution, '900p');
      expect(prefs.defaultFullVpadMode, isTrue);

      for (final res in const ['480p', '720p', '900p', '1080p']) {
        await prefs.setMonitorResolution(res);
        expect(prefs.monitorResolution, res);
        await prefs.load();
        expect(prefs.monitorResolution, res);
      }

      // Normalization falls back cleanly to 900p on invalid input
      await prefs.setMonitorResolution('4k_invalid');
      expect(prefs.monitorResolution, '900p');

      await prefs.setDefaultFullVpadMode(false);
      await prefs.load();
      expect(prefs.defaultFullVpadMode, isFalse);

      // Reset back to default cleanly
      await prefs.setDefaultFullVpadMode(true);
      await prefs.setMonitorResolution('900p');
    });

    test('SecondScreenPage.resolveStreamProfileFor honors 480p/720p/900p/1080p for both Wi-Fi and USB', () {
      // 480p: 854, 2200k / 4000k
      final lan480_30 = SecondScreenPage.resolveStreamProfileFor(resolution: '480p', fps: 30, isUsb: false);
      final usb480_60 = SecondScreenPage.resolveStreamProfileFor(resolution: '480p', fps: 60, isUsb: true);
      expect(lan480_30.maxWidth, 854);
      expect(lan480_30.bitrateKbps, 2200);
      expect(usb480_60.maxWidth, 854);
      expect(usb480_60.bitrateKbps, 4000);

      // 720p: 1280, 4000k / 7500k
      final lan720_30 = SecondScreenPage.resolveStreamProfileFor(resolution: '720p', fps: 30, isUsb: false);
      final usb720_60 = SecondScreenPage.resolveStreamProfileFor(resolution: '720p', fps: 60, isUsb: true);
      expect(lan720_30.maxWidth, 1280);
      expect(lan720_30.bitrateKbps, 4000);
      expect(usb720_60.maxWidth, 1280);
      expect(usb720_60.bitrateKbps, 7500);

      // 900p: 1600, 5500k / 10500k
      final lan900_30 = SecondScreenPage.resolveStreamProfileFor(resolution: '900p', fps: 30, isUsb: false);
      final lan900_60 = SecondScreenPage.resolveStreamProfileFor(resolution: '900p', fps: 60, isUsb: false);
      expect(lan900_30.maxWidth, 1600);
      expect(lan900_30.bitrateKbps, 5500);
      expect(lan900_60.maxWidth, 1600);
      expect(lan900_60.bitrateKbps, 10500);

      // 1080p: 1920, 7500k / 14000k (USB 60fps 16000k)
      final lan1080_30 = SecondScreenPage.resolveStreamProfileFor(resolution: '1080p', fps: 30, isUsb: false);
      final lan1080_60 = SecondScreenPage.resolveStreamProfileFor(resolution: '1080p', fps: 60, isUsb: false);
      final usb1080_60 = SecondScreenPage.resolveStreamProfileFor(resolution: '1080p', fps: 60, isUsb: true);
      expect(lan1080_30.maxWidth, 1920);
      expect(lan1080_30.bitrateKbps, 7500);
      expect(lan1080_60.maxWidth, 1920);
      expect(lan1080_60.bitrateKbps, 14000);
      expect(usb1080_60.maxWidth, 1920);
      expect(usb1080_60.bitrateKbps, 16000);
    });

    test('VirtualGamepadLayoutController ships ONLY Default built-in, migrates legacy preset IDs, and keeps custom CRUD', () async {
      final legacyCustom = VirtualPadBuiltInPresets.defaultPreset().copyWith(
        id: 'custom_boss_fight',
        name: 'Boss Fight',
        isBuiltIn: false,
      );
      final legacyPayload = jsonEncode(<String, dynamic>{
        'version': 1,
        'activePresetId': 'wuwa',
        'presets': <Map<String, dynamic>>[
          VirtualPadBuiltInPresets.defaultPreset().copyWith(id: 'xbox', name: 'Xbox').toJson(),
          VirtualPadBuiltInPresets.defaultPreset().copyWith(id: 'wuwa', name: 'WuWa').toJson(),
          VirtualPadBuiltInPresets.defaultPreset().copyWith(id: 'genshin', name: 'Genshin').toJson(),
          VirtualPadBuiltInPresets.defaultPreset().copyWith(id: 'fps', name: 'FPS').toJson(),
          VirtualPadBuiltInPresets.defaultPreset().copyWith(id: 'desktop', name: 'Desktop').toJson(),
          legacyCustom.toJson(),
        ],
      });

      SharedPreferences.setMockInitialValues(<String, Object>{
        'test_vpad_v0220_migrate': legacyPayload,
      });

      final ctrl = VirtualGamepadLayoutController(storageKey: 'test_vpad_v0220_migrate');
      await ctrl.load();

      // Legacy built-ins removed; activePresetId migrated cleanly from 'wuwa' -> 'default'; custom preset preserved!
      final ids = ctrl.presets.map((p) => p.id).toList();
      expect(ids, contains('default'));
      expect(ids, contains('custom_boss_fight'));
      expect(ids, isNot(contains('xbox')));
      expect(ids, isNot(contains('wuwa')));
      expect(ids, isNot(contains('genshin')));
      expect(ids, isNot(contains('fps')));
      expect(ids, isNot(contains('desktop')));
      expect(ctrl.activePresetId, 'default');

      // Custom CRUD: Save As -> Rename -> Reset -> Delete
      ctrl.updateSettings(
        ctrl.activePreset.settings.copyWith(shoulderMode: VirtualPadSettings.shoulderModeSlide),
      );
      final saved = await ctrl.savePresetAs('Action Compact');
      expect(saved.isBuiltIn, isFalse);
      expect(saved.settings.shoulderMode, VirtualPadSettings.shoulderModeSlide);

      expect(await ctrl.renamePreset(saved.id, 'Action Pro'), isTrue);
      expect(ctrl.activePreset.name, 'Action Pro');
      expect(await ctrl.deletePreset('default'), isFalse);

      await ctrl.resetCurrentPreset();
      expect(ctrl.activePreset.settings.shoulderMode, VirtualPadSettings.shoulderModeNormal);

      expect(await ctrl.deletePreset(saved.id), isTrue);
      expect(ctrl.activePresetId, 'default');
    });

    testWidgets('Double-tap Left Stick switches LS <-> RS and Hold Center Joystick triggers L3 / R3', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final ctrl = VirtualGamepadLayoutController(storageKey: 'test_vpad_stick_pro_v1');
      await ctrl.load();

      final sent = <Uint8List>[];
      await tester.binding.setSurfaceSize(const Size(915, 412));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            backgroundColor: Colors.black,
            body: VirtualGamepadOverlay(
              safeVideoRect: const Rect.fromLTWH(90, 0, 735, 412),
              accent: const Color(0xFF10B981),
              layoutController: ctrl,
              onSendPacket: sent.add,
            ),
          ),
        ),
      );
      await tester.pump();

      final leftStickFinder = find.byKey(const ValueKey('vpad_left_stick'));
      final badgeFinder = find.byKey(const ValueKey('vpad_left_stick_mode_badge'));
      expect(leftStickFinder, findsOneWidget);
      expect(tester.widget<Text>(badgeFinder).data, 'LS');

      final center = tester.getCenter(leftStickFinder);

      // 1. Hold Center Joystick (>= 350ms) in LS mode -> activates L3 until finger lifts!
      sent.clear();
      final holdL3 = await tester.startGesture(center);
      await tester.pump(const Duration(milliseconds: 370));
      expect(tester.widget<Text>(badgeFinder).data, 'L3');
      expect(
        ByteData.sublistView(sent.last).getUint16(1, Endian.little) &
            VirtualGamepadPacketBuilder.btnL3,
        isNonZero,
      );
      await holdL3.up();
      await tester.pump();
      expect(
        ByteData.sublistView(sent.last).getUint16(1, Endian.little) &
            VirtualGamepadPacketBuilder.btnL3,
        0,
      );

      // 2. Quick Double-Tap Left Joystick (<= 300ms) -> switches LS -> RS!
      final tap1 = await tester.startGesture(center);
      await tester.pump(const Duration(milliseconds: 40));
      await tap1.up();
      await tester.pump(const Duration(milliseconds: 90));

      final tap2 = await tester.startGesture(center);
      await tester.pump(const Duration(milliseconds: 40));
      await tap2.up();
      await tester.pump();

      expect(tester.widget<Text>(badgeFinder).data, 'RS');

      // Dragging stick in RS mode sends rx/ry instead of lx/ly!
      sent.clear();
      final dragRs = await tester.startGesture(center);
      await dragRs.moveTo(center + const Offset(34, 0));
      await tester.pump();
      final rsPkt = ByteData.sublistView(sent.last);
      expect(rsPkt.getUint8(0), 0x47);
      expect(rsPkt.getInt16(3, Endian.little), 0); // lx == 0
      expect(rsPkt.getInt16(7, Endian.little), greaterThan(15000)); // rx > 0!
      await dragRs.up();
      await tester.pump();

      // 3. Hold Center Joystick while switched to RS -> activates R3!
      sent.clear();
      final holdR3 = await tester.startGesture(center);
      await tester.pump(const Duration(milliseconds: 370));
      expect(tester.widget<Text>(badgeFinder).data, 'R3');
      expect(
        ByteData.sublistView(sent.last).getUint16(1, Endian.little) &
            VirtualGamepadPacketBuilder.btnR3,
        isNonZero,
      );
      await holdR3.up();
      await tester.pump();
      expect(
        ByteData.sublistView(sent.last).getUint16(1, Endian.little) &
            VirtualGamepadPacketBuilder.btnR3,
        0,
      );

      // 4. Standalone Right Stick Hold Center -> activates R3!
      final rightStickCenter = tester.getCenter(find.byKey(const ValueKey('vpad_right_stick')));
      sent.clear();
      final holdStandaloneR3 = await tester.startGesture(rightStickCenter);
      await tester.pump(const Duration(milliseconds: 370));
      expect(
        ByteData.sublistView(sent.last).getUint16(1, Endian.little) &
            VirtualGamepadPacketBuilder.btnR3,
        isNonZero,
      );
      await holdStandaloneR3.up();
      await tester.pump();
      expect(
        ByteData.sublistView(sent.last).getUint16(1, Endian.little) &
            VirtualGamepadPacketBuilder.btnR3,
        0,
      );

      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets('Shoulder Mode Slide (tap/hold=LB/RB, slide=LT/RT) vs Biasa (4 separate buttons)', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final ctrl = VirtualGamepadLayoutController(storageKey: 'test_vpad_shoulder_v1');
      await ctrl.load();

      final sent = <Uint8List>[];
      await tester.binding.setSurfaceSize(const Size(915, 412));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            backgroundColor: Colors.black,
            body: VirtualGamepadOverlay(
              safeVideoRect: const Rect.fromLTWH(90, 0, 735, 412),
              accent: const Color(0xFF10B981),
              layoutController: ctrl,
              onSendPacket: sent.add,
            ),
          ),
        ),
      );
      await tester.pump();

      // Biasa (normal) mode: 4 separate shoulder buttons visible
      expect(find.byKey(const ValueKey('vpad_btn_lb')), findsOneWidget);
      expect(find.byKey(const ValueKey('vpad_btn_lt')), findsOneWidget);
      expect(find.byKey(const ValueKey('vpad_btn_rb')), findsOneWidget);
      expect(find.byKey(const ValueKey('vpad_btn_rt')), findsOneWidget);
      expect(find.byKey(const ValueKey('vpad_shoulder_slide_left')), findsNothing);

      // Switch to Slide shoulder mode: 2 compact slide buttons
      ctrl.updateSettings(
        ctrl.activePreset.settings.copyWith(shoulderMode: VirtualPadSettings.shoulderModeSlide),
      );
      await tester.pump();

      final leftSlide = find.byKey(const ValueKey('vpad_shoulder_slide_left'));
      final rightSlide = find.byKey(const ValueKey('vpad_shoulder_slide_right'));
      expect(leftSlide, findsOneWidget);
      expect(rightSlide, findsOneWidget);
      expect(find.byKey(const ValueKey('vpad_btn_lb')), findsNothing);
      expect(find.byKey(const ValueKey('vpad_btn_lt')), findsNothing);

      // Left Slide: tap/hold = LB, slide >= 18px downward = switches smoothly to LT!
      sent.clear();
      final leftCenter = tester.getCenter(leftSlide);
      final gLeft = await tester.startGesture(leftCenter);
      await tester.pump();
      expect(
        ByteData.sublistView(sent.last).getUint16(1, Endian.little) &
            VirtualGamepadPacketBuilder.btnLb,
        isNonZero,
      );
      expect(ByteData.sublistView(sent.last).getUint8(11), 0); // LT == 0

      await gLeft.moveTo(leftCenter + const Offset(0, 22));
      await tester.pump();
      expect(
        ByteData.sublistView(sent.last).getUint16(1, Endian.little) &
            VirtualGamepadPacketBuilder.btnLb,
        0, // LB released
      );
      expect(ByteData.sublistView(sent.last).getUint8(11), 255); // LT pressed!

      await gLeft.up();
      await tester.pump();
      expect(ByteData.sublistView(sent.last).getUint8(11), 0); // LT released

      // Right Slide: tap/hold = RB, slide >= 18px inward (leftward) = switches to RT!
      sent.clear();
      final rightCenter = tester.getCenter(rightSlide);
      final gRight = await tester.startGesture(rightCenter);
      await tester.pump();
      expect(
        ByteData.sublistView(sent.last).getUint16(1, Endian.little) &
            VirtualGamepadPacketBuilder.btnRb,
        isNonZero,
      );
      await gRight.moveTo(rightCenter + const Offset(-22, 0));
      await tester.pump();
      expect(
        ByteData.sublistView(sent.last).getUint16(1, Endian.little) &
            VirtualGamepadPacketBuilder.btnRb,
        0,
      );
      expect(ByteData.sublistView(sent.last).getUint8(12), 255); // RT pressed!

      await gRight.up();
      await tester.pump();
      expect(ByteData.sublistView(sent.last).getUint8(12), 0);

      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets('VirtualGamepadEditorScreen Save & Exit maintains high contrast even on white accent & zero overflow', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final ctrl = VirtualGamepadLayoutController(storageKey: 'test_vpad_editor_contrast_v1');
      await ctrl.load();

      await tester.binding.setSurfaceSize(const Size(915, 412));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: VirtualGamepadEditorScreen(
            controller: ctrl,
            accent: Colors.white, // Worst-case bright/white accent that previously caused white-on-white!
            lockLandscape: false,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      final saveBtnFinder = find.byKey(const ValueKey('vpad_editor_save_exit'));
      expect(saveBtnFinder, findsOneWidget);

      final btn = tester.widget<FilledButton>(saveBtnFinder);
      final bg = btn.style?.backgroundColor?.resolve(<WidgetState>{});
      final fg = btn.style?.foregroundColor?.resolve(<WidgetState>{});
      expect(bg, isNotNull);
      expect(fg, isNotNull);
      expect(_contrastRatio(bg!, fg!), greaterThanOrEqualTo(4.5));

      // Verify Pro Settings exposes Mode Shoulder selector cleanly with zero overflow
      await tester.tap(find.byKey(const ValueKey('vpad_editor_pro_settings')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('vpad_editor_shoulder_mode')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('MonitorUiSettingsView exposes Mode Default, Auto-hide physical gamepad, and Mode Shoulder in Gaming & Gamepad card', (tester) async {
      SharedPreferences.setMockInitialValues({});
      await AutoHideTabController.instance.load();
      await VirtualGamepadLayoutController.instance.load();

      await tester.binding.setSurfaceSize(const Size(412, 915));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: const Scaffold(
            body: MonitorUiSettingsView(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final defaultAllSwitch = find.byKey(const Key('vpad_default_all_switch'));
      await tester.scrollUntilVisible(
        defaultAllSwitch,
        240,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(defaultAllSwitch, findsOneWidget);
      expect(find.text('Mode Default (Tampilkan Semua VPad)'), findsOneWidget);

      final autoHideSwitch = find.byKey(const Key('vpad_autohide_physical_switch'));
      await tester.scrollUntilVisible(
        autoHideSwitch,
        160,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(autoHideSwitch, findsOneWidget);
      expect(find.text('Auto-hide saat controller fisik nyambung'), findsOneWidget);

      final shoulderSelector = find.byKey(const Key('vpad_shoulder_mode_selector'));
      await tester.scrollUntilVisible(
        shoulderSelector,
        160,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(shoulderSelector, findsOneWidget);

      // Toggle switches and verify live updates
      await tester.tap(defaultAllSwitch);
      await tester.pumpAndSettle();
      expect(AutoHideTabController.instance.defaultFullVpadMode, isFalse);

      await tester.tap(autoHideSwitch);
      await tester.pumpAndSettle();
      expect(
        VirtualGamepadLayoutController
            .instance.activePreset.settings.autoHideWithPhysicalGamepad,
        isFalse,
      );
    });
  });
}
