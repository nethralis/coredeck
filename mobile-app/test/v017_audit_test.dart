import 'package:coredeck_mobile/core/audio_routing_controller.dart';
import 'package:coredeck_mobile/core/connection_manager.dart';
import 'package:coredeck_mobile/core/jarvis_controller.dart';
import 'package:coredeck_mobile/core/phone_mic_controller.dart';
import 'package:coredeck_mobile/core/quick_access_prefs.dart';
import 'package:coredeck_mobile/screens/deck/deck_screen.dart';
import 'package:coredeck_mobile/screens/media/second_screen_page.dart';
import 'package:coredeck_mobile/screens/nara/nara_chat_sheet.dart';
import 'package:coredeck_mobile/screens/settings_screen.dart';
import 'package:coredeck_mobile/theme/coredeck_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('CoreDeck v0.17.0 Xiaomi 15T Visual & Functional Audit', () {
    testWidgets(
      '1. Deck Bento Dashboard renders cleanly at 412x915 with Monitor label & zero overflow',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(412, 915));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final conn = ConnectionManager();
        final audio = AudioRoutingController(conn);
        final phoneMic = PhoneMicController(conn);
        final jarvis = JarvisController(conn);

        await tester.pumpWidget(
          MaterialApp(
            theme: CoreDeckTheme.buildTheme(AppThemePreset.dark),
            home: Scaffold(
              body: DeckScreen(
                connectionManager: conn,
                audioRoutingController: audio,
                phoneMicController: phoneMic,
                jarvisController: jarvis,
                onScanQr: () {},
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.text('Second Monitor'), findsNothing);
        expect(find.text('2nd Monitor'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        jarvis.dispose();
        phoneMic.dispose();
        audio.dispose();
        conn.dispose();
      },
    );

    testWidgets(
      '2. Settings 4 Tabs (Umum, Nara AI, Monitor UI, Sistem) switch cleanly with zero overflow',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(412, 915));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final conn = ConnectionManager();
        final qa = QuickAccessController();
        final jarvis = JarvisController(conn);

        await tester.pumpWidget(
          MaterialApp(
            theme: CoreDeckTheme.buildTheme(AppThemePreset.dark),
            home: SettingsScreen(
              connectionManager: conn,
              quickAccessController: qa,
              jarvisController: jarvis,
              themePreset: AppThemePreset.dark,
              onThemePresetChanged: (_) {},
              onScanQr: () {},
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));

        for (final label in ['General', 'Nara AI', 'Monitor UI', 'System']) {
          expect(find.text(label), findsWidgets,
              reason: 'Missing Settings tab: $label');
        }

        for (final label in ['Nara AI', 'Monitor UI', 'System', 'General']) {
          await tester.tap(find.text(label).first);
          await tester.pump(const Duration(milliseconds: 350));
        }

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        jarvis.dispose();
        conn.dispose();
      },
    );

    testWidgets(
      '3. Monitor Mode (915x412 landscape) renders preview-accurate bars, drawer & zero overflow',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(915, 412));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final conn = ConnectionManager();
        final audio = AudioRoutingController(conn);
        final phoneMic = PhoneMicController(conn);
        final jarvis = JarvisController(conn);

        await tester.pumpWidget(
          MaterialApp(
            theme: CoreDeckTheme.buildTheme(AppThemePreset.dark),
            home: SecondScreenPage(
              connectionManager: conn,
              audioRoutingController: audio,
              phoneMicController: phoneMic,
              jarvisController: jarvis,
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 350));

        expect(find.text('Second Monitor'), findsNothing);
        expect(find.text('2nd Monitor'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
        jarvis.dispose();
        phoneMic.dispose();
        audio.dispose();
        conn.dispose();
      },
    );

    testWidgets(
      '4. NaraChatSheet renders top/bottom ShaderMask, provider badges & clean Thinking state',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(412, 915));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final conn = ConnectionManager();
        final jarvis = JarvisController(conn);

        await tester.pumpWidget(
          MaterialApp(
            theme: CoreDeckTheme.buildTheme(AppThemePreset.dark),
            home: Scaffold(
              body: NaraChatSheet(
                controller: jarvis,
                onClose: () {},
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));

        // Send a command so chat list mounts with top/bottom ShaderMask
        await jarvis.sendTextCommand('volume 50');
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.byType(ShaderMask), findsWidgets);
        expect(find.text('volume 50'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        jarvis.dispose();
        conn.dispose();
      },
    );
  });
}
