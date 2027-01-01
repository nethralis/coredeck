import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:coredeck_mobile/core/audio_routing_controller.dart';
import 'package:coredeck_mobile/core/connection_manager.dart';
import 'package:coredeck_mobile/core/native_media_bridge.dart';
import 'package:coredeck_mobile/core/phone_mic_controller.dart';
import 'package:coredeck_mobile/models/virtual_gamepad_layout.dart';
import 'package:coredeck_mobile/screens/apps/apps_screen.dart';
import 'package:coredeck_mobile/widgets/virtual_gamepad_overlay.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const mediaChannel = MethodChannel('dev.coredeck/native_media');

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(mediaChannel, null);
  });

  group('CoreDeck v0.22.1 — Adaptive Audio Buffer, Bidirectional Slide Trigger & 48kHz Phone Mic', () {
    testWidgets('Slide Trigger LB<->LT and RB<->RT switches continuously & bidirectionally during a single hold', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final ctrl = VirtualGamepadLayoutController(
        storageKey: 'test_vpad_v0221_bidir_slide',
      );
      await ctrl.load();
      ctrl.updateSettings(
        ctrl.activePreset.settings.copyWith(
          shoulderMode: VirtualPadSettings.shoulderModeSlide,
        ),
      );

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

      final leftSlide = find.byKey(const ValueKey('vpad_shoulder_slide_left'));
      final rightSlide = find.byKey(const ValueKey('vpad_shoulder_slide_right'));
      expect(leftSlide, findsOneWidget);
      expect(rightSlide, findsOneWidget);

      int lastButtons() =>
          ByteData.sublistView(sent.last).getUint16(1, Endian.little);
      int lastLt() => ByteData.sublistView(sent.last).getUint8(11);
      int lastRt() => ByteData.sublistView(sent.last).getUint8(12);

      // --- LEFT: LB -> LT -> hysteresis hold -> LB -> LT -> release in ONE hold ---
      sent.clear();
      final leftOrigin = tester.getCenter(leftSlide);
      final gLeft = await tester.startGesture(leftOrigin);
      await tester.pump();
      expect(lastButtons() & VirtualGamepadPacketBuilder.btnLb, isNonZero);
      expect(lastLt(), 0);

      // Slide down >= 18px -> switches cleanly to LT (LB released)
      await gLeft.moveTo(leftOrigin + const Offset(0, 22));
      await tester.pump();
      expect(lastButtons() & VirtualGamepadPacketBuilder.btnLb, 0);
      expect(lastLt(), 255);

      // Move inside hysteresis band (14px: between 10px and 18px) -> MUST stay on LT!
      await gLeft.moveTo(leftOrigin + const Offset(0, 14));
      await tester.pump();
      expect(lastButtons() & VirtualGamepadPacketBuilder.btnLb, 0);
      expect(lastLt(), 255);

      // Slide BACK toward origin (<= 10px) WITHOUT lifting -> switches cleanly BACK to LB!
      await gLeft.moveTo(leftOrigin + const Offset(0, 6));
      await tester.pump();
      expect(lastButtons() & VirtualGamepadPacketBuilder.btnLb, isNonZero);
      expect(lastLt(), 0);

      // Slide inward (rightward >= 18px) again in the SAME hold -> switches cleanly to LT again!
      await gLeft.moveTo(leftOrigin + const Offset(22, 0));
      await tester.pump();
      expect(lastButtons() & VirtualGamepadPacketBuilder.btnLb, 0);
      expect(lastLt(), 255);

      // Release pointer -> BOTH LB and LT released immediately
      await gLeft.up();
      await tester.pump();
      expect(lastButtons() & VirtualGamepadPacketBuilder.btnLb, 0);
      expect(lastLt(), 0);

      // --- RIGHT: RB -> RT -> RB -> RT -> release in ONE hold ---
      sent.clear();
      final rightOrigin = tester.getCenter(rightSlide);
      final gRight = await tester.startGesture(rightOrigin);
      await tester.pump();
      expect(lastButtons() & VirtualGamepadPacketBuilder.btnRb, isNonZero);
      expect(lastRt(), 0);

      // Slide inward (leftward >= 18px) -> RT
      await gRight.moveTo(rightOrigin + const Offset(-22, 0));
      await tester.pump();
      expect(lastButtons() & VirtualGamepadPacketBuilder.btnRb, 0);
      expect(lastRt(), 255);

      // Slide BACK toward origin (<= 10px) -> RB
      await gRight.moveTo(rightOrigin + const Offset(-5, 0));
      await tester.pump();
      expect(lastButtons() & VirtualGamepadPacketBuilder.btnRb, isNonZero);
      expect(lastRt(), 0);

      // Slide downward (>= 18px) -> RT again
      await gRight.moveTo(rightOrigin + const Offset(0, 20));
      await tester.pump();
      expect(lastButtons() & VirtualGamepadPacketBuilder.btnRb, 0);
      expect(lastRt(), 255);

      // Release pointer -> BOTH RB and RT released
      await gRight.up();
      await tester.pump();
      expect(lastButtons() & VirtualGamepadPacketBuilder.btnRb, 0);
      expect(lastRt(), 0);

      await tester.pump(const Duration(seconds: 4));
    });

    test('NativeMediaBridge forwards adaptive transport (usb vs lan) on startAudioPlayback and 48kHz on startPhoneMicCapture', () async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(mediaChannel, (call) async {
        calls.add(call);
        return true;
      });

      expect(
        await NativeMediaBridge.startAudioPlayback(
          sampleRate: 48000,
          channels: 2,
          encoding: 'opus',
          transport: 'usb',
        ),
        isTrue,
      );
      expect(
        await NativeMediaBridge.startAudioPlayback(
          sampleRate: 48000,
          channels: 2,
          encoding: 'opus',
          transport: 'lan',
        ),
        isTrue,
      );
      expect(await NativeMediaBridge.startPhoneMicCapture(sampleRate: 48000), isTrue);
      expect(await NativeMediaBridge.startPhoneMicCapture(), isTrue);

      expect(calls.length, 4);
      expect(calls[0].method, 'audioStart');
      expect((calls[0].arguments as Map)['transport'], 'usb');
      expect((calls[0].arguments as Map)['encoding'], 'opus');

      expect(calls[1].method, 'audioStart');
      expect((calls[1].arguments as Map)['transport'], 'lan');

      expect(calls[2].method, 'micStreamStart');
      expect((calls[2].arguments as Map)['sampleRate'], 48000);

      // Default (Nara / KWS) preserves 16000 Hz cleanly
      expect(calls[3].method, 'micStreamStart');
      expect((calls[3].arguments as Map)['sampleRate'], 16000);

      // Negotiated Phone-as-Mic sample rate query + WS ingest path builder (48kHz & 16kHz fallback)
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(mediaChannel, (call) async {
        if (call.method == 'micGetSampleRate') return 16000;
        return true;
      });
      final negotiated = await NativeMediaBridge.getPhoneMicSampleRate(fallback: 48000);
      expect(negotiated, 16000);
      expect(PhoneMicController.buildMicIngestPath(48000), '/ws/mic/ingest?sampleRate=48000');
      expect(PhoneMicController.buildMicIngestPath(negotiated), '/ws/mic/ingest?sampleRate=16000');
    });

    test('AudioRoutingController builds /ws/audio with transport param and forwards usb vs lan to NativeMediaBridge', () async {
      expect(
        AudioRoutingController.buildAudioWsPath(
          mode: AudioRoutingMode.phone,
          requestOpus: true,
          transport: 'usb',
        ),
        '/ws/audio?mode=phone&codec=opus&bitrate=96&transport=usb',
      );
      expect(
        AudioRoutingController.buildAudioWsPath(
          mode: AudioRoutingMode.both,
          requestOpus: false,
          transport: 'lan',
        ),
        '/ws/audio?mode=both&transport=lan',
      );

      final audioStartCalls = <Map<String, dynamic>>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(mediaChannel, (call) async {
        if (call.method == 'audioStart') {
          audioStartCalls.add(Map<String, dynamic>.from(call.arguments as Map));
        }
        return true;
      });

      final cm = ConnectionManager();
      final audioCtrl = AudioRoutingController(cm);
      final wsUsb = StreamController<dynamic>();
      final wsLan = StreamController<dynamic>();
      addTearDown(() async {
        await wsUsb.close();
        await wsLan.close();
        audioCtrl.dispose();
        cm.dispose();
      });

      audioCtrl.attachTestAudioStream(
        wsUsb.stream,
        mode: AudioRoutingMode.phone,
        requestOpus: true,
        transportOverride: 'usb',
      );
      wsUsb.add(jsonEncode({
        'type': 'audio_config',
        'sampleRate': 48000,
        'channels': 2,
        'encoding': 'opus',
        'mode': 'phone',
      }));
      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(audioStartCalls.length, 1);
      expect(audioStartCalls.last['transport'], 'usb');

      audioCtrl.attachTestAudioStream(
        wsLan.stream,
        mode: AudioRoutingMode.both,
        requestOpus: true,
        transportOverride: 'lan',
      );
      wsLan.add(jsonEncode({
        'type': 'audio_config',
        'sampleRate': 48000,
        'channels': 2,
        'encoding': 'opus',
        'mode': 'both',
      }));
      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(audioStartCalls.length, 2);
      expect(audioStartCalls.last['transport'], 'lan');
    });

    testWidgets('AppsScreen shows subtle Loopback feedback warning ONLY when Loopback is toggled ON', (tester) async {
      final cm = ConnectionManager();
      final micCtrl = PhoneMicController(cm);
      addTearDown(() {
        micCtrl.dispose();
        cm.dispose();
      });

      await tester.binding.setSurfaceSize(const Size(412, 915));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: Scaffold(
            body: AppsScreen(
              connectionManager: cm,
              phoneMicController: micCtrl,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Scroll down to Phone-as-Mic card
      final loopbackLabel = find.text('Loopback to PC speaker');
      await tester.scrollUntilVisible(
        loopbackLabel,
        240,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      // Loopback OFF -> warning hidden
      expect(find.byKey(const ValueKey('phone_mic_loopback_warning')), findsNothing);
      expect(find.text(PhoneMicController.loopbackFeedbackWarning), findsNothing);

      // Toggle Loopback ON -> warning cleanly visible
      micCtrl.setLoopbackStateForTesting(true);
      await tester.pump();
      expect(find.byKey(const ValueKey('phone_mic_loopback_warning')), findsOneWidget);
      expect(find.text(PhoneMicController.loopbackFeedbackWarning), findsOneWidget);

      // Toggle Loopback OFF -> warning hides cleanly
      micCtrl.setLoopbackStateForTesting(false);
      await tester.pump();
      expect(find.byKey(const ValueKey('phone_mic_loopback_warning')), findsNothing);
    });
  });
}
