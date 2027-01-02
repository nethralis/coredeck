import 'package:qove_mobile/core/clipdrop_service.dart';
import 'package:qove_mobile/core/connection_manager.dart';
import 'package:qove_mobile/core/download_manager.dart';
import 'package:qove_mobile/core/native_media_bridge.dart';
import 'package:qove_mobile/models/deck_models.dart';
import 'package:qove_mobile/screens/clipdrop/browse_pc_tab.dart';
import 'package:qove_mobile/screens/clipdrop/clipdrop_screen.dart';
import 'package:qove_mobile/theme/qove_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeOnlineConnectionManager extends ConnectionManager {
  @override
  ConnectionStatusSnapshot get status => const ConnectionStatusSnapshot(
        mode: TransportMode.usb,
        activeBaseUrl: 'http://127.0.0.1:51820',
        message: 'Connected via USB',
      );
}

class _FakeClipDropService extends ClipDropService {
  _FakeClipDropService(super.connectionManager);

  @override
  Future<List<BrowseRootItem>> listBrowseRoots() async => const [
        BrowseRootItem(id: 'videos', label: 'Videos', path: r'C:\Videos', exists: true),
        BrowseRootItem(id: 'pictures', label: 'Pictures', path: r'C:\Pictures', exists: true),
      ];

