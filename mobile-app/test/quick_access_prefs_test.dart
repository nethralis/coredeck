import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:coredeck_mobile/core/quick_access_prefs.dart';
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
    expect(ctrl.normY, inInclusiveRange(0.08, 0.92));
  });

  test('StatusBadge latency color thresholds match green/yellow/red', () {
    expect(StatusBadge.latencyColorFor(12), const Color(0xFF10B981));
    expect(StatusBadge.latencyColorFor(95), const Color(0xFFF59E0B));
    expect(StatusBadge.latencyColorFor(220), const Color(0xFFEF4444));
  });
}
