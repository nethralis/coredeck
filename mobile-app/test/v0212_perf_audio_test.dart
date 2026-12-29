import 'dart:async';
import 'dart:convert';

import 'package:coredeck_mobile/core/api_client.dart';
import 'package:coredeck_mobile/core/audio_routing_controller.dart';
import 'package:coredeck_mobile/core/auto_hide_tab_prefs.dart';
import 'package:coredeck_mobile/core/connection_manager.dart';
import 'package:coredeck_mobile/core/jarvis_controller.dart';
import 'package:coredeck_mobile/core/jarvis_intent_parser.dart';
import 'package:coredeck_mobile/core/native_media_bridge.dart';
import 'package:coredeck_mobile/screens/media/second_screen_page.dart';
import 'package:coredeck_mobile/screens/settings/monitor_ui_settings_screen.dart';
import 'package:coredeck_mobile/widgets/jarvis_overlay.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const mediaChannel = MethodChannel('dev.coredeck/native_media');
  const audioPcmChannel = BasicMessageChannel<ByteData?>(
    'dev.coredeck/audio_pcm',
    BinaryCodec(),
  );

  tearDown(() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(mediaChannel, null);
    messenger.setMockMessageHandler(audioPcmChannel.name, null);
  });

  group('CoreDeck v0.21.2 — Perf, Opus Gate, Gyro, Hotkeys & Error Hygiene', () {
    test('JarvisIntentParser parses do alt f4, press ctrl w, tekan alt f4 & maps pressKey/windowAction', () {
      final doAltF4 = JarvisIntentParser.parseLocal('do alt f4');
      expect(doAltF4.type, JarvisIntentType.pressKey);
      expect(doAltF4.target, 'ALT+F4');

      final bareAltF4 = JarvisIntentParser.parseLocal('alt f4');
      expect(bareAltF4.type, JarvisIntentType.pressKey);
      expect(bareAltF4.target, 'ALT+F4');

      final pressCtrlW = JarvisIntentParser.parseLocal('press ctrl w');
      expect(pressCtrlW.type, JarvisIntentType.pressKey);
      expect(pressCtrlW.target, 'CTRL+W');

      final tekanAltF4 = JarvisIntentParser.parseLocal('tekan alt f4');
      expect(tekanAltF4.type, JarvisIntentType.pressKey);
      expect(tekanAltF4.target, 'ALT+F4');

      final multiMod = JarvisIntentParser.parseLocal('hit ctrl shift esc');
      expect(multiMod.type, JarvisIntentType.pressKey);
      expect(multiMod.target, 'CTRL+SHIFT+ESC');

      final sendEsc = JarvisIntentParser.parseLocal('send esc');
      expect(sendEsc.type, JarvisIntentType.pressKey);
      expect(sendEsc.target, 'ESC');

      // fromNaraJson maps pressKey & windowAction cleanly
      final fromPressKey = JarvisIntentParser.fromNaraJson('do alt f4', {
        'ok': true,
        'intent': 'pressKey',
        'target': 'ALT+F4',
      });
      expect(fromPressKey, isNotNull);
      expect(fromPressKey!.type, JarvisIntentType.pressKey);
      expect(fromPressKey.target, 'ALT+F4');

      final fromWindowAction = JarvisIntentParser.fromNaraJson('minimize', {
        'ok': true,
        'intent': 'window_action',
        'target': 'minimize',
      });
      expect(fromWindowAction, isNotNull);
      expect(fromWindowAction!.type, JarvisIntentType.windowAction);
      expect(fromWindowAction.target, 'minimize');
    });

    test('JarvisController.formatUserFriendlyError strips raw CoreDeckApiException JSON payloads', () {
      final apiErr = CoreDeckApiException(
        400,
        '{"ok":false,"error":"Target aplikasi belum ditentukan."}',
      );
      final clean1 = JarvisController.formatUserFriendlyError(apiErr);
      expect(clean1, 'Target aplikasi belum ditentukan.');
      expect(clean1.contains('CoreDeckApiException'), isFalse);
      expect(clean1.contains('{'), isFalse);

      final wrapped = Exception(
        'CoreDeckApiException(400): {"ok":false,"message":"Command rejected: missing app"}',
      );
      final clean2 = JarvisController.formatUserFriendlyError(wrapped, isEnglish: true);
      expect(clean2, 'Command rejected: missing app');
      expect(clean2.contains('CoreDeckApiException'), isFalse);

      final bareJson = CoreDeckApiException(400, '{"ok":false}');
      final clean3 = JarvisController.formatUserFriendlyError(bareJson, isEnglish: false);
      expect(clean3.contains('CoreDeckApiException'), isFalse);
      expect(clean3.contains('{'), isFalse);
      expect(clean3, isNotEmpty);
    });

    test('AutoHideTabController persists gyro invertX, invertY, and deadzone with safe clamping', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = AutoHideTabController.instance;
      await prefs.resetDefaults();
      await prefs.load();

      expect(prefs.gyroInvertX, isFalse);
      expect(prefs.gyroInvertY, isFalse);
      expect(prefs.gyroDeadzone, closeTo(0.02, 0.0001));

      await prefs.setGyroInvertX(true);
      await prefs.setGyroInvertY(true);
      await prefs.setGyroDeadzone(0.08);

      // Reload from SharedPreferences to verify persistence
      await prefs.load();
      expect(prefs.gyroInvertX, isTrue);
      expect(prefs.gyroInvertY, isTrue);
      expect(prefs.gyroDeadzone, closeTo(0.08, 0.0001));

      // Clamping bounds (0.0..0.15)
      await prefs.setGyroDeadzone(0.99);
      expect(prefs.gyroDeadzone, closeTo(0.15, 0.0001));
      await prefs.setGyroDeadzone(-0.5);
      expect(prefs.gyroDeadzone, closeTo(0.0, 0.0001));

      await prefs.resetDefaults();
      expect(prefs.gyroInvertX, isFalse);
      expect(prefs.gyroInvertY, isFalse);
      expect(prefs.gyroDeadzone, closeTo(0.02, 0.0001));
    });

    test('NativeMediaBridge forwards extended gyro config, binary packets, and physical gamepad check', () async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(mediaChannel, (call) async {
        calls.add(call);
        return true;
      });

      expect(
        await NativeMediaBridge.setGyroAimConfig(
          mode: 'hold_lt',
          sensitivity: 1.8,
          invertX: true,
          invertY: true,
          deadzone: 0.05,
        ),
        isTrue,
      );
      final keyPacket = Uint8List.fromList([0x4B, 0x01, 0x1E, 0x00]);
      expect(await NativeMediaBridge.sendDisplayBinaryPacket(keyPacket), isTrue);
      expect(await NativeMediaBridge.hasPhysicalGamepad(), isTrue);

      expect(calls.map((c) => c.method), [
        'setGyroAimConfig',
        'displayStreamSendBinary',
        'hasPhysicalGamepad',
      ]);
      final gyroArgs = calls[0].arguments as Map;
      expect(gyroArgs['invertX'], isTrue);
      expect(gyroArgs['invertY'], isTrue);
      expect(gyroArgs['deadzone'], closeTo(0.05, 0.0001));
      expect((calls[1].arguments as Map)['packet'], keyPacket);
    });

    test('AudioRoutingController Opus config gate drops early binary packets and never overwrites to pcm16', () async {
      final audioStartCalls = <Map<String, dynamic>>[];
      final enqueuedPayloads = <Uint8List>[];
      final opusStartGate = Completer<bool>();

      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(mediaChannel, (call) async {
        if (call.method == 'audioStart') {
          audioStartCalls.add(Map<String, dynamic>.from(call.arguments as Map));
          return opusStartGate.future;
        }
        return true;
      });
      messenger.setMockMessageHandler(audioPcmChannel.name, (ByteData? message) async {
        if (message != null) {
          enqueuedPayloads.add(
            message.buffer.asUint8List(message.offsetInBytes, message.lengthInBytes),
          );
        }
        return null;
      });

      final cm = ConnectionManager();
      final audioCtrl = AudioRoutingController(cm);
      final wsStream = StreamController<dynamic>();
      addTearDown(() async {
        await wsStream.close();
        audioCtrl.dispose();
        cm.dispose();
      });

      audioCtrl.attachTestAudioStream(wsStream.stream, mode: AudioRoutingMode.phone, requestOpus: true);

      // Packet #1 arrives BEFORE audio_config — MUST be dropped and NEVER trigger pcm16!
      wsStream.add(Uint8List.fromList([0xF8, 0x11, 0x22, 0x33, 0x44]));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(audioStartCalls, isEmpty);
      expect(enqueuedPayloads, isEmpty);

      // Server sends audio_config(opus); startAudioPlayback('opus') is now in-flight
      wsStream.add(jsonEncode({
        'type': 'audio_config',
        'sampleRate': 48000,
        'channels': 2,
        'encoding': 'opus',
        'mode': 'phone',
      }));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(audioStartCalls.length, 1);
      expect(audioStartCalls.first['encoding'], 'opus');

      // Packet #2 arrives WHILE startAudioPlayback('opus') is still awaiting — MUST be dropped!
      wsStream.add(Uint8List.fromList([0xF8, 0x55, 0x66, 0x77]));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(audioStartCalls.length, 1, reason: 'Must NEVER fallback-overwrite to pcm16');
      expect(enqueuedPayloads, isEmpty);

      // Complete Opus AudioTrack init
      opusStartGate.complete(true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(audioCtrl.activeEncoding, 'opus');

      // Packet #3 arrives AFTER Opus init completes — MUST be enqueued cleanly!
      final pkt3 = Uint8List.fromList([0xF8, 0xAA, 0xBB, 0xCC, 0xDD]);
      wsStream.add(pkt3);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(audioStartCalls.length, 1);
      expect(enqueuedPayloads.length, 1);
      expect(enqueuedPayloads.first, pkt3);
    });

    test('DisplayTouchMapper.computeRollingFps calculates rolling 1.0s displayed FPS accurately', () {
      final timestamps = <int>[];
      // Simulate 60 frames over 1.0 second (every 16,667 us)
      for (int i = 0; i < 60; i++) {
        timestamps.add(1000000 + i * 16667);
      }
      final fps = DisplayTouchMapper.computeRollingFps(timestamps, 2000000);
      expect(fps, isNotNull);
      expect(fps!, closeTo(60.0, 2.0));

      // Old frames outside 1s window are pruned
      final laterFps = DisplayTouchMapper.computeRollingFps(timestamps, 3500000);
      expect(laterFps, isNull);
    });

    testWidgets('NaraGlassOrb disables BackdropFilter when enableBackdropBlur is false (Monitor Mode)', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 64,
                height: 64,
                child: NaraGlassOrb(
                  t: 0.4,
                  ampScale: 0.2,
                  isIdle: true,
                  isAmber: false,
                  primaryColor: Color(0xFF10B981),
                  enableBackdropBlur: false,
                ),
              ),
            ),
          ),
        ),
      );
      expect(find.byType(BackdropFilter), findsNothing);

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 64,
                height: 64,
                child: NaraGlassOrb(
                  t: 0.4,
                  ampScale: 0.2,
                  isIdle: true,
                  isAmber: false,
                  primaryColor: Color(0xFF10B981),
                  enableBackdropBlur: true,
                ),
              ),
            ),
          ),
        ),
      );
      expect(find.byType(BackdropFilter), findsOneWidget);
    });

    testWidgets('MonitorUiSettingsView exposes full Gyro Aiming controls and Virtual Pad editor hook', (tester) async {
      SharedPreferences.setMockInitialValues({});
      await AutoHideTabController.instance.resetDefaults();
      await AutoHideTabController.instance.setGyroAimMode('hold_lt');

      var editorOpened = false;
      final cm = ConnectionManager();
      addTearDown(cm.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: MonitorUiSettingsView(
              connectionManager: cm,
              onOpenVirtualPadEditor: () => editorOpened = true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final editorBtn = find.byKey(const Key('open_virtual_pad_editor_btn'));
      await tester.scrollUntilVisible(
        editorBtn,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      expect(find.text('Hold-to-Aim'), findsWidgets);
      expect(find.text('Always-On'), findsOneWidget);
      expect(find.byKey(const Key('gyro_invert_x_switch')), findsOneWidget);
      expect(find.byKey(const Key('gyro_invert_y_switch')), findsOneWidget);
      expect(find.text('Deadzone Gyro'), findsOneWidget);
      expect(find.text('Atur Layout & Remap Virtual Pad'), findsOneWidget);

      await tester.tap(editorBtn);
      await tester.pump();
      expect(editorOpened, isTrue);
    });
  });
}
