import 'package:coredeck_mobile/core/auto_hide_tab_prefs.dart';
import 'package:coredeck_mobile/core/connection_manager.dart';
import 'package:coredeck_mobile/core/monitor_service.dart';
import 'package:coredeck_mobile/core/native_media_bridge.dart';
import 'package:coredeck_mobile/screens/media/second_screen_page.dart';
import 'package:coredeck_mobile/screens/settings/monitor_ui_settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('dev.coredeck/native_media');

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  group('CoreDeck v0.21.0 — Gaming, Gamepad, Gyro, Opus & Tailscale', () {
    test('AutoHideTabController persists v0.21.0 gaming prefs & keeps Mini Live HUD default OFF (D3cold-safe)', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = AutoHideTabController.instance;
      await prefs.resetDefaults();
      await prefs.load();

      // Strict v0.21.0 defaults
      expect(prefs.gamepadMode, 'auto');
      expect(prefs.rumbleEnabled, isTrue);
      expect(prefs.gyroAimMode, 'off');
      expect(prefs.gyroSensitivity, 1.0);
      expect(prefs.showMiniLiveHud, isFalse); // D3cold-safe default!
      expect(prefs.autoPauseOnGame, isFalse);

      // Mutate and persist
      await prefs.setGamepadMode('wasd');
      await prefs.setRumbleEnabled(false);
      await prefs.setGyroAimMode('hold_lt');
      await prefs.setGyroSensitivity(2.25);
      await prefs.setShowMiniLiveHud(true);
      await prefs.setAutoPauseOnGame(true);

      // Reload from SharedPreferences to prove persistence
      await prefs.load();
      expect(prefs.gamepadMode, 'wasd');
      expect(prefs.rumbleEnabled, isFalse);
      expect(prefs.gyroAimMode, 'hold_lt');
      expect(prefs.gyroSensitivity, closeTo(2.25, 0.001));
      expect(prefs.showMiniLiveHud, isTrue);
      expect(prefs.autoPauseOnGame, isTrue);

      // Invalid values normalize & clamp safely
      await prefs.setGamepadMode('invalid_mode');
      await prefs.setGyroAimMode('bogus');
      await prefs.setGyroSensitivity(99.0);
      expect(prefs.gamepadMode, 'auto');
      expect(prefs.gyroAimMode, 'off');
      expect(prefs.gyroSensitivity, AutoHideTabController.maxGyroSensitivity);

      // Reset restores D3cold-safe defaults
      await prefs.resetDefaults();
      expect(prefs.showMiniLiveHud, isFalse);
      expect(prefs.rumbleEnabled, isTrue);
      expect(prefs.gamepadMode, 'auto');
      expect(prefs.gyroAimMode, 'off');
    });

    test('ConnectionManager extracts & partitions Tailscale 100.64.0.0/10 CGNAT IPs cleanly', () async {
      SharedPreferences.setMockInitialValues({});

      expect(ConnectionManager.isTailscaleIpv4('100.64.0.1'), isTrue);
      expect(ConnectionManager.isTailscaleIpv4('100.101.42.88'), isTrue);
      expect(ConnectionManager.isTailscaleIpv4('100.127.255.254'), isTrue);

      expect(ConnectionManager.isTailscaleIpv4('100.63.255.255'), isFalse);
      expect(ConnectionManager.isTailscaleIpv4('100.128.0.1'), isFalse);
      expect(ConnectionManager.isTailscaleIpv4('192.168.1.24'), isFalse);
      expect(ConnectionManager.isTailscaleIpv4('10.0.0.5'), isFalse);
      expect(ConnectionManager.isTailscaleIpv4('not-an-ip'), isFalse);

      final extracted = ConnectionManager.extractTailscaleIpv4([
        '192.168.1.12',
        '100.88.14.9',
        '100.99.1.2',
      ]);
      expect(extracted, '100.88.14.9');
      expect(
        ConnectionManager.extractTailscaleIpv4(['192.168.1.12', '10.0.0.2']),
        isNull,
      );

      final partitioned = ConnectionManager.partitionHostCandidates(
        ['192.168.1.12', '100.88.14.9', '192.168.1.12', '192.168.0.44'],
        savedTailscaleHost: '100.77.2.5',
      );
      expect(partitioned.lanHosts, ['192.168.1.12', '192.168.0.44']);
      expect(partitioned.tailscaleHosts, ['100.88.14.9', '100.77.2.5']);

      // Persistence of saved tailscaleHost
      final cm = ConnectionManager();
      await cm.setTailscaleHost('100.91.12.34');
      expect(cm.tailscaleHost, '100.91.12.34');
      cm.dispose();

      final sp = await SharedPreferences.getInstance();
      expect(sp.getString('coredeck_tailscale_host_v1'), '100.91.12.34');
    });

    test('NativeMediaBridge forwards gamepad, rumble, gyro, and Opus encoding calls', () async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return true;
      });

      expect(await NativeMediaBridge.setGamepadCaptureEnabled(true), isTrue);
      expect(await NativeMediaBridge.setRumbleEnabled(true), isTrue);
      expect(
        await NativeMediaBridge.setGyroAimConfig(mode: 'hold_lt', sensitivity: 1.5),
        isTrue,
      );
      expect(await NativeMediaBridge.isOpusAudioSupported(), isTrue);
      expect(
        await NativeMediaBridge.startAudioPlayback(
          sampleRate: 48000,
          channels: 2,
          encoding: 'opus',
        ),
        isTrue,
      );

      expect(calls.map((c) => c.method), [
        'setGamepadCaptureEnabled',
        'setRumbleEnabled',
        'setGyroAimConfig',
        'isOpusAudioSupported',
        'audioStart',
      ]);
      expect((calls[2].arguments as Map)['mode'], 'hold_lt');
      expect((calls[4].arguments as Map)['encoding'], 'opus');
    });

    test('DisplayTouchMapper.formatMiniHudMetrics formats CPU/GPU/VRAM/FPS accurately', () {
      const snap = TelemetrySnapshot(
        cpuLoadPercent: 92.4,
        cpuTempC: 74.2,
        gpuPolled: true,
        gpuName: 'GTX 1650 Ti',
        gpuLoadPercent: 85.0,
        gpuTempC: 68.1,
        vramUsedMb: 3482,
        vramTotalMb: 4096,
        ramUsedGb: 10.2,
        ramTotalGb: 16.0,
        ramUsedPercent: 63.7,
        batteryPercent: 88,
        isAcPlugged: true,
        isCharging: false,
      );

      final hud = DisplayTouchMapper.formatMiniHudMetrics(snapshot: snap, fps: 59.8);
      expect(hud.inlineText, 'CPU 74°C 92% · GPU 68°C · VRAM 3.4G · 60 FPS');
      expect(hud.compactLines, ['CPU 74°C 92%', 'GPU 68°C', 'VRAM 3.4G', '60 FPS']);
    });

    testWidgets('MonitorUiSettingsView renders Gaming & Gamepad card cleanly with D3cold note', (tester) async {
      SharedPreferences.setMockInitialValues({});
      await AutoHideTabController.instance.resetDefaults();

      final cm = ConnectionManager();
      addTearDown(cm.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: MonitorUiSettingsView(connectionManager: cm),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Scroll the outer vertical ListView down to the Gaming & Gamepad card
      final cardFinder = find.byKey(const ValueKey('settings_gaming_gamepad_card'));
      await tester.scrollUntilVisible(
        cardFinder,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      expect(cardFinder, findsOneWidget);
      expect(find.text('Gaming & Gamepad'), findsOneWidget);
      expect(find.text('Mini Live HUD (Black Bar)'), findsOneWidget);
      expect(find.textContaining('D3cold'), findsOneWidget);
      expect(find.text('Auto-pause during games'), findsOneWidget);
    });
  });
}
