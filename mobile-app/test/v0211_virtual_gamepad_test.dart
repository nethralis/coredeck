import 'dart:typed_data';

import 'package:coredeck_mobile/core/auto_hide_tab_prefs.dart';
import 'package:coredeck_mobile/core/native_media_bridge.dart';
import 'package:coredeck_mobile/widgets/virtual_gamepad_overlay.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CoreDeck v0.21.1 — Silky 60fps Pacing & Virtual Touch Gamepad', () {
    test('VirtualGamepadPacketBuilder packs exact 13-byte [0x47, ...] contract & neutral', () {
      final pkt = VirtualGamepadPacketBuilder.pack(
        buttons: VirtualGamepadPacketBuilder.btnA | VirtualGamepadPacketBuilder.btnLb,
        lx: 1.0,
        ly: -0.5,
        rx: 0.0,
        ry: 0.0,
        lt: 255,
        rt: 128,
      );
      expect(pkt.length, 13);
      final bd = ByteData.sublistView(pkt);
      expect(bd.getUint8(0), 0x47);
      expect(bd.getUint16(1, Endian.little), 0x0011);
      expect(bd.getInt16(3, Endian.little), 32767);
      expect(bd.getInt16(5, Endian.little), closeTo(-16384, 2));
      expect(bd.getUint8(11), 255);
      expect(bd.getUint8(12), 128);

      final neutral = VirtualGamepadPacketBuilder.neutral();
      expect(neutral.length, 13);
      expect(neutral[0], 0x47);
      for (int i = 1; i < 13; i++) {
        expect(neutral[i], 0);
      }
    });

    test('AutoHideTabController persists virtualGamepadEnabled & preset cleanly', () async {
      SharedPreferences.setMockInitialValues({});
      final ctrl = AutoHideTabController.instance;
      await ctrl.load();
      expect(ctrl.virtualGamepadEnabled, isFalse);
      expect(ctrl.virtualGamepadPreset, 'xbox');

      await ctrl.setVirtualGamepadEnabled(true);
      await ctrl.setVirtualGamepadPreset('wuwa');
      expect(ctrl.virtualGamepadEnabled, isTrue);
      expect(ctrl.virtualGamepadPreset, 'wuwa');

      await ctrl.load();
      expect(ctrl.virtualGamepadEnabled, isTrue);
      expect(ctrl.virtualGamepadPreset, 'wuwa');

      await ctrl.setVirtualGamepadEnabled(false);
      await ctrl.setVirtualGamepadPreset('xbox');
    });

    test('NativeMediaBridge forwards fps on h264Create, h264SetTargetFps, and displayStreamSendGamepad', () async {
      final calls = <MethodCall>[];
      const channel = MethodChannel('dev.coredeck/native_media');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'h264Create') return 42;
        return true;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final texId = await NativeMediaBridge.createH264Decoder(width: 1920, height: 1080, fps: 60);
      expect(texId, 42);
      expect(calls.last.method, 'h264Create');
      expect((calls.last.arguments as Map)['fps'], 60);

      final fpsOk = await NativeMediaBridge.setH264TargetFps(30);
      expect(fpsOk, isTrue);
      expect(calls.last.method, 'h264SetTargetFps');
      expect((calls.last.arguments as Map)['fps'], 30);

      final sent = await NativeMediaBridge.sendVirtualGamepadPacket(VirtualGamepadPacketBuilder.neutral());
      expect(sent, isTrue);
      expect(calls.last.method, 'displayStreamSendGamepad');
      expect(((calls.last.arguments as Map)['packet'] as Uint8List).length, 13);
    });

    testWidgets('VirtualGamepadOverlay supports multi-touch ABXY + triggers and auto-emits neutral on dispose', (tester) async {
      final sentPackets = <Uint8List>[];
      final showOverlay = ValueNotifier<bool>(true);

      await tester.binding.setSurfaceSize(const Size(915, 412));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            backgroundColor: Colors.black,
            body: ValueListenableBuilder<bool>(
              valueListenable: showOverlay,
              builder: (_, visible, __) {
                if (!visible) return const SizedBox.shrink();
                return VirtualGamepadOverlay(
                  safeVideoRect: const Rect.fromLTWH(90, 0, 735, 412),
                  accent: const Color(0xFF10B981),
                  preset: 'wuwa',
                  onSendPacket: sentPackets.add,
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const ValueKey('vpad_left_stick')), findsOneWidget);
      expect(find.byKey(const ValueKey('vpad_btn_a')), findsOneWidget);
      expect(find.byKey(const ValueKey('vpad_btn_rt')), findsOneWidget);

      // Simultaneous multi-touch: hold A and RT at the same time
      final g1 = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('vpad_btn_a'))));
      final g2 = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('vpad_btn_rt'))));
      await tester.pump();

      expect(sentPackets, isNotEmpty);
      final latest = ByteData.sublistView(sentPackets.last);
      expect(latest.getUint8(0), 0x47);
      expect(latest.getUint16(1, Endian.little) & VirtualGamepadPacketBuilder.btnA, isNonZero);
      expect(latest.getUint8(12), 255);

      // Dispose overlay while buttons are still held -> MUST auto-emit neutral packet!
      showOverlay.value = false;
      await tester.pump();
      final afterDispose = ByteData.sublistView(sentPackets.last);
      expect(afterDispose.getUint16(1, Endian.little), 0);
      expect(afterDispose.getUint8(12), 0);

      await g1.up();
      await g2.up();
    });
  });
}
