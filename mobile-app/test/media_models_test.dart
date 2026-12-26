import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:coredeck_mobile/core/media_service.dart';
import 'package:coredeck_mobile/screens/media/second_screen_page.dart';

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

  test('DisplayTouchMapper maps Fit, Fill, and Stretch coordinates accurately', () {
    // Source 16:9 (1600x900) inside wider phone 20:9 (2000x900) -> Fit has 200px pillarbox each side
    const src = Size(1600, 900);
    const wideBox = Size(2000, 900);

    // Fit mode: x=200 is left edge of image (0.0), x=1800 is right edge (1.0), x=1000 is center (0.5)
    final fitLeft = DisplayTouchMapper.mapTouchToNormalized(
      localPos: const Offset(200, 450),
      boxSize: wideBox,
      sourceSize: src,
      fitMode: DisplayFitMode.fit,
    );
    expect(fitLeft.dx, closeTo(0.0, 0.001));
    expect(fitLeft.dy, closeTo(0.5, 0.001));

    final fitCenter = DisplayTouchMapper.mapTouchToNormalized(
      localPos: const Offset(1000, 450),
      boxSize: wideBox,
      sourceSize: src,
      fitMode: DisplayFitMode.fit,
    );
    expect(fitCenter.dx, closeTo(0.5, 0.001));
    expect(fitCenter.dy, closeTo(0.5, 0.001));

    // Stretch mode: x=200 / 2000 = 0.1
    final stretchPt = DisplayTouchMapper.mapTouchToNormalized(
      localPos: const Offset(200, 450),
      boxSize: wideBox,
      sourceSize: src,
      fitMode: DisplayFitMode.stretch,
    );
    expect(stretchPt.dx, closeTo(0.1, 0.001));
    expect(stretchPt.dy, closeTo(0.5, 0.001));

    // Fill mode: width matches 2000, scaled height = 1125 -> top/bottom cropped by 112.5px
    final fillTop = DisplayTouchMapper.mapTouchToNormalized(
      localPos: const Offset(1000, 0),
      boxSize: wideBox,
      sourceSize: src,
      fitMode: DisplayFitMode.fill,
    );
    expect(fillTop.dx, closeTo(0.5, 0.001));
    expect(fillTop.dy, closeTo(112.5 / 1125.0, 0.001));

    // Zoomed 2.0x with TransformationController.toScene: tapping (0,0) -> scene (500, 225) -> (0.1875, 0.25)
    final ctrl = TransformationController(
      Matrix4.identity()
        ..translateByDouble(-1000, -450, 0, 1)
        ..scaleByDouble(2.0, 2.0, 1, 1),
    );
    final zoomedTopLeft = DisplayTouchMapper.mapTouchToNormalized(
      localPos: const Offset(0, 0),
      boxSize: wideBox,
      sourceSize: src,
      fitMode: DisplayFitMode.fit,
      controller: ctrl,
    );
    expect(zoomedTopLeft.dx, closeTo(0.1875, 0.001));
    expect(zoomedTopLeft.dy, closeTo(0.25, 0.001));
    ctrl.dispose();
  });

  test('DisplayTouchMapper.clampPanForViewport prevents right/left black gaps at 1.3x zoom on 20:9 landscape', () {
    // Typical 20:9 phone in landscape (915x412) displaying 16:9 monitor (1920x1080) in Fit mode
    const box = Size(915, 412);
    const src = Size(1920, 1080);
    final rect = DisplayTouchMapper.computeRenderRect(
      boxSize: box,
      sourceSize: src,
      fitMode: DisplayFitMode.fit,
    );

    // At 1.3x, scaled video width (~952px) > 915px -> video must cover full screen width with ZERO black gap
    final panRightAttempt = DisplayTouchMapper.clampPanForViewport(
      pan: const Offset(-500, -100),
      scale: 1.3,
      boxSize: box,
      sourceSize: src,
      fitMode: DisplayFitMode.fit,
    );
    final screenRightEdge = rect.right * 1.3 + panRightAttempt.dx;
    expect(screenRightEdge, greaterThanOrEqualTo(box.width - 0.01));

    final panLeftAttempt = DisplayTouchMapper.clampPanForViewport(
      pan: const Offset(100, 100),
      scale: 1.3,
      boxSize: box,
      sourceSize: src,
      fitMode: DisplayFitMode.fit,
    );
    final screenLeftEdge = rect.left * 1.3 + panLeftAttempt.dx;
    expect(screenLeftEdge, lessThanOrEqualTo(0.01));

    // At 1.1x, scaled video width (~805px) < 915px -> stays symmetrically centered
    final panCentered = DisplayTouchMapper.clampPanForViewport(
      pan: const Offset(-200, 0),
      scale: 1.1,
      boxSize: box,
      sourceSize: src,
      fitMode: DisplayFitMode.fit,
    );
    final leftMargin = rect.left * 1.1 + panCentered.dx;
    final rightMargin = box.width - (rect.right * 1.1 + panCentered.dx);
    expect(leftMargin, closeTo(rightMargin, 0.01));
  });

  test('DisplayTouchMapper.shouldAutoShowKeyboard triggers only for cursor_input I-beam events', () {
    expect(
      DisplayTouchMapper.shouldAutoShowKeyboard({
        'type': 'cursor_input',
        'cursor': 'ibeam',
        'showKeyboard': true,
      }),
      isTrue,
    );
    expect(
      DisplayTouchMapper.shouldAutoShowKeyboard({
        'type': 'cursor_input',
        'cursor': 'arrow',
        'showKeyboard': false,
      }),
      isFalse,
    );
    expect(
      DisplayTouchMapper.shouldAutoShowKeyboard({
        'type': 'display_info',
        'showKeyboard': true,
      }),
      isFalse,
    );
  });
}
