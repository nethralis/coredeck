import 'dart:async';

import 'package:coredeck_mobile/core/apps_service.dart';
import 'package:coredeck_mobile/core/connection_manager.dart';
import 'package:coredeck_mobile/core/deck_service.dart';
import 'package:coredeck_mobile/core/quick_access_prefs.dart';
import 'package:coredeck_mobile/models/deck_models.dart';
import 'package:coredeck_mobile/screens/apps/refryt_sheet.dart';
import 'package:coredeck_mobile/theme/coredeck_theme.dart';
import 'package:coredeck_mobile/widgets/floating_quick_access.dart';
import 'package:coredeck_mobile/widgets/glass_dialog.dart';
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

class _FakeAppsService extends AppsService {
  RefrytSnapshot? snapshotToReturn;
  bool throwOnSnapshot = false;
  final List<String> controlActions = [];

  _FakeAppsService(super.connectionManager, {this.snapshotToReturn});

  @override
  Future<RefrytSnapshot> getRefrytSnapshot() async {
    if (throwOnSnapshot) {
      throw StateError('Simulated timeout/error');
    }
    return snapshotToReturn!;
  }

  @override
  Future<({bool ok, String message})> refrytControl(
    String action, {
    bool? shuffle,
    String? repeat,
  }) async {
    controlActions.add(action);
    return (ok: true, message: 'ok');
  }
}

class _FakeDeckService extends DeckService {
  final List<List<String>> sentKeyCombos = [];

  _FakeDeckService(super.connectionManager);

  @override
  void sendKeyboardCombo(List<String> keys) {
    sentKeyCombos.add(List<String>.from(keys));
  }
}

