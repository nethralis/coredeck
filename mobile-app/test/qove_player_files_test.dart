import 'package:coredeck_mobile/core/connection_manager.dart';
import 'package:coredeck_mobile/core/download_manager.dart';
import 'package:coredeck_mobile/core/native_media_bridge.dart';
import 'package:coredeck_mobile/screens/clipdrop/clipdrop_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('DownloadManager video path parsing & MIME inference', () {
    test('parseBrowseFilePath splits root and nested relative path cleanly', () {
      final parsed = DownloadManager.parseBrowseFilePath('videos/Trips/2026/clip.mp4');
      expect(parsed, isNotNull);
      expect(parsed!.root, 'videos');
      expect(parsed.relativePath, 'Trips/2026/clip.mp4');

      final winParsed = DownloadManager.parseBrowseFilePath(r'downloads\movie.mkv');
      expect(winParsed, isNotNull);
      expect(winParsed!.root, 'downloads');
      expect(winParsed.relativePath, 'movie.mkv');

      expect(DownloadManager.parseBrowseFilePath('invalid_no_slash.mp4'), isNull);
      expect(DownloadManager.parseBrowseFilePath('/leading_only'), isNull);
    });

    test('inferVideoMimeType maps common video extensions', () {
      expect(DownloadManager.inferVideoMimeType('clip.mp4'), 'video/mp4');
      expect(DownloadManager.inferVideoMimeType('movie.MKV'), 'video/x-matroska');
      expect(DownloadManager.inferVideoMimeType('iphone.mov'), 'video/quicktime');
      expect(DownloadManager.inferVideoMimeType('web.webm'), 'video/webm');
    });
  });

  group('NativeMediaBridge video player download & Downloads tab callbacks', () {
    tearDown(() {
      NativeMediaBridge.setVideoPlayerCallbacks();
    });

    test('routes videoPlayerDownloadOriginal and openDownloadsTab calls from Android', () async {
      String? gotUrl;
      String? gotPath;
      String? gotTitle;
      int openDownloadsCalls = 0;

      NativeMediaBridge.setVideoPlayerCallbacks(
        onDownloadOriginal: ({
          required String url,
          required String filePath,
          required String title,
        }) {
          gotUrl = url;
          gotPath = filePath;
          gotTitle = title;
        },
        onOpenDownloadsTab: () {
          openDownloadsCalls++;
        },
      );

      const codec = StandardMethodCodec();
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

      await messenger.handlePlatformMessage(
        'dev.coredeck/native_media',
        codec.encodeMethodCall(
          const MethodCall('videoPlayerDownloadOriginal', {
            'url': 'http://192.168.1.10:51820/api/v1/files/browse/stream?token=abc',
            'filePath': 'videos/demo.mp4',
            'title': 'demo.mp4',
          }),
        ),
        (_) {},
      );

      await messenger.handlePlatformMessage(
        'dev.coredeck/native_media',
        codec.encodeMethodCall(const MethodCall('openDownloadsTab', null)),
        (_) {},
      );

      expect(gotUrl, 'http://192.168.1.10:51820/api/v1/files/browse/stream?token=abc');
      expect(gotPath, 'videos/demo.mp4');
      expect(gotTitle, 'demo.mp4');
      expect(openDownloadsCalls, 1);
    });
  });

  group('ClipDropScreen 2/3 top vs 1/3 bottom swipe split & edge handoff', () {
    testWidgets('locks inner PageView in bottom 1/3 to drive outer PageView and unlocks 0ms on up',
        (tester) async {
      final conn = ConnectionManager();
      final outerCtrl = PageController(initialPage: 1);
      final openDownloadsNotifier = ValueNotifier<int>(0);
      final handoffDeltas = <int>[];
      int outerPage = 1;

      addTearDown(() {
        conn.dispose();
        outerCtrl.dispose();
        openDownloadsNotifier.dispose();
      });

      await tester.binding.setSurfaceSize(const Size(400, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PageView(
              key: const ValueKey('outer_main_page_view'),
              controller: outerCtrl,
              physics: const BouncingScrollPhysics(),
              onPageChanged: (i) => outerPage = i,
              children: [
                const Center(child: Text('AppsTab')),
                ClipDropScreen(
                  connectionManager: conn,
                  openDownloadsRequestNotifier: openDownloadsNotifier,
                  onRequestAdjacentMainTab: (delta) {
                    handoffDeltas.add(delta);
                    final target = (outerPage + delta).clamp(0, 2);
                    outerCtrl.animateToPage(
                      target,
                      duration: const Duration(milliseconds: 180),
                      curve: Curves.easeOutCubic,
                    );
                  },
                ),
                const Center(child: Text('MonitorTab')),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      PageView findInnerPageView() =>
          tester.widget<PageView>(find.byKey(const ValueKey('files_inner_page_view')));

      // Initially unlocked (BouncingScrollPhysics)
      expect(findInnerPageView().physics, isA<BouncingScrollPhysics>());

      // 1. Touch down in bottom 1/3 (y = 750 >= 600) -> immediately locks inner PageView
      final bottomGesture = await tester.startGesture(const Offset(350, 750));
      await tester.pump(const Duration(milliseconds: 8));
      expect(findInnerPageView().physics, isA<NeverScrollableScrollPhysics>());

      // Drag left in bottom 1/3 -> drives OUTER main PageView to MonitorTab (page 2)
      for (int i = 0; i < 8; i++) {
        await bottomGesture.moveBy(const Offset(-36, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(outerCtrl.page!, greaterThan(1.3));
      await bottomGesture.up();
      await tester.pump(); // 0ms unlock right on pointer up
      expect(findInnerPageView().physics, isA<BouncingScrollPhysics>());
      await tester.pumpAndSettle();

      expect(outerPage, 2);

      // Jump back to Files main tab (page 1) and verify cancel also unlocks at 0ms
      outerCtrl.jumpToPage(1);
      await tester.pumpAndSettle();
      final cancelGesture = await tester.startGesture(const Offset(200, 780));
      await tester.pump();
      expect(findInnerPageView().physics, isA<NeverScrollableScrollPhysics>());
      await cancelGesture.cancel();
      await tester.pump();
      expect(findInnerPageView().physics, isA<BouncingScrollPhysics>());

      // 2. Bonus Left Edge Overscroll Handoff: already on Drop (sub-tab 0),
      // swipe right in top 2/3 -> hands off to AppsTab (-1)
      final leftEdgeGesture = await tester.startGesture(const Offset(60, 300));
      await tester.pump(const Duration(milliseconds: 8));
      expect(findInnerPageView().physics, isA<BouncingScrollPhysics>());
      for (int i = 0; i < 8; i++) {
        await leftEdgeGesture.moveBy(const Offset(36, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await leftEdgeGesture.up();
      await tester.pumpAndSettle();
      expect(handoffDeltas, contains(-1));
      expect(outerPage, 0);

      // Return to Files main tab (page 1)
      outerCtrl.jumpToPage(1);
      await tester.pumpAndSettle();

      // 3. Touch in top 2/3 (y = 300 < 600) -> drives INNER sub-tab PageView (Drop -> Files)
      final topGesture = await tester.startGesture(const Offset(350, 300));
      await tester.pump(const Duration(milliseconds: 8));
      expect(findInnerPageView().physics, isA<BouncingScrollPhysics>());
      for (int i = 0; i < 8; i++) {
        await topGesture.moveBy(const Offset(-36, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await topGesture.up();
      await tester.pumpAndSettle();

      // Still on Files main tab (outerPage == 1), inner sub-tab moved to Files (index 1)
      expect(outerPage, 1);

      // 4. openDownloadsRequestNotifier jumps straight to Downloads sub-tab
      openDownloadsNotifier.value++;
      await tester.pumpAndSettle();
      expect(find.text('Folder Tujuan Download'), findsOneWidget);

      // 5. Bonus Right Edge Overscroll Handoff: already at rightmost Downloads sub-tab,
      // swipe left in top 2/3 -> hands off to MonitorTab (+1)
      final rightEdgeGesture = await tester.startGesture(const Offset(340, 300));
      await tester.pump(const Duration(milliseconds: 8));
      for (int i = 0; i < 8; i++) {
        await rightEdgeGesture.moveBy(const Offset(-36, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await rightEdgeGesture.up();
      await tester.pumpAndSettle();

      expect(handoffDeltas, contains(1));
      expect(outerPage, 2);
    });
  });
}
