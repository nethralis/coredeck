import 'package:coredeck_mobile/core/native_media_bridge.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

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
  });
}
