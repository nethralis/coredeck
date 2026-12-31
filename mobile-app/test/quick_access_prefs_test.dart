import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:coredeck_mobile/core/quick_access_prefs.dart';
import 'package:coredeck_mobile/theme/coredeck_theme.dart';
import 'package:coredeck_mobile/widgets/status_badge.dart';

void main() {
  test('QuickAccessController loads defaults, toggles actions, and keeps at least one', () async {
    SharedPreferences.setMockInitialValues({});
    final ctrl = QuickAccessController();
    await ctrl.load();

    expect(ctrl.enabled, isTrue);
    expect(ctrl.actions, contains(QuickAccessActionId.touchpad));
    expect(ctrl.actions, contains(QuickAccessActionId.micMute));
    expect(ctrl.actions, contains(QuickAccessActionId.screenshot));

    await ctrl.toggleAction(QuickAccessActionId.audioMixer, true);
    expect(ctrl.actions, contains(QuickAccessActionId.audioMixer));

    // Removing all except one keeps the final action active
    for (final id in List.of(ctrl.actions)) {
      await ctrl.toggleAction(id, false);
    }
    expect(ctrl.actions.length, 1);

    // Position clamps safely within viewport bounds
    await ctrl.setNormalizedPosition(2.0, -1.0);
    expect(ctrl.normX, inInclusiveRange(0.0, 1.0));
    expect(ctrl.normY, inInclusiveRange(0.0, 1.0));
  });

  test('StatusBadge latency color thresholds match sage/amber/terracotta', () {
    expect(StatusBadge.latencyColorFor(12), QoveSemanticColors.good);
    expect(StatusBadge.latencyColorFor(95), QoveSemanticColors.moderate);
    expect(StatusBadge.latencyColorFor(220), QoveSemanticColors.danger);
  });
}
