import 'package:flutter_test/flutter_test.dart';

import 'package:coredeck_mobile/core/guard_service.dart';

void main() {
  test('GuardStatusModel parses config, alarm state, and alert list', () {
    final status = GuardStatusModel.fromJson({
      'config': {
        'enabled': true,
        'alertOnUnlock': true,
        'alertOnUsbArrival': false,
        'alertOnChargerUnplug': true,
        'autoCaptureWebcam': false,
      },
      'alarmRinging': true,
      'hasLatestSnapshot': true,
      'alerts': [
        {
          'id': 'a1',
          'eventType': 'unlock',
          'title': 'Laptop Di-Unlock',
          'detail': 'Unlocked at 22:00',
          'timestampUtc': '2026-12-26T15:00:00Z',
          'hasSnapshot': false,
        },
      ],
    });

    expect(status.config.enabled, isTrue);
    expect(status.config.alertOnUsbArrival, isFalse);
    expect(status.alarmRinging, isTrue);
    expect(status.hasLatestSnapshot, isTrue);
    expect(status.alerts.single.eventType, 'unlock');
  });
}