  @override
  Future<
      ({
        String currentPath,
        List<BrowseFileEntry> entries,
        int totalCount,
        bool hasMore,
      })> browsePcFolder({
    required String root,
    String path = '',
    String query = '',
    int offset = 0,
    int limit = 40,
    bool refresh = false,
  }) async {
    if (path.isEmpty) {
      return (
        currentPath: '',
        entries: const [
          BrowseFileEntry(
            name: 'Trips',
            relativePath: 'Trips',
            isDirectory: true,
            sizeBytes: 0,
            modifiedAtUtc: '2026-06-01T00:00:00Z',
            mimeType: 'inode/directory',
            category: 'folder',
          ),
        ],
        totalCount: 1,
        hasMore: false,
      );
    }
    if (path == 'Trips') {
      return (
        currentPath: 'Trips',
        entries: const [
          BrowseFileEntry(
            name: '2026',
            relativePath: 'Trips/2026',
            isDirectory: true,
            sizeBytes: 0,
            modifiedAtUtc: '2026-06-02T00:00:00Z',
            mimeType: 'inode/directory',
            category: 'folder',
          ),
        ],
        totalCount: 1,
        hasMore: false,
      );
    }
    return (
      currentPath: 'Trips/2026',
      entries: const [
        BrowseFileEntry(
          name: 'sunset.mp4',
          relativePath: 'Trips/2026/sunset.mp4',
          isDirectory: false,
          sizeBytes: 1024 * 1024,
          modifiedAtUtc: '2026-06-03T00:00:00Z',
          mimeType: 'video/mp4',
          category: 'video',
        ),
      ],
      totalCount: 1,
      hasMore: false,
    );
  }
}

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
        'dev.qove/native_media',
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
        'dev.qove/native_media',
        codec.encodeMethodCall(const MethodCall('openDownloadsTab', null)),
        (_) {},
      );

      expect(gotUrl, 'http://192.168.1.10:51820/api/v1/files/browse/stream?token=abc');
      expect(gotPath, 'videos/demo.mp4');
      expect(gotTitle, 'demo.mp4');
      expect(openDownloadsCalls, 1);
    });
  });

  group('ClipDropScreen slim icon-only bottom pill & free outer horizontal swipe', () {
    testWidgets(
      'uses NeverScrollableScrollPhysics inner pager so entire upper area swipes outer tabs, '
      'and slim bottom pill supports tap + horizontal drag scrub with selectionClick haptics',
      (tester) async {
        final conn = ConnectionManager();
        final outerCtrl = PageController(initialPage: 1);
        final openDownloadsNotifier = ValueNotifier<int>(0);
        int outerPage = 1;
        final hapticEvents = <String>[];

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'HapticFeedback.vibrate') {
            hapticEvents.add('${call.arguments}');
          }
          return null;
        });

        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(SystemChannels.platform, null);
          conn.dispose();
          outerCtrl.dispose();
          openDownloadsNotifier.dispose();
        });

        await tester.binding.setSurfaceSize(const Size(400, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MaterialApp(
            theme: QoveTheme.buildTheme(AppThemePreset.charcoal),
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
                  ),
                  const Center(child: Text('MonitorTab')),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1. Inner PageView MUST always use NeverScrollableScrollPhysics
        final innerPager = tester.widget<PageView>(
          find.byKey(const ValueKey('files_inner_page_view')),
        );
        expect(innerPager.physics, isA<NeverScrollableScrollPhysics>());

        // 2. Floating bottom pill geometry (212x44px, 22px icons, icon-only, positioned at bottom)
        final pillFinder = find.byKey(const ValueKey('files_subtab_pill'));
        expect(pillFinder, findsOneWidget);
        final pillRect = tester.getRect(pillFinder);
        expect(pillRect.width, closeTo(212.0, 1.0));
        expect(pillRect.height, closeTo(44.0, 1.0));
        expect(pillRect.bottom, greaterThan(830.0));
        // Icon-only: zero visible Text descendants inside the pill
        expect(
          find.descendant(of: pillFinder, matching: find.byType(Text)),
          findsNothing,
        );
        // Active icon 0 is Champagne Amber (#D9A773) at 22px, inactive icon 1 is Warm Taupe (#8F887E)
        final icon0 = tester.widget<Icon>(find.byKey(const ValueKey('files_subtab_icon_0')));
        final icon1 = tester.widget<Icon>(find.byKey(const ValueKey('files_subtab_icon_1')));
        expect(icon0.size, 22.0);
        expect(icon0.color, const Color(0xFFD9A773));
        expect(icon1.color, const Color(0xFF8F887E));

        // 3. Swiping horizontally in the upper area drives the OUTER main PageView freely
        final upperSwipeLeft = await tester.startGesture(const Offset(340, 260));
        for (int i = 0; i < 8; i++) {
          await upperSwipeLeft.moveBy(const Offset(-36, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await upperSwipeLeft.up();
        await tester.pumpAndSettle();
        expect(outerPage, 2); // Switched to MonitorTab

        // Return to Files main tab (page 1) and swipe right in upper area -> AppsTab (page 0)
        outerCtrl.jumpToPage(1);
        await tester.pumpAndSettle();
        final upperSwipeRight = await tester.startGesture(const Offset(60, 260));
        for (int i = 0; i < 8; i++) {
          await upperSwipeRight.moveBy(const Offset(36, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await upperSwipeRight.up();
        await tester.pumpAndSettle();
        expect(outerPage, 0); // Switched to AppsTab

        // Return to Files main tab (page 1)
        outerCtrl.jumpToPage(1);
        await tester.pumpAndSettle();

        // 4. Tap on Downloads icon (index 2) switches sub-tab + fires selectionClick haptic
        hapticEvents.clear();
        await tester.tap(find.byKey(const ValueKey('files_subtab_icon_2')));
        await tester.pumpAndSettle();
        expect(find.text('Download Folder'), findsOneWidget);
        expect(hapticEvents, contains('HapticFeedbackType.selectionClick'));
        expect(
          tester.widget<Icon>(find.byKey(const ValueKey('files_subtab_icon_2'))).color,
          const Color(0xFFD9A773),
        );

        // 5. Horizontal slide/scrub across the slim pill from Downloads (2) -> Files (1) -> Clip (0)
        hapticEvents.clear();
        final gestureRect = tester.getRect(find.byKey(const ValueKey('files_subtab_gesture')));
        final scrub = await tester.startGesture(
          Offset(gestureRect.right - 14, gestureRect.center.dy),
        );
        await tester.pump(const Duration(milliseconds: 16));
        // Scrub to middle (Files, index 1)
        await scrub.moveTo(Offset(gestureRect.center.dx, gestureRect.center.dy));
        await tester.pump(const Duration(milliseconds: 16));
        // Scrub to left (Clip, index 0)
        await scrub.moveTo(Offset(gestureRect.left + 14, gestureRect.center.dy));
        await tester.pump(const Duration(milliseconds: 16));
        await scrub.up();
        await tester.pumpAndSettle();

        // Must fire selectionClick on boundary crossings (>= 2 crossings: 2->1 and 1->0)
        final selectionClicks = hapticEvents
            .where((e) => e == 'HapticFeedbackType.selectionClick')
            .length;
        expect(selectionClicks, greaterThanOrEqualTo(2));
        expect(find.text('Clipboard Sync'), findsOneWidget);
        expect(outerPage, 1); // Scrubbing pill did NOT swipe outer PageView!

        // 6. openDownloadsRequestNotifier still jumps to Downloads sub-tab
        openDownloadsNotifier.value++;
        await tester.pumpAndSettle();
        expect(find.text('Download Folder'), findsOneWidget);
      },
    );
  });

  group('BrowsePcTab PopScope Android Back subfolder navigation', () {
    testWidgets(
      'intercepts Back inside nested PC subfolders to call _goUpDirectory and allows normal pop at root',
      (tester) async {
        final conn = _FakeOnlineConnectionManager();
        final service = _FakeClipDropService(conn);
        final navKey = GlobalKey<NavigatorState>();
        bool canGoUpNotified = false;
        int subfolderBackHandledCount = 0;

        addTearDown(conn.dispose);

        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: navKey,
            theme: QoveTheme.buildTheme(AppThemePreset.charcoal),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => Center(
                  child: FilledButton(
                    onPressed: () {
                      Navigator.of(ctx).push(
                        MaterialPageRoute<void>(
                          builder: (_) => Scaffold(
                            body: BrowsePcTab(
                              connectionManager: conn,
                              service: service,
                              onCanGoUpChanged: (v) => canGoUpNotified = v,
                              onSubfolderBackHandled: () => subfolderBackHandledCount++,
                            ),
                          ),
                        ),
                      );
                    },
                    child: const Text('OpenBrowse'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('OpenBrowse'));
        await tester.pumpAndSettle();

        // At root: Trips folder visible, PopScope canPop == true
        expect(find.text('Trips'), findsOneWidget);
        expect(canGoUpNotified, isFalse);
        PopScope<dynamic> findBrowsePopScope() => tester.widget<PopScope<dynamic>>(
              find.descendant(
                of: find.byType(BrowsePcTab),
                matching: find.byWidgetPredicate((w) => w is PopScope),
              ),
            );
        expect(findBrowsePopScope().canPop, isTrue);

        // Enter Trips -> then enter 2026 (nested 2 levels deep)
        await tester.tap(find.text('Trips'));
        await tester.pumpAndSettle();
        expect(find.text('2026'), findsOneWidget);
        expect(find.text('Videos/Trips'), findsOneWidget);
        expect(canGoUpNotified, isTrue);
        expect(findBrowsePopScope().canPop, isFalse);

        await tester.tap(find.text('2026'));
        await tester.pumpAndSettle();
        expect(find.text('sunset.mp4'), findsOneWidget);
        expect(find.text('Videos/Trips/2026'), findsOneWidget);
        expect(findBrowsePopScope().canPop, isFalse);

        // 1st Back press -> goes up to Videos/Trips (does NOT pop route)
        await navKey.currentState!.maybePop();
        await tester.pumpAndSettle();
        expect(find.text('2026'), findsOneWidget);
        expect(find.text('Videos/Trips'), findsOneWidget);
        expect(subfolderBackHandledCount, 1);
        expect(findBrowsePopScope().canPop, isFalse);

        // 2nd Back press -> goes up to root Videos (does NOT pop route)
        await navKey.currentState!.maybePop();
        await tester.pumpAndSettle();
        expect(find.text('Trips'), findsOneWidget);
        expect(find.text('Videos/Trips'), findsNothing);
        expect(subfolderBackHandledCount, 2);
        expect(canGoUpNotified, isFalse);
        expect(findBrowsePopScope().canPop, isTrue);

        // 3rd Back press at root -> pops route normally back to OpenBrowse!
        await navKey.currentState!.maybePop();
        await tester.pumpAndSettle();
        expect(find.text('OpenBrowse'), findsOneWidget);
      },
    );
  });
}
