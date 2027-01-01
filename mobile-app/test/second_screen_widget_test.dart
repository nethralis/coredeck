import 'package:coredeck_mobile/core/auto_hide_tab_prefs.dart';
import 'package:coredeck_mobile/core/connection_manager.dart';
import 'package:coredeck_mobile/screens/media/second_screen_page.dart';
import 'package:coredeck_mobile/theme/coredeck_theme.dart';
import 'package:coredeck_mobile/widgets/liquid_hold_button.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'SecondScreenPage renders cleanly in landscapeLeft and landscapeRight with zero ParentDataWidget/FlutterError',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});

      final flutterErrors = <FlutterErrorDetails>[];
      final oldOnError = FlutterError.onError;
      FlutterError.onError = (details) {
        flutterErrors.add(details);
      };

      final cm = ConnectionManager();
      addTearDown(() {
        FlutterError.onError = oldOnError;
        cm.dispose();
      });

      await tester.binding.setSurfaceSize(const Size(915, 412));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      // Pump in landscapeLeft (punch-hole on left)
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(915, 412),
            padding: EdgeInsets.only(left: 36),
            viewPadding: EdgeInsets.only(left: 36),
          ),
          child: MaterialApp(
            home: SecondScreenPage(connectionManager: cm),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 150));

      expect(tester.takeException(), isNull);
      expect(flutterErrors, isEmpty, reason: 'Zero FlutterError/ParentDataWidget errors in landscapeLeft');

      // Flip 180deg to landscapeRight (punch-hole on right)
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(915, 412),
            padding: EdgeInsets.only(right: 36),
            viewPadding: EdgeInsets.only(right: 36),
          ),
          child: MaterialApp(
            home: SecondScreenPage(connectionManager: cm),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 150));

      expect(tester.takeException(), isNull);
      expect(flutterErrors, isEmpty, reason: 'Zero FlutterError/ParentDataWidget errors in landscapeRight');

      // Tear down cleanly before pending timers
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 4));
    },
  );

  testWidgets(
    'SecondScreenPage Quick Controls shows all rows unclipped with LiquidHoldButton, collapsed toolbar & width-matched RTSS/Ping cards',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      await AutoHideTabController.instance.resetDefaults();
      await AutoHideTabController.instance.setShowMiniLiveHud(true);

      final flutterErrors = <FlutterErrorDetails>[];
      final oldOnError = FlutterError.onError;
      FlutterError.onError = (details) {
        flutterErrors.add(details);
      };

      final cm = ConnectionManager();
      addTearDown(() async {
        FlutterError.onError = oldOnError;
        await AutoHideTabController.instance.resetDefaults();
        cm.dispose();
      });

      await tester.binding.setSurfaceSize(const Size(915, 412));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(size: Size(915, 412)),
          child: MaterialApp(
            theme: CoreDeckTheme.buildTheme(AppThemePreset.charcoal),
            home: SecondScreenPage(connectionManager: cm),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      // 1. Verify bottom-left RTSS Mini Card & Ping Card render with exact matching width
      final rtssFinder = find.byKey(const ValueKey('monitor_mini_live_hud'));
      final pingFinder = find.byKey(const ValueKey('monitor_ping_card'));
      expect(rtssFinder, findsOneWidget);
      expect(pingFinder, findsOneWidget);
      final rtssRect = tester.getRect(rtssFinder);
      final pingRect = tester.getRect(pingFinder);
      expect(
        (rtssRect.width - pingRect.width).abs(),
        lessThan(0.5),
        reason: 'RTSS Mini Card and Ping Card must match exact width',
      );

      // 2. Collapse Monitor Toolbar -> verify collapsed mini strip paints cleanly
      await tester.tap(find.byTooltip('Collapse Toolbar to Edge'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byKey(const ValueKey('toolbar_mini_strip')), findsOneWidget);

      // 3. Open Quick Controls popover -> verify ALL controls including bottom rows fit unclipped
      await tester.tap(find.byKey(const ValueKey('monitor_quick_controls_btn')));
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.byKey(const ValueKey('monitor_quick_controls_drawer')), findsOneWidget);
      expect(find.byKey(const ValueKey('quick_controls_speaker_mute_btn')), findsOneWidget);
      expect(find.byType(LiquidHoldButton), findsOneWidget);
      expect(find.text('Hold Alt+Tab'), findsOneWidget);
      expect(find.byKey(const ValueKey('quick_controls_auto_hide_cursor_toggle')), findsOneWidget);
      expect(find.byKey(const ValueKey('quick_controls_rumble_toggle')), findsOneWidget);
      expect(find.byKey(const ValueKey('quick_controls_mini_hud_toggle')), findsOneWidget);

      // Verify bottom HUD row is fully visible inside the drawer (not clipped below viewport!)
      final drawerRect = tester.getRect(find.byKey(const ValueKey('monitor_quick_controls_drawer')));
      final hudRowRect = tester.getRect(find.byKey(const ValueKey('quick_controls_mini_hud_toggle')));
      expect(
        hudRowRect.bottom,
        lessThanOrEqualTo(drawerRect.bottom + 0.5),
        reason: 'Bottom Quick Controls row must not be clipped on 412px landscape screens',
      );

      expect(tester.takeException(), isNull);
      expect(flutterErrors, isEmpty, reason: 'Zero FlutterError across toolbar, HUD & Quick Controls');

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 5));
    },
  );
}
