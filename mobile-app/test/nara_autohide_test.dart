import 'package:coredeck_mobile/core/auto_hide_tab_prefs.dart';
import 'package:coredeck_mobile/core/connection_manager.dart';
import 'package:coredeck_mobile/core/jarvis_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AutoHideTabController', () {
    test('loads enlarged defaults and clamps/persists custom size & opacity', () async {
      SharedPreferences.setMockInitialValues({});
      final ctrl = AutoHideTabController.instance;
      await ctrl.resetDefaults();

      expect(ctrl.height, AutoHideTabController.defaultHeight);
      expect(ctrl.width, AutoHideTabController.defaultWidth);
      expect(ctrl.opacity, AutoHideTabController.defaultOpacity);

      await ctrl.setHeight(999);
      expect(ctrl.height, AutoHideTabController.maxHeight);
      await ctrl.setHeight(10);
      expect(ctrl.height, AutoHideTabController.minHeight);

      await ctrl.setWidth(20);
      expect(ctrl.width, AutoHideTabController.maxWidth);
      await ctrl.setWidth(4);
      expect(ctrl.width, AutoHideTabController.minWidth);

      await ctrl.setOpacity(0.85);
      expect(ctrl.opacity, closeTo(0.85, 0.001));

      await ctrl.load();
      expect(ctrl.height, AutoHideTabController.minHeight);
      expect(ctrl.width, AutoHideTabController.minWidth);
      expect(ctrl.opacity, closeTo(0.85, 0.001));

      await ctrl.resetDefaults();
    });
  });

  group('JarvisController Hold-to-Talk & strict wake-word', () {
    test('defaults to holdToTalk and wakeWord OFF, persists mode toggle', () async {
      SharedPreferences.setMockInitialValues({});
      final cm = ConnectionManager();
      final jarvis = JarvisController(cm);
      addTearDown(() {
        jarvis.dispose();
        cm.dispose();
      });

      await jarvis.load();
      expect(jarvis.inputMode, NaraInputMode.holdToTalk);
      expect(jarvis.isHoldToTalk, isTrue);
      expect(jarvis.wakeWordEnabled, isFalse);

      await jarvis.setInputMode(NaraInputMode.tapToToggle);
      expect(jarvis.isHoldToTalk, isFalse);

      final jarvis2 = JarvisController(cm);
      addTearDown(jarvis2.dispose);
      await jarvis2.load();
      expect(jarvis2.inputMode, NaraInputMode.tapToToggle);
    });

    test('matchesStrictWakeWord enforces word boundary', () {
      expect(JarvisController.matchesStrictWakeWord('Nara'), isTrue);
      expect(JarvisController.matchesStrictWakeWord('hai nara tolong buka youtube'), isTrue);
      expect(JarvisController.matchesStrictWakeWord('hey, nara!'), isTrue);
      expect(JarvisController.matchesStrictWakeWord('banaran'), isFalse);
      expect(JarvisController.matchesStrictWakeWord('narasi berita hari ini'), isFalse);
      expect(JarvisController.matchesStrictWakeWord('penarahan'), isFalse);
    });
  });
}
