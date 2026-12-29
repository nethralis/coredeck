import 'package:coredeck_mobile/core/connection_manager.dart';
import 'package:coredeck_mobile/core/jarvis_controller.dart';
import 'package:coredeck_mobile/core/native_media_bridge.dart';
import 'package:coredeck_mobile/screens/media/second_screen_page.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('dev.coredeck/native_media');

  tearDown(() {
    NativeMediaBridge.setDisplayStreamCallbacks();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  group('CoreDeck v0.20.0 — Zero-Latency Native Display Stream & A/V Sync Bridge', () {
    test('NativeMediaBridge starts, sends text, and stops native display stream over MethodChannel', () async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'displayStreamStart') return true;
        if (call.method == 'displayStreamSendText') return true;
        if (call.method == 'displayStreamStop') return true;
        return null;
      });

      final started = await NativeMediaBridge.startNativeDisplayStream(
        url: 'ws://127.0.0.1:51820/ws/display/stream?display=0&fps=60&codec=h264&transport=usb',
        headers: const {'X-CoreDeck-Client': 'c1'},
      );
      expect(started, isTrue);

      final sent = await NativeMediaBridge.sendNativeDisplayStreamText('{"type":"request_idr"}');
      expect(sent, isTrue);

      await NativeMediaBridge.stopNativeDisplayStream();

      expect(calls.map((c) => c.method), [
        'displayStreamStart',
        'displayStreamSendText',
        'displayStreamStop',
      ]);
      expect((calls.first.arguments as Map)['url'], contains('transport=usb'));
    });

    test('NativeMediaBridge dispatches native displayStreamText, firstFrame, and closed callbacks', () async {
      String? receivedText;
      var firstFrameCount = 0;
      String? closeReason;

      NativeMediaBridge.setDisplayStreamCallbacks(
        onText: (t) => receivedText = t,
        onFirstFrame: () => firstFrameCount++,
        onClosed: (r) => closeReason = r,
      );

      final codec = const StandardMethodCodec();
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

      await messenger.handlePlatformMessage(
        channel.name,
        codec.encodeMethodCall(const MethodCall('displayStreamText', '{"type":"display_info","codec":"h264"}')),
        (_) {},
      );
      await messenger.handlePlatformMessage(
        channel.name,
        codec.encodeMethodCall(const MethodCall('displayStreamFirstFrame', null)),
        (_) {},
      );
      await messenger.handlePlatformMessage(
        channel.name,
        codec.encodeMethodCall(const MethodCall('displayStreamClosed', 'eof')),
        (_) {},
      );

      expect(receivedText, '{"type":"display_info","codec":"h264"}');
      expect(firstFrameCount, 1);
      expect(closeReason, 'eof');
    });

    test('v0.20.1: EMA Ping smoothing, garbage utterance filter, vocal ZCR, and Auto Barge-In default OFF', () async {
      SharedPreferences.setMockInitialValues({});

      // EMA smoothing dampens sudden 120ms Wi-Fi spike smoothly
      final s1 = DisplayTouchMapper.smoothPingEma(null, 12);
      expect(s1, 12.0);
      final s2 = DisplayTouchMapper.smoothPingEma(s1, 120);
      expect(s2, closeTo(42.24, 0.1));
      final s3 = DisplayTouchMapper.smoothPingEma(s2, 12);
      expect(s3!, lessThan(35.0));

      // Garbage utterance silent filter
      expect(JarvisController.isGarbageUtterance('<noise>'), isTrue);
      expect(JarvisController.isGarbageUtterance('...?!'), isTrue);
      expect(JarvisController.isGarbageUtterance('a'), isTrue);
      expect(JarvisController.isGarbageUtterance('[music]'), isTrue);
      expect(JarvisController.isGarbageUtterance('buka youtube'), isFalse);

      // Vocal ZCR filter rejects steady fan hiss (>0.30) and low hum (<0.015)
      expect(JarvisController.isVocalZcr(0.08), isTrue);
      expect(JarvisController.isVocalZcr(0.42), isFalse);
      expect(JarvisController.isVocalZcr(0.004), isFalse);

      // Hands-Free Auto Barge-In defaults OFF and persists toggle
      final conn = ConnectionManager();
      final ctrl = JarvisController(conn);
      expect(ctrl.handsFreeAutoBargeInEnabled, isFalse);
      await ctrl.setHandsFreeAutoBargeInEnabled(true);
      expect(ctrl.handsFreeAutoBargeInEnabled, isTrue);

      // Non-vocal ZCR fan hiss never opens Hands-Free gate even above threshold
      await ctrl.setInputMode(NaraInputMode.handsFree);
      for (int i = 0; i < 8; i++) {
        ctrl.processHandsFreeMicLevel(0.25, zcr: 0.45);
      }
      expect(ctrl.isHandsFreeActiveTurn, isFalse);

      ctrl.dispose();
      conn.dispose();
    });
  });
}