RefrytSnapshot _makeSnapshot({
  required DateTime anchor,
  bool isRunning = true,
  bool isPlaying = true,
  double positionSec = 30.0,
  double durationSec = 240.0,
  int volumePercent = 50,
  bool muted = false,
  String videoId = 'v0',
  String title = 'Exit Music (For A Film)',
}) {
  final track = RefrytTrack(
    videoId: videoId,
    title: title,
    artist: 'Radiohead',
    durationSec: durationSec.round(),
  );
  return RefrytSnapshot(
    installed: true,
    isRunning: isRunning,
    isPlaying: isPlaying,
    playbackStatus: !isRunning ? 'stopped' : (isPlaying ? 'playing' : 'paused'),
    currentIndex: 0,
    positionSec: positionSec,
    durationSec: durationSec,
    receivedAtMs: anchor.millisecondsSinceEpoch,
    volumePercent: volumePercent,
    muted: muted,
    shuffle: false,
    repeat: 'off',
    canSeek: true,
    perAppVolumeAvailable: true,
    nowPlaying: track,
    queue: [track],
    liked: const [],
    recent: const [],
    totalQueueCount: 1,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('v0.23.1 Refryt Anti-Teleport Volume & Seek + 250ms Smooth Ticker', () {
    testWidgets(
      'Volume slider optimistic lock + 900ms settle cooldown + _volumeSeq rejects stale WS & out-of-order responses',
      (tester) async {
        tester.view.physicalSize = const Size(412, 915);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        var fakeNow = DateTime.utc(2026, 12, 30, 12, 0, 0);
        final wsCtrl = StreamController<Map<String, dynamic>>.broadcast();
        addTearDown(wsCtrl.close);

        var serverSnapshot = _makeSnapshot(anchor: fakeNow, volumePercent: 50, isPlaying: false);
        int fetchCount = 0;

        // Capture volume requests so we can resolve an older mid-drag response OUT OF ORDER
        final volCompleters = <Completer<({bool ok, String message, int? volumePercent, bool? muted})>>[];
        final volRequests = <int>[];

        await tester.pumpWidget(
          MaterialApp(
            theme: CoreDeckTheme.buildTheme(AppThemePreset.dark),
            home: Builder(
              builder: (ctx) => Theme(
                data: GlassDialogTokens.darkOverlayTheme(ctx),
                child: Scaffold(
                  body: RefrytSheetContent(
                    initialSnapshot: serverSnapshot,
                    wsEvents: wsCtrl.stream,
                    clock: () => fakeNow,
                    onFetchSnapshot: () async {
                      fetchCount++;
                      return serverSnapshot;
                    },
                    onSetVolume: ({int? volumePercent, bool? mute, bool toggleMute = false}) {
                      volRequests.add(volumePercent ?? -1);
                      final c = Completer<({bool ok, String message, int? volumePercent, bool? muted})>();
                      volCompleters.add(c);
                      return c.future;
                    },
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('50%'), findsOneWidget);

        // 1. Start dragging volume slider right (toward ~85%) and fire WS update MID-DRAG
        final volSliderFinder = find.byKey(const ValueKey('refryt_volume_slider'));
        final sliderCenter = tester.getCenter(volSliderFinder);
        final gesture = await tester.startGesture(sliderCenter);
        await gesture.moveBy(const Offset(50, 0));
        await tester.pump(const Duration(milliseconds: 100)); // triggers 90ms debounce call #1

        // WS update arriving mid-drag MUST NOT trigger _load(silent: true)!
        wsCtrl.add({'type': 'refryt_update', 'volumePercent': 50});
        await tester.pump(const Duration(milliseconds: 20));
        expect(fetchCount, 0, reason: 'No _load(silent: true) may fire mid-drag on Volume!');

        // Drag further right and release (final commit call #2)
        await gesture.moveBy(const Offset(40, 0));
        await tester.pump();
        await gesture.up();
        await tester.pump();

        final sliderAfterRelease = tester.widget<Slider>(volSliderFinder);
        final committedVol = sliderAfterRelease.value.round();
        expect(committedVol, greaterThan(65));
        expect(find.text('$committedVol%'), findsOneWidget);

        // 2. Inside 900ms settle cooldown (at +300ms):
        //    (a) Stale WS refryt_update triggers _load returning OLD server volume 50%
        fakeNow = fakeNow.add(const Duration(milliseconds: 300));
        wsCtrl.add({'type': 'refryt_update', 'volumePercent': 50});
        await tester.pump(const Duration(milliseconds: 50));
        expect(fetchCount, 1);
        expect(
          tester.widget<Slider>(volSliderFinder).value.round(),
          committedVol,
          reason: 'Stale snapshot inside 900ms settle window must NOT teleport volume back to 50%!',
        );

        //    (b) Out-of-order stale response #1 resolves AFTER final commit #2 with old volume 58%
        if (volCompleters.length >= 2) {
          volCompleters.first.complete((ok: true, message: 'stale', volumePercent: 58, muted: false));
          await tester.pump();
          expect(
            tester.widget<Slider>(volSliderFinder).value.round(),
            committedVol,
            reason: 'Stale _volumeSeq response must be dropped!',
          );
          volCompleters.last.complete((ok: true, message: 'final', volumePercent: committedVol, muted: false));
          await tester.pump();
        } else if (volCompleters.isNotEmpty) {
          volCompleters.last.complete((ok: true, message: 'final', volumePercent: committedVol, muted: false));
          await tester.pump();
        }

        // 3. After 900ms settle cooldown expires (+1000ms), fresh server snapshot is accepted cleanly
        fakeNow = fakeNow.add(const Duration(milliseconds: 1000));
        serverSnapshot = _makeSnapshot(anchor: fakeNow, volumePercent: 77, isPlaying: false);
        wsCtrl.add({'type': 'refryt_update', 'volumePercent': 77});
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.widget<Slider>(volSliderFinder).value.round(), 77);
        expect(find.text('77%'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
      },
    );

    testWidgets(
      'Seek bar anti-teleport rejects stale snapback, 250ms ticker interpolates smoothly, and >1.5s threshold controls resync',
      (tester) async {
        tester.view.physicalSize = const Size(412, 915);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        var fakeNow = DateTime.utc(2026, 12, 30, 12, 0, 0);
        final wsCtrl = StreamController<Map<String, dynamic>>.broadcast();
        addTearDown(wsCtrl.close);

        var serverSnapshot = _makeSnapshot(
          anchor: fakeNow,
          isRunning: true,
          isPlaying: true,
          positionSec: 30.0,
          durationSec: 240.0,
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: CoreDeckTheme.buildTheme(AppThemePreset.dark),
            home: Builder(
              builder: (ctx) => Theme(
                data: GlassDialogTokens.darkOverlayTheme(ctx),
                child: Scaffold(
                  body: RefrytSheetContent(
                    initialSnapshot: serverSnapshot,
                    wsEvents: wsCtrl.stream,
                    clock: () => fakeNow,
                    onFetchSnapshot: () async => serverSnapshot,
                    onSeek: (pos) async => (
                      ok: true,
                      message: 'seek ok',
                      positionSec: pos,
                      fallbackUsed: false,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final seekSliderFinder = find.byKey(const ValueKey('refryt_seek_slider'));
        expect(tester.widget<Slider>(seekSliderFinder).value, closeTo(30.0, 0.1));

        // 1. Verify 250ms smooth local interpolation ticker (advances smoothly in 250ms increments!)
        fakeNow = fakeNow.add(const Duration(milliseconds: 250));
        await tester.pump(const Duration(milliseconds: 250));
        expect(tester.widget<Slider>(seekSliderFinder).value, closeTo(30.25, 0.08));

        fakeNow = fakeNow.add(const Duration(milliseconds: 500));
        await tester.pump(const Duration(milliseconds: 500));
        expect(tester.widget<Slider>(seekSliderFinder).value, closeTo(30.75, 0.08));

        // 2. Drag seek slider forward and release -> optimistic position locked for 900ms
        await tester.drag(seekSliderFinder, const Offset(120, 0));
        await tester.pump();
        final soughtPos = tester.widget<Slider>(seekSliderFinder).value;
        expect(soughtPos, greaterThan(80.0));

        // Stale WS snapshot returning old position 31.0s at +300ms MUST be rejected!
        fakeNow = fakeNow.add(const Duration(milliseconds: 300));
        serverSnapshot = _makeSnapshot(anchor: fakeNow, isPlaying: true, positionSec: 31.0, durationSec: 240.0);
        wsCtrl.add({'type': 'refryt_update', 'positionSec': 31.0});
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          tester.widget<Slider>(seekSliderFinder).value,
          greaterThan(80.0),
          reason: 'Stale SMTC snapshot inside 900ms settle window must NOT snap seek slider back to 31s!',
        );

        // 3. Outside settle window (+1200ms):
        //    (a) Small drift (0.8s <= 1.5s) MUST NOT cause jitter/resync
        fakeNow = fakeNow.add(const Duration(milliseconds: 1200));
        await tester.pump(const Duration(milliseconds: 250));
        final expectedLocal = tester.widget<Slider>(seekSliderFinder).value;
        serverSnapshot = _makeSnapshot(
          anchor: fakeNow,
          isPlaying: true,
          positionSec: expectedLocal - 0.8,
          durationSec: 240.0,
        );
        wsCtrl.add({'type': 'refryt_update'});
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          tester.widget<Slider>(seekSliderFinder).value,
          closeTo(expectedLocal, 0.2),
          reason: 'Drift <= 1.5s should keep smooth local position without jitter!',
        );

        //    (b) Large drift (> 1.5s, e.g. user skipped on PC to 200.0s) resyncs immediately
        serverSnapshot = _makeSnapshot(
          anchor: fakeNow,
          isPlaying: true,
          positionSec: 200.0,
          durationSec: 240.0,
        );
        wsCtrl.add({'type': 'refryt_update'});
        await tester.pump(const Duration(milliseconds: 50));
        expect(tester.widget<Slider>(seekSliderFinder).value, closeTo(200.0, 0.2));

        //    (c) Track change resets position immediately even if seek was locked
        serverSnapshot = _makeSnapshot(
          anchor: fakeNow,
          isPlaying: true,
          positionSec: 4.0,
          durationSec: 210.0,
          videoId: 'v1_new_track',
          title: 'Red Swan',
        );
        wsCtrl.add({'type': 'refryt_update'});
        await tester.pump(const Duration(milliseconds: 50));
        expect(tester.widget<Slider>(seekSliderFinder).value, closeTo(4.0, 0.2));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
      },
    );
  });

  group('v0.23.1 FloatingQuickAccessOverlay Play/Pause Smart Refryt Routing', () {
    testWidgets(
      'Routes Play/Pause strictly to appsService.refrytControl when Refryt is running (zero global MEDIA_PLAY_PAUSE)',
      (tester) async {
        tester.view.physicalSize = const Size(412, 915);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final conn = _OnlineFakeConnectionManager();
        final qa = QuickAccessController();
        await qa.setEnabled(true);
        await qa.toggleAction(QuickAccessActionId.playPause, true);

        final fakeApps = _FakeAppsService(
          conn,
          snapshotToReturn: _makeSnapshot(
            anchor: DateTime.now(),
            isRunning: true,
            isPlaying: true,
          ),
        );
        final fakeDeck = _FakeDeckService(conn);

        await tester.pumpWidget(
          MaterialApp(
            theme: CoreDeckTheme.buildTheme(AppThemePreset.dark),
            home: Scaffold(
              body: Stack(
                children: [
                  const SizedBox.expand(),
                  FloatingQuickAccessOverlay(
                    connectionManager: conn,
                    controller: qa,
                    appsService: fakeApps,
                    deckService: fakeDeck,
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));

        // Expand orb & tap Play/Pause while Refryt is playing
        await tester.tap(find.byIcon(Icons.widgets_rounded));
        await tester.pump(const Duration(milliseconds: 260));
        await tester.ensureVisible(find.text('Media Play / Pause'));
        await tester.pump();
        await tester.tap(find.text('Media Play / Pause'));
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump(const Duration(milliseconds: 350));

        expect(fakeApps.controlActions, ['play_pause']);
        expect(fakeDeck.sentKeyCombos, isEmpty);
        expect(find.text('Refryt Dijeda'), findsOneWidget);

        // Now Refryt is running but paused -> tapping shows 'Refryt Diputar'
        fakeApps.snapshotToReturn = _makeSnapshot(
          anchor: DateTime.now(),
          isRunning: true,
          isPlaying: false,
        );
        await tester.tap(find.byIcon(Icons.widgets_rounded));
        await tester.pump(const Duration(milliseconds: 260));
        await tester.ensureVisible(find.text('Media Play / Pause'));
        await tester.pump();
        await tester.tap(find.text('Media Play / Pause'));
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump(const Duration(milliseconds: 350));

        expect(fakeApps.controlActions, ['play_pause', 'play_pause']);
        expect(fakeDeck.sentKeyCombos, isEmpty);
        expect(find.text('Refryt Diputar'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        qa.dispose();
        conn.dispose();
      },
    );

    testWidgets(
      'Falls back to global MEDIA_PLAY_PAUSE only when Refryt is NOT running',
      (tester) async {
        tester.view.physicalSize = const Size(412, 915);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final conn = _OnlineFakeConnectionManager();
        final qa = QuickAccessController();
        await qa.setEnabled(true);
        await qa.toggleAction(QuickAccessActionId.playPause, true);

        final fakeApps = _FakeAppsService(
          conn,
          snapshotToReturn: _makeSnapshot(
            anchor: DateTime.now(),
            isRunning: false,
            isPlaying: false,
          ),
        );
        final fakeDeck = _FakeDeckService(conn);

        await tester.pumpWidget(
          MaterialApp(
            theme: CoreDeckTheme.buildTheme(AppThemePreset.dark),
            home: Scaffold(
              body: Stack(
                children: [
                  const SizedBox.expand(),
                  FloatingQuickAccessOverlay(
                    connectionManager: conn,
                    controller: qa,
                    appsService: fakeApps,
                    deckService: fakeDeck,
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));

        await tester.tap(find.byIcon(Icons.widgets_rounded));
        await tester.pump(const Duration(milliseconds: 260));
        await tester.ensureVisible(find.text('Media Play / Pause'));
        await tester.pump();
        await tester.tap(find.text('Media Play / Pause'));
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump(const Duration(milliseconds: 350));

        expect(fakeApps.controlActions, isEmpty);
        expect(fakeDeck.sentKeyCombos, [
          ['MEDIA_PLAY_PAUSE'],
        ]);
        expect(find.text('Media Play/Pause dikirim'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        qa.dispose();
        conn.dispose();
      },
    );
  });
}
