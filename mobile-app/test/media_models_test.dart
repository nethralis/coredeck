import 'package:flutter_test/flutter_test.dart';

import 'package:coredeck_mobile/core/media_service.dart';

void main() {
  test('DisplayDescriptorModel parses primary and virtual secondary display labels', () {
    final d1 = DisplayDescriptorModel.fromJson({
      'index': 0,
      'deviceName': r'\\.\DISPLAY1',
      'width': 1920,
      'height': 1080,
      'isPrimary': true,
      'isVirtualLikely': false,
    });
    final d2 = DisplayDescriptorModel.fromJson({
      'index': 1,
      'deviceName': r'\\.\DISPLAY2',
      'width': 1280,
      'height': 720,
      'isPrimary': false,
      'isVirtualLikely': true,
    });

    expect(d1.displayLabel, 'Monitor 1 (Utama · 1920x1080)');
    expect(d2.displayLabel, 'Monitor 2 (2nd / Virtual · 1280x720)');
  });
}
