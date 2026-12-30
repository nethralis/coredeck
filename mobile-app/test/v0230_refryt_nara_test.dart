import 'package:coredeck_mobile/core/apps_service.dart';
import 'package:coredeck_mobile/core/audio_routing_controller.dart';
import 'package:coredeck_mobile/core/connection_manager.dart';
import 'package:coredeck_mobile/core/jarvis_controller.dart';
import 'package:coredeck_mobile/core/phone_mic_controller.dart';
import 'package:coredeck_mobile/core/quick_access_prefs.dart';
import 'package:coredeck_mobile/models/deck_models.dart';
import 'package:coredeck_mobile/screens/apps/refryt_sheet.dart';
import 'package:coredeck_mobile/screens/media/second_screen_page.dart';
import 'package:coredeck_mobile/theme/coredeck_theme.dart';
import 'package:coredeck_mobile/widgets/floating_quick_access.dart';
import 'package:coredeck_mobile/widgets/glass_dialog.dart';
import 'package:coredeck_mobile/widgets/jarvis_overlay.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _OnlineFakeConnectionManager extends ConnectionManager {
  @override
  bool get isPaired => true;

  @override
  ConnectionStatusSnapshot get status => const ConnectionStatusSnapshot(
        mode: TransportMode.usb,
        activeBaseUrl: 'http://127.0.0.1:47831',
        message: 'USB Online',
      );
}

