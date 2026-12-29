import 'dart:typed_data';

import 'package:coredeck_mobile/models/virtual_gamepad_layout.dart';
import 'package:coredeck_mobile/screens/settings/virtual_gamepad_editor_screen.dart';
import 'package:coredeck_mobile/widgets/virtual_gamepad_overlay.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CoreDeck v0.21.2 — Pro Virtual Pad, Radial D-Pad & Fullscreen Editor', () {
    test('VirtualGamepadLayoutController ships Default-only built-in preset, CRUD, persistence & 0x4B packing', () async {
      SharedPreferences.setMockInitialValues({});
      final ctrl = VirtualGamepadLayoutController(storageKey: 'test_vpad_crud_v1');
      await ctrl.load();

      // Clean Default-only built-in preset
      final ids = ctrl.presets.map((p) => p.id).toList();
      expect(ids, orderedEquals(<String>['default']));
      expect(ctrl.activePresetId, 'default');
      expect(ctrl.activePreset.name, 'Default');

      // Manual remap to PC keyboard/mouse (0x4B) works cleanly
      ctrl.updateControl(
        ctrl.activePreset.control(VirtualControlId.btnA).copyWith(
              binding: const VirtualControlBinding.key(0x20, 'Space'),
            ),
      );
      ctrl.updateControl(
        ctrl.activePreset.control(VirtualControlId.btnRt).copyWith(
              binding: const VirtualControlBinding.mouse(1, 'LMB'),
            ),
      );
      expect(ctrl.activePreset.control(VirtualControlId.btnA).binding.type, 'key');
      expect(ctrl.activePreset.control(VirtualControlId.btnA).binding.code, 0x20); // Space
      expect(ctrl.activePreset.control(VirtualControlId.btnRt).binding.type, 'mouse');
      expect(ctrl.activePreset.control(VirtualControlId.btnRt).binding.code, 1); // LMB

      // Pack 0x4B direct input packets
      expect(ctrl.packDirectInputPacket(0, 0x20, true), Uint8List.fromList([0x4B, 0, 0x20, 1]));
      expect(ctrl.packDirectInputPacket(1, 2, false), Uint8List.fromList([0x4B, 1, 2, 0]));
      expect(ctrl.packDirectInputPacket(2, 0, false), Uint8List.fromList([0x4B, 2, 0, 0]));
      expect(
        VirtualGamepadPacketBuilder.packMouseDelta(-18, 9),
        Uint8List.fromList([0x4D, 0xEE, 0xFF, 0x09, 0x00]),
      );

      // Modify a control and Save As custom preset
      final btnA = ctrl.activePreset.control(VirtualControlId.btnA);
      ctrl.updateControl(btnA.copyWith(scale: 1.45, opacity: 0.70, behavior: VirtualButtonBehavior.turbo));
      final custom = await ctrl.savePresetAs('My Boss Layout');
      expect(custom.isBuiltIn, isFalse);
      expect(custom.name, 'My Boss Layout');
      expect(ctrl.activePresetId, custom.id);

      // Rename custom preset
      expect(await ctrl.renamePreset(custom.id, 'Raid Setup'), isTrue);
      expect(ctrl.activePreset.name, 'Raid Setup');
      // Cannot rename or delete built-in Default preset
      expect(await ctrl.renamePreset('default', 'Nope'), isFalse);
      expect(await ctrl.deletePreset('default'), isFalse);

      // Reload fresh controller from SharedPreferences -> persists custom preset & active ID
      final reloaded = VirtualGamepadLayoutController(storageKey: 'test_vpad_crud_v1');
      await reloaded.load();
      expect(reloaded.activePresetId, custom.id);
      expect(reloaded.activePreset.name, 'Raid Setup');
      expect(reloaded.activePreset.control(VirtualControlId.btnA).scale, closeTo(1.45, 0.001));
      expect(reloaded.activePreset.control(VirtualControlId.btnA).behavior, VirtualButtonBehavior.turbo);

      // Reset current preset restores default scale/behavior
      await reloaded.resetCurrentPreset();
      expect(reloaded.activePreset.control(VirtualControlId.btnA).scale, closeTo(1.0, 0.001));
      expect(reloaded.activePreset.control(VirtualControlId.btnA).behavior, VirtualButtonBehavior.hold);

      // Delete custom preset falls back to default
      expect(await reloaded.deletePreset(custom.id), isTrue);
      expect(reloaded.activePresetId, 'default');
      expect(reloaded.presetById(custom.id), isNull);
    });

    testWidgets('Center Hold-and-Drag Radial D-Pad continuously holds direction until finger lifts (XInput & 0x4B)', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final ctrl = VirtualGamepadLayoutController(storageKey: 'test_vpad_radial_v1');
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

      // 1. Xbox preset: hold center dot & drag right -> holds XInput DPadRight until release
      final radialFinder = find.byKey(const ValueKey('vpad_center_radial_dpad'));
      expect(radialFinder, findsOneWidget);

      final center = tester.getCenter(radialFinder);
      final gesture = await tester.startGesture(center);
      await tester.pump();
      expect(find.byKey(const ValueKey('vpad_radial_dpad_ring')), findsOneWidget);

      await gesture.moveTo(center + const Offset(36, 0));
      await tester.pump(const Duration(milliseconds: 200));

      // Must continuously hold DPadRight (0x2000) while finger stays dragged!
      final lastXbox = ByteData.sublistView(sent.last);
      expect(lastXbox.getUint8(0), 0x47);
      expect(lastXbox.getUint16(1, Endian.little) & VirtualGamepadPacketBuilder.btnDpadRight, isNonZero);

      // Lift finger -> releases DPadRight and closes radial ring
      await gesture.up();
      await tester.pump();
      expect(find.byKey(const ValueKey('vpad_radial_dpad_ring')), findsNothing);
      final afterRelease = ByteData.sublistView(sent.last);
      expect(afterRelease.getUint16(1, Endian.little) & VirtualGamepadPacketBuilder.btnDpadRight, 0);

      // 2. Remapped PC key radial: hold center dot & drag UP -> holds 0x4B key '1' (0x31) until release!
      sent.clear();
      ctrl.updateControl(
        ctrl.activePreset.control(VirtualControlId.centerRadialDpad).copyWith(
              binding: const VirtualControlBinding.key(0x31, '1-4'),
              radialBindings: const [
                VirtualControlBinding.key(0x31, '1'),
                VirtualControlBinding.key(0x32, '2'),
                VirtualControlBinding.key(0x33, '3'),
                VirtualControlBinding.key(0x34, '4'),
              ],
            ),
      );
      await tester.pump();

      final keyRadialCenter = tester.getCenter(radialFinder);
      final g2 = await tester.startGesture(keyRadialCenter);
      await tester.pump();
      await g2.moveTo(keyRadialCenter + const Offset(0, -36));
      await tester.pump(const Duration(milliseconds: 150));

      expect(sent, anyElement(orderedEquals(<int>[0x4B, 0, 0x31, 1])));
      expect(sent, isNot(anyElement(orderedEquals(<int>[0x4B, 0, 0x31, 0]))));

      await g2.up();
      await tester.pump();
      expect(sent.last, orderedEquals(<int>[0x4B, 0, 0x31, 0]));

      // Clear idle dim timer cleanly before test ends
      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets('VirtualGamepadOverlay supports Toggle & Turbo behaviors, Auto-Hide, and 0x4B+0x47 dispose', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final ctrl = VirtualGamepadLayoutController(storageKey: 'test_vpad_behaviors_v1');
      await ctrl.load();

      // Configure btnX = Toggle (XInput X) and btnY = Turbo (PC key 'E' 0x45 via 0x4B)
      ctrl.updateControl(
        ctrl.activePreset.control(VirtualControlId.btnX).copyWith(
              behavior: VirtualButtonBehavior.toggle,
            ),
      );
      ctrl.updateControl(
        ctrl.activePreset.control(VirtualControlId.btnY).copyWith(
              binding: const VirtualControlBinding.key(0x45, 'E'),
              behavior: VirtualButtonBehavior.turbo,
            ),
      );

      final sent = <Uint8List>[];
      final physicalConnected = ValueNotifier<bool>(false);
      final mountedOverlay = ValueNotifier<bool>(true);

      await tester.binding.setSurfaceSize(const Size(915, 412));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            backgroundColor: Colors.black,
            body: ValueListenableBuilder<bool>(
              valueListenable: mountedOverlay,
              builder: (_, show, __) {
                if (!show) return const SizedBox.shrink();
                return ValueListenableBuilder<bool>(
                  valueListenable: physicalConnected,
                  builder: (_, hasPhys, __) {
                    return VirtualGamepadOverlay(
                      safeVideoRect: const Rect.fromLTWH(90, 0, 735, 412),
                      accent: const Color(0xFF10B981),
                      layoutController: ctrl,
                      physicalGamepadConnected: hasPhys,
                      onSendPacket: sent.add,
                    );
                  },
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();

      // 1. Toggle behavior: tap X -> stays latched ON after finger lifts!
      final xCenter = tester.getCenter(find.byKey(const ValueKey('vpad_btn_x')));
      final tap1 = await tester.startGesture(xCenter);
      await tester.pump();
      await tap1.up();
      await tester.pump();

      expect(
        ByteData.sublistView(sent.last).getUint16(1, Endian.little) &
            VirtualGamepadPacketBuilder.btnX,
        isNonZero,
      );

      // Tap X again -> releases OFF!
      final tap2 = await tester.startGesture(xCenter);
      await tester.pump();
      await tap2.up();
      await tester.pump();

      expect(
        ByteData.sublistView(sent.last).getUint16(1, Endian.little) &
            VirtualGamepadPacketBuilder.btnX,
        0,
      );

      // 2. Turbo behavior: hold Y (key 'E' 0x45) -> emits multiple down/up pulses!
      sent.clear();
      final yCenter = tester.getCenter(find.byKey(const ValueKey('vpad_btn_y')));
      final turboHold = await tester.startGesture(yCenter);
      await tester.pump(const Duration(milliseconds: 220));

      final keyDownCount = sent
          .where((p) => p.length == 4 && p[0] == 0x4B && p[1] == 0 && p[2] == 0x45 && p[3] == 1)
          .length;
      final keyUpCount = sent
          .where((p) => p.length == 4 && p[0] == 0x4B && p[1] == 0 && p[2] == 0x45 && p[3] == 0)
          .length;
      expect(keyDownCount, greaterThanOrEqualTo(2));
      expect(keyUpCount, greaterThanOrEqualTo(2));

      await turboHold.up();
      await tester.pump();

      // 3. Auto-Hide when physical gamepad connects
      physicalConnected.value = true;
      await tester.pump();
      expect(find.byKey(const ValueKey('virtual_gamepad_auto_hidden')), findsOneWidget);
      physicalConnected.value = false;
      await tester.pump();

      // 4. Dispose MUST emit BOTH 0x4B release-all AND 0x47 neutral
      sent.clear();
      mountedOverlay.value = false;
      await tester.pump();
      expect(sent, anyElement(orderedEquals(<int>[0x4B, 2, 0, 0])));
      expect(sent.last.length, 13);
      expect(sent.last[0], 0x47);
    });

    testWidgets('VirtualGamepadEditorScreen renders cleanly in 915x412 landscape with zero overflow, Pro Settings & Remap', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final ctrl = VirtualGamepadLayoutController(storageKey: 'test_vpad_editor_ui_v1');
      await ctrl.load();

      await tester.binding.setSurfaceSize(const Size(915, 412));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: VirtualGamepadEditorScreen(
            controller: ctrl,
            lockLandscape: false,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Verify zero overflow & core controls present
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('virtual_gamepad_editor_screen')), findsOneWidget);
      expect(find.byKey(const ValueKey('vpad_editor_canvas')), findsOneWidget);
      expect(find.byKey(const ValueKey('vpad_editor_save_exit')), findsOneWidget);
      expect(find.byKey(const ValueKey('editor_ctrl_centerRadialDpad')), findsOneWidget);

      // Open Pro Settings drawer cleanly without overflow
      await tester.tap(find.byKey(const ValueKey('vpad_editor_pro_settings')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('vpad_editor_pro_settings_drawer')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Close Pro Settings drawer
      await tester.tap(find.byKey(const ValueKey('vpad_editor_pro_settings')));
      await tester.pumpAndSettle();

      // Open Manual Remap dialog for selected control (btnA) -> bind to PC Key 'Space'
      await tester.tap(find.byKey(const ValueKey('vpad_editor_remap_btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('PC Key / Mouse'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Space'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Apply'));
      await tester.pumpAndSettle();

      expect(ctrl.activePreset.control(VirtualControlId.btnA).binding.type, 'key');
      expect(ctrl.activePreset.control(VirtualControlId.btnA).binding.code, 0x20);
      expect(tester.takeException(), isNull);
    });
  });
}
