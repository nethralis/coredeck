import 'package:coredeck_mobile/core/connection_manager.dart';
import 'package:coredeck_mobile/screens/media/second_screen_page.dart';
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
}