class _RouteCaptureObserver extends NavigatorObserver {
  final List<Route<dynamic>> pushedRoutes = [];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    pushedRoutes.add(route);
    super.didPush(route, previousRoute);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Task 1: Nara Orb Black-Bar Fix (FloatingQuickAccess -> SecondScreenPage)', () {
    testWidgets(
      'FloatingQuickAccessOverlay forwards jarvisController, audioRoutingController, and phoneMicController to SecondScreenPage',
      (tester) async {
        tester.view.physicalSize = const Size(412, 915);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final conn = _OnlineFakeConnectionManager();
        final qa = QuickAccessController();
        await qa.setEnabled(true);
        await qa.toggleAction(QuickAccessActionId.secondScreen, true);
        final audio = AudioRoutingController(conn);
        final jarvis = JarvisController(conn);
        final phoneMic = PhoneMicController(conn);
        final observer = _RouteCaptureObserver();

        await tester.pumpWidget(
          MaterialApp(
            theme: CoreDeckTheme.buildTheme(AppThemePreset.dark),
            navigatorObservers: [observer],
            home: Scaffold(
              body: Stack(
                children: [
                  const SizedBox.expand(),
                  FloatingQuickAccessOverlay(
                    connectionManager: conn,
                    controller: qa,
                    audioRoutingController: audio,
                    jarvisController: jarvis,
                    phoneMicController: phoneMic,
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 250));

        // 1. Expand Floating Quick Access orb
        await tester.tap(find.byIcon(Icons.widgets_rounded));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 280));
        expect(find.text('Monitor'), findsOneWidget);

        // 2. Tap Monitor action -> pushes SecondScreenPage
        await tester.ensureVisible(find.text('Monitor'));
        await tester.pump();
        await tester.tap(find.text('Monitor'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        expect(observer.pushedRoutes.length, greaterThanOrEqualTo(2));
        final pageFinder = find.byType(SecondScreenPage);
        expect(pageFinder, findsOneWidget);

        final pushedPage = tester.widget<SecondScreenPage>(pageFinder);
        expect(pushedPage.jarvisController, same(jarvis));
        expect(pushedPage.audioRoutingController, same(audio));
        expect(pushedPage.phoneMicController, same(phoneMic));

        // Clean teardown
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        jarvis.dispose();
        phoneMic.dispose();
        audio.dispose();
        qa.dispose();
        conn.dispose();
      },
    );

    testWidgets(
      'JarvisOverlay clamps Nara Orb strictly inside activeVideoBounds (never inside landscape black bars)',
      (tester) async {
        // 20:9 landscape viewport with left/right black bars outside 16:9 [120..760]
        tester.view.physicalSize = const Size(880, 400);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final conn = _OnlineFakeConnectionManager();
        final jarvis = JarvisController(conn);
        const videoBounds = Rect.fromLTRB(120, 4, 760, 396);
        jarvis.activeVideoBounds.value = videoBounds;

        await tester.pumpWidget(
          MaterialApp(
            theme: CoreDeckTheme.buildTheme(AppThemePreset.dark),
            home: Scaffold(
              body: Stack(
                fit: StackFit.expand,
                children: [
                  const SizedBox.expand(),
                  JarvisOverlay(controller: jarvis),
                ],
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));

        // Verify safe video bounds computation keeps 16:9 strictly inside 20:9 landscape
        final computed = DisplayTouchMapper.computeSafeVideoBounds(
          boxSize: const Size(880, 400),
          sourceSize: const Size(1920, 1080),
          fitMode: DisplayFitMode.fit,
          safePadding: EdgeInsets.zero,
        );
        expect(computed.left, greaterThan(60));
        expect(computed.right, lessThan(820));

        // Verify the Nara Orb itself stays strictly inside [videoBounds.left .. videoBounds.right]
        final orbFinder = find.byKey(const ValueKey('nara_orb_pointer_listener'));
        expect(orbFinder, findsOneWidget);
        final orbRect = tester.getRect(orbFinder);
        expect(
          orbRect.left,
          greaterThanOrEqualTo(videoBounds.left - 1.0),
          reason: 'Nara orb leaked into left black bar: rect=$orbRect',
        );
        expect(
          orbRect.right,
          lessThanOrEqualTo(videoBounds.right + 1.0),
          reason: 'Nara orb leaked into right black bar: rect=$orbRect',
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        jarvis.dispose();
        conn.dispose();
      },
    );
  });

  group('Task 2: Refryt Max Upgrade Models & UI', () {
    test('RefrytSnapshot backward-compatible constructor & effectivePositionSec math', () {
      // Existing 9-field apps_screen.dart call pattern MUST compile unchanged
      const legacySnap = RefrytSnapshot(
        installed: false,
        currentIndex: -1,
        positionSec: 0,
        volumePercent: 50,
        muted: false,
        shuffle: false,
        repeat: 'off',
        queue: [],
        liked: [],
      );
      expect(legacySnap.isRunning, isFalse);
      expect(legacySnap.isPlaying, isFalse);
      expect(legacySnap.recent, isEmpty);

      final anchor = DateTime.utc(2026, 12, 30, 12, 0, 0);
      final playing = RefrytSnapshot.fromJson(
        {
          'installed': true,
          'isRunning': true,
          'isPlaying': true,
          'playbackStatus': 'playing',
          'currentIndex': 1,
          'positionSec': 83.0,
          'durationSec': 225.0,
          'volumePercent': 68,
          'muted': false,
          'shuffle': true,
          'repeat': 'all',
          'canSeek': true,
          'perAppVolumeAvailable': true,
          'queue': const [],
          'liked': const [],
          'recent': [
            {
              'videoId': 'vid1',
              'title': 'Exit Music',
              'artist': 'Radiohead',
              'durationSec': 268,
              'playedAtUnix': 1798575104,
            },
          ],
        },
        receivedAtMs: anchor.millisecondsSinceEpoch,
      );

      expect(playing.effectivePositionSec(anchor.add(const Duration(seconds: 7))), closeTo(90.0, 0.05));
      expect(playing.effectivePositionSec(anchor.add(const Duration(seconds: 500))), closeTo(225.0, 0.05));
      expect(playing.recent.length, 1);
      expect(playing.recent.first.title, 'Exit Music');
    });

    testWidgets(
      'RefrytSheetContent renders live progress bar, seek, per-app volume, controls, search, tabs & zero BackdropFilter in list',
      (tester) async {
        tester.view.physicalSize = const Size(412, 915);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final nowMs = DateTime.now().millisecondsSinceEpoch;
        final queueTracks = [
          const RefrytTrack(videoId: 'v0', title: 'Exit Music (For A Film)', artist: 'Radiohead', durationSec: 268),
          const RefrytTrack(videoId: 'v1', title: 'Red Swan', artist: 'YOSHIKI', durationSec: 264),
          const RefrytTrack(videoId: 'v2', title: 'veil', artist: 'Keina Suda', durationSec: 210),
        ];
        final likedTracks = [
          const RefrytTrack(videoId: 'l0', title: 'Bauklotze', artist: 'Hiroyuki Sawano', durationSec: 230),
        ];
        final recentTracks = [
          const RefrytTrack(videoId: 'r0', title: 'Kuuchuu Buranko', artist: 'Plastic Tree', durationSec: 320),
        ];

        final snap = RefrytSnapshot(
          installed: true,
          isRunning: true,
          isPlaying: true,
          playbackStatus: 'playing',
          currentIndex: 0,
          positionSec: 83,
          durationSec: 225,
          receivedAtMs: nowMs,
          volumePercent: 70,
          muted: false,
          shuffle: true,
          repeat: 'all',
          canSeek: true,
          perAppVolumeAvailable: true,
          nowPlaying: queueTracks[0],
          queue: queueTracks,
          liked: likedTracks,
          recent: recentTracks,
          totalQueueCount: 3,
          totalLikedCount: 1,
          totalRecentCount: 1,
        );

        final controlsSent = <String>[];
        double? soughtPosition;
        int? jumpedIndex;
        RefrytTrack? playedTrack;
        bool? mutedToggled;
        bool closeCalled = false;

        await tester.pumpWidget(
          MaterialApp(
            theme: CoreDeckTheme.buildTheme(AppThemePreset.dark),
            home: Builder(
              builder: (ctx) => Theme(
                data: GlassDialogTokens.darkOverlayTheme(ctx),
                child: Scaffold(
                  body: RefrytSheetContent(
                    initialSnapshot: snap,
                    onFetchSnapshot: () async => snap,
                    onControl: (act) async {
                      controlsSent.add(act);
                      return (ok: true, message: 'ok');
                    },
                    onSeek: (pos) async {
                      soughtPosition = pos;
                      return (ok: true, message: 'seek ok', positionSec: pos, fallbackUsed: false);
                    },
                    onSetVolume: ({int? volumePercent, bool? mute, bool toggleMute = false}) async {
                      if (toggleMute) mutedToggled = true;
                      return (ok: true, message: 'vol ok', volumePercent: volumePercent ?? 70, muted: mute ?? true);
                    },
                    onJumpQueue: (idx) async {
                      jumpedIndex = idx;
                      return 'Berpindah ke ${queueTracks[idx].title}';
                    },
                    onPlayTrack: (track) async {
                      playedTrack = track;
                      return (ok: true, message: 'Memutar ${track.title}');
                    },
                    onClose: () async {
                      closeCalled = true;
                      return (ok: true, message: 'Refryt ditutup', isRunning: false);
                    },
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 100));

        // 1. Running status pill & dynamic Pause icon (since isPlaying == true)
        expect(find.text('Playing'), findsOneWidget);
        expect(find.text('Tutup Refryt'), findsOneWidget);
        expect(find.byIcon(Icons.pause_rounded), findsOneWidget);
        expect(find.text('1:23'), findsOneWidget);
        expect(find.text('3:45'), findsOneWidget);
        expect(find.text('70%'), findsOneWidget);

        // 2. Zero BackdropFilter inside scrolling track list
        expect(
          find.descendant(
            of: find.byType(ListView),
            matching: find.byType(BackdropFilter),
          ),
          findsNothing,
        );

        // 3. Controls & Mute
        await tester.tap(find.byKey(const ValueKey('refryt_play_pause_btn')));
        await tester.tap(find.byKey(const ValueKey('refryt_shuffle_btn')));
        await tester.tap(find.byKey(const ValueKey('refryt_repeat_btn')));
        await tester.tap(find.byKey(const ValueKey('refryt_mute_btn')));
        await tester.pump(const Duration(milliseconds: 400));

        expect(controlsSent, containsAll(['play_pause', 'shuffle', 'repeat']));
        expect(mutedToggled, isTrue);

        // 4. Drag-to-seek invokes onSeek
        final sliderFinder = find.byKey(const ValueKey('refryt_seek_slider'));
        await tester.drag(sliderFinder, const Offset(80, 0));
        await tester.pump(const Duration(milliseconds: 350));
        expect(soughtPosition, isNotNull);

        // 5. Search bar filters Queue AND preserves original queue index (2) when tapping 'veil'
        await tester.enterText(find.byKey(const ValueKey('refryt_search_field')), 'Keina');
        await tester.pump();
        expect(find.text('veil'), findsOneWidget);
        expect(find.text('Red Swan'), findsNothing);

        await tester.tap(find.text('veil'));
        await tester.pump(const Duration(milliseconds: 450));
        expect(jumpedIndex, 2);

        // Clear search, switch to Liked tab & tap track -> triggers onPlayTrack
        await tester.enterText(find.byKey(const ValueKey('refryt_search_field')), '');
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('refryt_tab_liked')));
        await tester.pump();
        expect(find.text('Bauklotze'), findsOneWidget);
        await tester.tap(find.text('Bauklotze'));
        await tester.pump(const Duration(milliseconds: 500));
        expect(playedTrack?.videoId, 'l0');

        // Switch to Recent tab & tap track -> triggers onPlayTrack
        await tester.tap(find.byKey(const ValueKey('refryt_tab_recent')));
        await tester.pump();
        expect(find.text('Kuuchuu Buranko'), findsOneWidget);
        await tester.tap(find.text('Kuuchuu Buranko'));
        await tester.pump(const Duration(milliseconds: 500));
        expect(playedTrack?.videoId, 'r0');

        // 1-tap Close Refryt button
        await tester.tap(find.byKey(const ValueKey('refryt_lifecycle_btn')));
        await tester.pump(const Duration(milliseconds: 450));
        expect(closeCalled, isTrue);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    testWidgets(
      'RefrytSheetContent shows Stopped pill and Buka Refryt CTA when Refryt is closed',
      (tester) async {
        tester.view.physicalSize = const Size(412, 915);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        bool launchCalled = false;
        const stoppedSnap = RefrytSnapshot(
          installed: true,
          isRunning: false,
          isPlaying: false,
          playbackStatus: 'stopped',
          currentIndex: 0,
          positionSec: 0,
          volumePercent: 50,
          muted: false,
          shuffle: false,
          repeat: 'off',
          queue: [
            RefrytTrack(videoId: 'v0', title: 'Exit Music', artist: 'Radiohead', durationSec: 268),
          ],
          liked: [],
          recent: [],
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: CoreDeckTheme.buildTheme(AppThemePreset.dark),
            home: Builder(
              builder: (ctx) => Theme(
                data: GlassDialogTokens.darkOverlayTheme(ctx),
                child: Scaffold(
                  body: RefrytSheetContent(
                    initialSnapshot: stoppedSnap,
                    onFetchSnapshot: () async => stoppedSnap,
                    onLaunch: () async {
                      launchCalled = true;
                      return (ok: true, message: 'Refryt dibuka.', isRunning: true);
                    },
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.text('Stopped'), findsOneWidget);
        expect(find.text('Playing'), findsNothing);
        expect(find.text('Buka Refryt'), findsOneWidget);
        expect(find.text('Refryt sedang tidak berjalan'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('refryt_lifecycle_btn')));
        await tester.pump(const Duration(milliseconds: 450));
        expect(launchCalled, isTrue);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  });
}
