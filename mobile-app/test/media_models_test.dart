import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:coredeck_mobile/core/audio_routing_controller.dart';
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

  test('DisplayTouchMapper.clampPanForViewport keeps Fit zoomed inside 16:9 safe frame and Fill full-width', () {
    // Typical 20:9 phone in landscape (915x412) displaying 16:9 monitor (1920x1080) in Fit mode
    const box = Size(915, 412);
    const src = Size(1920, 1080);
    final rect = DisplayTouchMapper.computeRenderRect(
      boxSize: box,
      sourceSize: src,
      fitMode: DisplayFitMode.fit,
    );

    // At 1.3x Fit: video covers the entire fitted 16:9 frame (left/right black bars stay intact as punch-hole safe margins)
    final panRightAttempt = DisplayTouchMapper.clampPanForViewport(
      pan: const Offset(-500, -100),
      scale: 1.3,
      boxSize: box,
      sourceSize: src,
      fitMode: DisplayFitMode.fit,
    );
    final screenRightEdge = rect.right * 1.3 + panRightAttempt.dx;
    expect(screenRightEdge, closeTo(rect.right, 0.01));

    final panLeftAttempt = DisplayTouchMapper.clampPanForViewport(
      pan: const Offset(100, 100),
      scale: 1.3,
      boxSize: box,
      sourceSize: src,
      fitMode: DisplayFitMode.fit,
    );
    final screenLeftEdge = rect.left * 1.3 + panLeftAttempt.dx;
    expect(screenLeftEdge, closeTo(rect.left, 0.01));

    // In Fill mode: covers full viewport width freely (0..box.width)
    final fillRect = DisplayTouchMapper.computeTransformedRect(
      boxSize: box,
      sourceSize: src,
      fitMode: DisplayFitMode.fill,
      scale: 1.3,
      pan: const Offset(-500, -100),
    );
    expect(fillRect.left, lessThanOrEqualTo(0.01));
    expect(fillRect.right, greaterThanOrEqualTo(box.width - 0.01));
  });

  test('DisplayTouchMapper.shouldAutoShowKeyboard triggers strictly for cursor_input I-beam events', () {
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
        'cursor': 'text_input',
        'showKeyboard': true,
      }),
      isFalse,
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

  test('DisplayTouchMapper.computeTransformedRect keeps bounds clean at 1.0x, 1.15x, 1.3x, 2.0x on 20:9 landscape', () {
    const box = Size(915, 412);
    const src = Size(1920, 1080);

    // 1.0x Fit: centered 16:9 inside 20:9 with equal pillarboxes
    final r10 = DisplayTouchMapper.computeTransformedRect(
      boxSize: box,
      sourceSize: src,
      fitMode: DisplayFitMode.fit,
      scale: 1.0,
      pan: const Offset(-250, 90),
    );
    expect(r10.height, closeTo(412.0, 0.01));
    expect(r10.width, closeTo(412.0 * 16 / 9, 0.01));
    expect(r10.left, closeTo(box.width - r10.right, 0.01));

    // 1.15x & 1.3x Fit: always covers the entire 16:9 fitted frame with zero internal gaps
    final fitBase = DisplayTouchMapper.computeRenderRect(
      boxSize: box,
      sourceSize: src,
      fitMode: DisplayFitMode.fit,
    );
    for (final scale in const [1.15, 1.3]) {
      for (final extremePan in const [
        Offset(-999, -999),
        Offset(999, 999),
        Offset(-135, -60),
        Offset.zero,
      ]) {
        final r = DisplayTouchMapper.computeTransformedRect(
          boxSize: box,
          sourceSize: src,
          fitMode: DisplayFitMode.fit,
          scale: scale,
          pan: extremePan,
        );
        expect(r.left, lessThanOrEqualTo(fitBase.left + 0.01));
        expect(r.right, greaterThanOrEqualTo(fitBase.right - 0.01));
        expect(r.top, lessThanOrEqualTo(fitBase.top + 0.01));
        expect(r.bottom, greaterThanOrEqualTo(fitBase.bottom - 0.01));
      }
    }

    // 2.0x Fill & Stretch: full viewport coverage on all 4 edges
    for (final mode in const [DisplayFitMode.fill, DisplayFitMode.stretch]) {
      final r20 = DisplayTouchMapper.computeTransformedRect(
        boxSize: box,
        sourceSize: src,
        fitMode: mode,
        scale: 2.0,
        pan: const Offset(-1200, -600),
      );
      expect(r20.left, lessThanOrEqualTo(0.01));
      expect(r20.right, greaterThanOrEqualTo(box.width - 0.01));
      expect(r20.top, lessThanOrEqualTo(0.01));
      expect(r20.bottom, greaterThanOrEqualTo(box.height - 0.01));
    }
  });

  test('DisplayTouchMapper.computePinchStep live pinch ticks never produce right-side black blocks and preserve touch mapping', () {
    const box = Size(915, 412);
    const src = Size(1920, 1080);

    // Simulate continuous live pinch from 1.0x -> 1.15x -> 1.3x -> 2.0x anchored at center, left, and right
    for (final focal in const [
      Offset(457.5, 206.0),
      Offset(120.0, 180.0),
      Offset(810.0, 260.0),
    ]) {
      for (final targetScale in const [1.0, 1.15, 1.3, 2.0]) {
        final step = DisplayTouchMapper.computePinchStep(
          startScale: 1.0,
          startPan: Offset.zero,
          startFocalLocal: focal,
          startDist: 100.0,
          currentFocalLocal: focal,
          currentDist: 100.0 * targetScale,
          boxSize: box,
          sourceSize: src,
          fitMode: DisplayFitMode.fit,
        );
        expect(step.scale, closeTo(targetScale, 0.0001));

        final rect = DisplayTouchMapper.computeTransformedRect(
          boxSize: box,
          sourceSize: src,
          fitMode: DisplayFitMode.fit,
          scale: step.scale,
          pan: step.pan,
        );

        final fitBase = DisplayTouchMapper.computeRenderRect(
          boxSize: box,
          sourceSize: src,
          fitMode: DisplayFitMode.fit,
        );
        expect(rect.left, lessThanOrEqualTo(fitBase.left + 0.01));
        expect(rect.right, greaterThanOrEqualTo(fitBase.right - 0.01));
        expect(rect.top, lessThanOrEqualTo(fitBase.top + 0.01));
        expect(rect.bottom, greaterThanOrEqualTo(fitBase.bottom - 0.01));

        // Round-trip hitbox check: tapping an arbitrary normalized point rendered inside transformedRect
        // must map back to the exact same normalized coordinates via both explicit (scale, pan) and Matrix4!
        const expectedNorm = Offset(0.72, 0.35);
        final screenPt = Offset(
          rect.left + expectedNorm.dx * rect.width,
          rect.top + expectedNorm.dy * rect.height,
        );
        final mappedDirect = DisplayTouchMapper.mapTouchToNormalized(
          localPos: screenPt,
          boxSize: box,
          sourceSize: src,
          fitMode: DisplayFitMode.fit,
          zoomScale: step.scale,
          panOffset: step.pan,
        );
        expect(mappedDirect.dx, closeTo(expectedNorm.dx, 0.001));
        expect(mappedDirect.dy, closeTo(expectedNorm.dy, 0.001));

        final ctrl = TransformationController(
          Matrix4.identity()
            ..translateByDouble(step.pan.dx, step.pan.dy, 0, 1)
            ..scaleByDouble(step.scale, step.scale, 1, 1),
        );
        final mappedMatrix = DisplayTouchMapper.mapTouchToNormalized(
          localPos: screenPt,
          boxSize: box,
          sourceSize: src,
          fitMode: DisplayFitMode.fit,
          controller: ctrl,
        );
        expect(mappedMatrix.dx, closeTo(expectedNorm.dx, 0.001));
        expect(mappedMatrix.dy, closeTo(expectedNorm.dy, 0.001));
        ctrl.dispose();
      }
    }
  });

  test('DisplayTouchMapper.computeLetterboxSideWidths shows panels only at Fit 1.0x with sufficient bars', () {
    const box = Size(915, 412);
    const src = Size(1920, 1080);

    // 20:9 Fit 1.0x -> ~91dp black bars on each side -> panels visible
    final fit10 = DisplayTouchMapper.computeLetterboxSideWidths(
      boxSize: box,
      sourceSize: src,
      fitMode: DisplayFitMode.fit,
      zoomScale: 1.0,
    );
    expect(fit10.canShowPanels, isTrue);
    expect(fit10.left, greaterThan(80));
    expect(fit10.right, greaterThan(80));

    // Zoomed > 1.05x -> panels hidden
    final zoomed = DisplayTouchMapper.computeLetterboxSideWidths(
      boxSize: box,
      sourceSize: src,
      fitMode: DisplayFitMode.fit,
      zoomScale: 1.2,
    );
    expect(zoomed.canShowPanels, isFalse);

    // Fill or Stretch -> panels hidden
    final fill = DisplayTouchMapper.computeLetterboxSideWidths(
      boxSize: box,
      sourceSize: src,
      fitMode: DisplayFitMode.fill,
      zoomScale: 1.0,
    );
    expect(fill.canShowPanels, isFalse);
  });

  test('DisplayTouchMapper.computeDoubleTapZoom toggles cleanly between 2.0x and 1.0x without black gaps', () {
    const box = Size(915, 412);
    const src = Size(1920, 1080);

    final zoomedIn = DisplayTouchMapper.computeDoubleTapZoom(
      localFocal: const Offset(750, 120),
      currentScale: 1.0,
      boxSize: box,
      sourceSize: src,
      fitMode: DisplayFitMode.fit,
    );
    expect(zoomedIn.scale, closeTo(2.0, 0.001));

    final rect = DisplayTouchMapper.computeTransformedRect(
      boxSize: box,
      sourceSize: src,
      fitMode: DisplayFitMode.fit,
      scale: zoomedIn.scale,
      pan: zoomedIn.pan,
    );
    final fitBase = DisplayTouchMapper.computeRenderRect(
      boxSize: box,
      sourceSize: src,
      fitMode: DisplayFitMode.fit,
    );
    expect(rect.left, lessThanOrEqualTo(fitBase.left + 0.01));
    expect(rect.right, greaterThanOrEqualTo(fitBase.right - 0.01));
    expect(rect.top, lessThanOrEqualTo(fitBase.top + 0.01));
    expect(rect.bottom, greaterThanOrEqualTo(fitBase.bottom - 0.01));

    final zoomedOut = DisplayTouchMapper.computeDoubleTapZoom(
      localFocal: const Offset(750, 120),
      currentScale: 2.0,
      boxSize: box,
      sourceSize: src,
      fitMode: DisplayFitMode.fit,
    );
    expect(zoomedOut.scale, 1.0);
    expect(zoomedOut.pan, Offset.zero);
  });

  test('AudioRoutingMode parsing and wire values match Windows Agent contract', () {
    expect(AudioRoutingModeExt.parse('pc'), AudioRoutingMode.pc);
    expect(AudioRoutingModeExt.parse('phone'), AudioRoutingMode.phone);
    expect(AudioRoutingModeExt.parse('both'), AudioRoutingMode.both);
    expect(AudioRoutingMode.phone.wireValue, 'phone');
    expect(AudioRoutingMode.both.shortLabel, 'Keduanya');
  });

  test('DisplayTouchMapper.computeSafeVideoBounds respects punch-hole padding in both landscapeLeft and landscapeRight', () {
    const box = Size(915, 412);
    const src = Size(1920, 1080);

    // landscapeLeft: punch-hole cutout on left (42dp) in Fill mode — flush against safe edge
    const padLeft = EdgeInsets.only(left: 42);
    final boundsLeft = DisplayTouchMapper.computeSafeVideoBounds(
      boxSize: box,
      sourceSize: src,
      fitMode: DisplayFitMode.fill,
      safePadding: padLeft,
    );
    expect(boundsLeft.left, greaterThanOrEqualTo(42.0));
    expect(boundsLeft.right, lessThanOrEqualTo(box.width));

    // landscapeRight (180° flip): punch-hole cutout flips to right (42dp)
    const padRight = EdgeInsets.only(right: 42);
    final boundsRight = DisplayTouchMapper.computeSafeVideoBounds(
      boxSize: box,
      sourceSize: src,
      fitMode: DisplayFitMode.fill,
      safePadding: padRight,
    );
    expect(boundsRight.left, greaterThanOrEqualTo(0.0));
    expect(boundsRight.right, lessThanOrEqualTo(box.width - 42.0));

    // effectiveSafePadding preserves viewPadding cutout even when immersiveSticky zeroes padding
    const mq = MediaQueryData(
      size: box,
      padding: EdgeInsets.zero,
      viewPadding: EdgeInsets.only(right: 42),
    );
    final eff = DisplayTouchMapper.effectiveSafePadding(mq);
    expect(eff.right, 42.0);
  });
}
