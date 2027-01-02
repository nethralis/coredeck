import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'core/audio_routing_controller.dart';
import 'core/auto_hide_tab_prefs.dart';
import 'core/connection_manager.dart';
import 'core/deck_service.dart';
import 'core/download_manager.dart';
import 'core/jarvis_controller.dart';
import 'core/native_media_bridge.dart';
import 'core/phone_mic_controller.dart';
import 'core/quick_access_prefs.dart';
import 'core/sync_utils_controller.dart';
import 'core/ui_style_prefs.dart';
import 'core/wallpaper_prefs.dart';
import 'screens/apps/apps_screen.dart';
import 'screens/clipdrop/clipdrop_screen.dart';
import 'screens/deck/deck_screen.dart';
import 'screens/deck/discord_sheet.dart';
import 'screens/guard/guard_screen.dart';
import 'screens/image_preview_screen.dart';
import 'screens/monitor/monitor_screen.dart';
import 'screens/nara/nara_chat_sheet.dart';
import 'screens/nara/nara_memory_sheet.dart';
import 'screens/pairing_qr_screen.dart';
import 'screens/settings_screen.dart';
import 'screens/whatsapp/whatsapp_widgets.dart';
import 'theme/qove_theme.dart';
import 'widgets/floating_quick_access.dart';
import 'widgets/glass_dialog.dart';
import 'widgets/glass_surface.dart';
import 'widgets/jarvis_overlay.dart';
import 'widgets/qove_parallax_intro.dart';
import 'widgets/status_badge.dart';
import 'widgets/wallpaper_backdrop.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const QoveApp());
}

class QoveApp extends StatefulWidget {
  const QoveApp({super.key});

  @override
  State<QoveApp> createState() => _QoveAppState();
}

class _QoveAppState extends State<QoveApp> with WidgetsBindingObserver {
  static const _prefThemePresetKey = 'qove_theme_preset_v3';

  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  final ConnectionManager _connectionManager = ConnectionManager();
  late final AudioRoutingController _audioRoutingController =
      AudioRoutingController(_connectionManager);
  late final JarvisController _jarvisController = JarvisController(_connectionManager);
  late final PhoneMicController _phoneMicController = PhoneMicController(
    _connectionManager,
    onActiveChanged: (active) => _jarvisController.setPausedByExternalMic(active),
  );
  final QuickAccessController _quickAccessController = QuickAccessController();
  final ValueNotifier<String?> _sharedHandoffNotifier = ValueNotifier<String?>(null);
  final ValueNotifier<int> _openDownloadsRequestNotifier = ValueNotifier<int>(0);
  StreamSubscription<Map<String, dynamic>>? _globalWsSub;
  AppThemePreset _themePreset = AppThemePreset.charcoal;
  bool _showIntro = true;
  bool _wasOnlineForAudioPrewarm = false;

  void _onConnectionChangedForPrewarm() {
    final online = _connectionManager.status.isOnline;
    unawaited(SyncUtilsController.instance.syncNativeBridgeConfig(_connectionManager));
    if (online && !_wasOnlineForAudioPrewarm) {
      unawaited(DeckService(_connectionManager).prewarmAudioSnapshot());
    }
    _wasOnlineForAudioPrewarm = online;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadTheme();
    _connectionManager.initialize();
    _connectionManager.addListener(_onConnectionChangedForPrewarm);
    _quickAccessController.load();
    _jarvisController.load();
    AutoHideTabController.instance.load();
    UiStyleController.instance.load();
    WallpaperPrefs.load();
    DownloadManager.instance.init();
    SyncUtilsController.instance.load();
    _jarvisController.attachDeckControllers(
      onSetAudioOutput: (mode) => _audioRoutingController.setMode(
        AudioRoutingModeExt.parse(mode),
      ),
      onTogglePhoneMic: (action) async {
        final normalized = action.trim().toLowerCase();
        if (normalized == 'on' || normalized == 'start' || normalized == 'enable') {
          await _phoneMicController.start();
        } else if (normalized == 'off' || normalized == 'stop' || normalized == 'disable') {
          await _phoneMicController.stop();
        } else {
          await _phoneMicController.toggle();
        }
      },
      onSetPhoneMicLoopback: (enabled) async {
        await _phoneMicController.setLoopback(enabled);
      },
    );
    _setupShareIntentAndAutomations();
    _jarvisController.onOpenSaveMemoryPrompt = (initialTrigger) {
      final ctx = _navigatorKey.currentContext;
      if (ctx != null) {
        showNaraMemorySheet(
          ctx,
          _connectionManager,
          jarvisController: _jarvisController,
          initialTrigger: initialTrigger,
        );
      }
    };
    _jarvisController.onOpenDiscordSheet = (guildQuery) {
      final ctx = _navigatorKey.currentContext;
      if (ctx != null && _connectionManager.status.isOnline) {
        showDiscordControlSheet(
          ctx,
          DeckService(_connectionManager),
          initialGuildQuery: guildQuery,
        );
      }
    };
    _jarvisController.onShowScreenshotPreview = (bytes, title) {
      final nav = _navigatorKey.currentState;
      if (nav != null) {
        nav.push(
          MaterialPageRoute(
            builder: (_) => ImagePreviewScreen(
              imageBytes: bytes,
              title: title,
              filePrefix: 'Qove_AllScreens',
            ),
          ),
        );
      }
    };
  }

  void _setupShareIntentAndAutomations() {
    NativeMediaBridge.setSharedTextCallback((shared) {
      if (shared.trim().isNotEmpty) {
        _sharedHandoffNotifier.value = shared.trim();
      }
    });
    NativeMediaBridge.getPendingSharedText().then((pending) {
      if (pending != null && pending.isNotEmpty) {
        _sharedHandoffNotifier.value = pending;
      }
    });
    NativeMediaBridge.setVideoPlayerCallbacks(
      onDownloadOriginal: ({
        required String url,
        required String filePath,
        required String title,
      }) {
        unawaited(
          DownloadManager.instance
              .downloadVideoOriginal(
                connectionManager: _connectionManager,
                url: url,
                filePath: filePath,
                title: title,
              )
              .catchError((_) => null),
        );
      },
      onOpenDownloadsTab: () {
        _navigatorKey.currentState?.popUntil((route) => route.isFirst);
        _openDownloadsRequestNotifier.value =
            _openDownloadsRequestNotifier.value + 1;
      },
    );

    _globalWsSub = _connectionManager.wsEvents.listen((event) {
      final type = event['type']?.toString() ?? '';
      final evtName = event['event']?.toString() ?? '';
      if (type == 'ring_phone') {
        final action = (event['action'] ?? 'start').toString().toLowerCase();
        if (action == 'stop') {
          unawaited(NativeMediaBridge.stopRingPhone());
        } else {
          final host = (event['fromHost'] ?? 'PC').toString();
          unawaited(NativeMediaBridge.startRingPhone(fromHost: host));
        }
        return;
      }

      if (type == 'auto_clip_screenshot') {
        final fileName = (event['fileName'] ?? '').toString().trim();
        if (fileName.isNotEmpty) {
          unawaited(
            SyncUtilsController.instance.handleIncomingPcClipboardImage(
              _connectionManager,
              fileName,
            ),
          );
        }
        return;
      }

      if (type == 'clipboard_update') {
        SyncUtilsController.instance.recordPcClipboardText(event['text']?.toString());
        return;
      }

      if (type == 'watcher_finished' || type == 'watch_done' || evtName == 'watch_done') {
        final procName = (event['processName'] ?? event['title'] ?? 'PC Process').toString().trim();
        final autoSleep = event['autoSleepTriggered'] == true;
        final body = autoSleep
            ? '$procName finished. PC entering Sleep.'
            : '$procName finished running on PC.';
        unawaited(
          NativeMediaBridge.showLocalNotification(
            title: 'PC Process Finished',
            body: body,
            id: 5182,
          ),
        );
        // Proactive short whisper inside Monitor Mode when a watched build/process finishes!
        if (_jarvisController.activeVideoBounds.value != null) {
          final whisper = autoSleep
              ? '$procName finished. Putting PC to sleep.'
              : '$procName has finished.';
          _jarvisController.announceProactiveWhisper(whisper);
        }
        return;
      }

      if (type != 'hung_app_detected') return;
      final ctx = _navigatorKey.currentContext;
      if (ctx == null || !ctx.mounted) return;
      final pid = event['pid'] is int ? event['pid'] as int : int.tryParse('${event['pid']}') ?? 0;
      final title = (event['title'] ?? event['processName'] ?? 'Application').toString();
      if (pid <= 0) return;
      showGlassConfirmDialog(
        context: ctx,
        title: 'App Not Responding',
        message: '"$title" is unresponsive on PC. Force close now?',
        icon: Icons.warning_amber_rounded,
        cancelLabel: 'Ignore',
        confirmLabel: 'Force Close',
        danger: true,
      ).then((confirmed) async {
        if (confirmed == true) {
          await DeckService(_connectionManager).killHungAppConfirmed(pid);
        }
      });
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final fg = state == AppLifecycleState.resumed;
    _connectionManager.setAppForeground(fg);
    _jarvisController.setAppForeground(fg);
    if (fg) {
      unawaited(SyncUtilsController.instance.syncPhoneClipboardOnResume(_connectionManager));
      unawaited(SyncUtilsController.instance.refreshNativeStatus());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _connectionManager.removeListener(_onConnectionChangedForPrewarm);
    _globalWsSub?.cancel();
    NativeMediaBridge.setSharedTextCallback(null);
    NativeMediaBridge.setVideoPlayerCallbacks();
    _sharedHandoffNotifier.dispose();
    _openDownloadsRequestNotifier.dispose();
    _phoneMicController.dispose();
    _jarvisController.dispose();
    _audioRoutingController.dispose();
    _connectionManager.dispose();
    _quickAccessController.dispose();
    super.dispose();
  }

  Future<void> _loadTheme() async {
    final prefs = await SharedPreferences.getInstance();
    final savedPreset = prefs.getString(_prefThemePresetKey);
    AppThemePreset resolved;
    if (savedPreset != null && savedPreset.isNotEmpty) {
      resolved = QoveTheme.parsePreset(savedPreset);
    } else {
      resolved = AppThemePreset.charcoal;
    }
    if (!mounted) return;
    setState(() => _themePreset = resolved);
  }

  Future<void> _setThemePreset(AppThemePreset preset) async {
    setState(() => _themePreset = preset);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefThemePresetKey, preset.name);
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: UiStyleController.instance,
      builder: (context, _) {
        final activeTheme = QoveTheme.buildTheme(
          _themePreset,
          uiStyle: UiStyleController.instance.style,
        );
        return MaterialApp(
          navigatorKey: _navigatorKey,
          title: 'Qove',
          debugShowCheckedModeBanner: false,
          theme: activeTheme,
          darkTheme: activeTheme,
          themeMode: activeTheme.brightness == Brightness.dark
              ? ThemeMode.dark
              : ThemeMode.light,
          builder: (context, child) {
            return Stack(
              fit: StackFit.expand,
              children: [
                if (child != null) child,
                JarvisOverlay(
                  controller: _jarvisController,
                  navigatorKey: _navigatorKey,
                ),
                AnimatedBuilder(
                  animation: _jarvisController,
                  builder: (ctx, _) {
                    final pending = _jarvisController.pendingWaSend;
                    if (pending == null) return const SizedBox.shrink();
                    return Positioned(
                      left: 12,
                      right: 12,
                      bottom: MediaQuery.paddingOf(ctx).bottom + 84,
                      child: Material(
                        color: Colors.transparent,
                        child: Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 460),
                            child: WhatsAppNaraConfirmCard(
                              pending: pending,
                              onConfirm: (finalText) async {
                                await _jarvisController.confirmPendingWaSend(
                                  editedText: finalText,
                                );
                              },
                              onCancel: () => _jarvisController.cancelPendingWaSend(),
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
                if (_showIntro)
                  QoveParallaxIntro(
                    onFinished: () {
                      if (mounted) setState(() => _showIntro = false);
                    },
                  ),
              ],
            );
          },
          home: QoveShell(
            connectionManager: _connectionManager,
            audioRoutingController: _audioRoutingController,
            phoneMicController: _phoneMicController,
            quickAccessController: _quickAccessController,
            jarvisController: _jarvisController,
            sharedHandoffNotifier: _sharedHandoffNotifier,
            openDownloadsRequestNotifier: _openDownloadsRequestNotifier,
            themePreset: _themePreset,
            onThemePresetChanged: _setThemePreset,
          ),
        );
      },
    );
  }
}

class QoveShell extends StatefulWidget {
  final ConnectionManager connectionManager;
  final AudioRoutingController audioRoutingController;
  final PhoneMicController phoneMicController;
  final QuickAccessController quickAccessController;
  final JarvisController jarvisController;
  final ValueNotifier<String?> sharedHandoffNotifier;
  final ValueNotifier<int> openDownloadsRequestNotifier;
  final AppThemePreset themePreset;
  final ValueChanged<AppThemePreset> onThemePresetChanged;

  const QoveShell({
    super.key,
    required this.connectionManager,
    required this.audioRoutingController,
    required this.phoneMicController,
    required this.quickAccessController,
    required this.jarvisController,
    required this.sharedHandoffNotifier,
    required this.openDownloadsRequestNotifier,
    required this.themePreset,
    required this.onThemePresetChanged,
  });

  @override
  State<QoveShell> createState() => _QoveShellState();
}

class _QoveShellState extends State<QoveShell>
    with TickerProviderStateMixin {
  int _tabIndex = 0;
  int? _programmaticTargetTab;
  bool _edgeHapticFired = false;
  bool _filesSubfolderCanPopUp = false;
  bool _filesSubfolderConsumedBack = false;
  late final PageController _pageController;
  late final AnimationController _navHideCtrl;
  late final AnimationController _pillEmergeCtrl;
  final ValueNotifier<int> _filesSubTabNotifier = ValueNotifier<int>(0);
  bool _navHidden = false;
  double _verticalScrollAccum = 0.0;
  DateTime _lastBackPressAt = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    if (widget.sharedHandoffNotifier.value != null) {
      _tabIndex = 2; // Files tab
    }
    _pageController = PageController(initialPage: _tabIndex);
    _navHideCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 260),
      value: 0.0,
    );
    _pillEmergeCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 300),
      value: 1.0,
    );
    widget.sharedHandoffNotifier.addListener(_onIncomingShare);
    widget.openDownloadsRequestNotifier.addListener(_onOpenDownloadsRequest);
  }

  @override
  void dispose() {
    widget.sharedHandoffNotifier.removeListener(_onIncomingShare);
    widget.openDownloadsRequestNotifier.removeListener(_onOpenDownloadsRequest);
    _filesSubTabNotifier.dispose();
    _navHideCtrl.dispose();
    _pillEmergeCtrl.dispose();
    _pageController.dispose();
    super.dispose();
  }

  void _setNavHidden(bool hidden) {
    if (_navHidden == hidden) return;
    _navHidden = hidden;
    if (hidden) {
      _navHideCtrl.animateTo(
        1.0,
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeInOutCubic,
      );
    } else {
      _navHideCtrl.animateTo(
        0.0,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
      );
    }
  }

  void _triggerFilesPillEmerge() {
    _pillEmergeCtrl.forward(from: 0.0);
  }

  void _selectTab(int idx) {
    _setNavHidden(false);
    if (idx == _tabIndex) return;
    final enteringFiles = idx == 2 && _tabIndex != 2;
    _programmaticTargetTab = idx;
    setState(() => _tabIndex = idx);
    if (enteringFiles) {
      _triggerFilesPillEmerge();
    }
    if (_pageController.hasClients) {
      _pageController
          .animateToPage(
            idx,
            duration: const Duration(milliseconds: 240),
            curve: Curves.easeOutCubic,
          )
          .whenComplete(() {
        if (_programmaticTargetTab == idx) {
          _programmaticTargetTab = null;
        }
      });
    } else {
      _programmaticTargetTab = null;
    }
  }

  void _onIncomingShare() {
    if (widget.sharedHandoffNotifier.value != null && mounted && _tabIndex != 2) {
      _selectTab(2);
    }
  }

  void _onOpenDownloadsRequest() {
    if (!mounted) return;
    if (_tabIndex != 2) {
      _selectTab(2);
    }
  }

  void _handleFilesSubfolderCanGoUpChanged(bool canGoUp) {
    _filesSubfolderCanPopUp = canGoUp;
  }

  void _handleFilesSubfolderBackHandled() {
    _filesSubfolderConsumedBack = true;
    scheduleMicrotask(() => _filesSubfolderConsumedBack = false);
  }

  void _handleHomeBackPress() {
    if (_filesSubfolderCanPopUp || _filesSubfolderConsumedBack) {
      return;
    }
    if (_jarvisController.isActive) {
      _jarvisController.cancel();
      return;
    }

    final now = DateTime.now();
    if (now.difference(_lastBackPressAt) < const Duration(seconds: 2)) {
      SystemNavigator.pop();
      return;
    }
    _lastBackPressAt = now;
    HapticFeedback.selectionClick();
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(
      const SnackBar(
        content: Text('Press Back again to exit'),
        duration: Duration(milliseconds: 1800),
      ),
    );
  }

  ConnectionManager get _connectionManager => widget.connectionManager;
  AudioRoutingController get _audioRoutingController => widget.audioRoutingController;
  QuickAccessController get _quickAccessController => widget.quickAccessController;
  JarvisController get _jarvisController => widget.jarvisController;

  Future<void> _openQrPairing() async {
    await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => PairingQrScreen(connectionManager: _connectionManager),
      ),
    );
  }

  Future<void> _openNaraChat() async {
    await showNaraChatSheet(context, _jarvisController);
  }

  Future<void> _openSettings() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => AnimatedBuilder(
          animation: Listenable.merge([
            _connectionManager,
            _quickAccessController,
            _jarvisController,
            widget.phoneMicController,
            UiStyleController.instance,
          ]),
          builder: (ctx, _) => SettingsScreen(
            connectionManager: _connectionManager,
            quickAccessController: _quickAccessController,
            jarvisController: _jarvisController,
            phoneMicController: widget.phoneMicController,
            themePreset: widget.themePreset,
            onThemePresetChanged: widget.onThemePresetChanged,
            onScanQr: _openQrPairing,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _handleHomeBackPress();
      },
      child: AnimatedBuilder(
        animation: Listenable.merge([
          _connectionManager,
          UiStyleController.instance,
          WallpaperPrefs.notifier,
        ]),
        builder: (context, _) {
          final isGlass = UiStyleController.instance.isGlass;
          final isMatte = UiStyleController.instance.isMatte;
          final hasWallpaper = WallpaperPrefs.notifier.value.hasActiveWallpaper;
          final transparentScaffold = isMatte || isGlass || hasWallpaper;
          final sysBottom = MediaQuery.paddingOf(context).bottom;
          // Main navbar top edge = sysBottom + 12 (bottom pad) + 61 (pill) = sysBottom + 73.
          // Clean 12px gap above main navbar -> pill sits at sysBottom + 85.
          final filesPillBottom = sysBottom + 85.0;
          final navHideTravel = sysBottom + 96.0;

          return Stack(
            children: [
              Positioned.fill(
                child: WallpaperBackdrop(preset: widget.themePreset),
              ),
              Scaffold(
                extendBody: true,
                extendBodyBehindAppBar: transparentScaffold,
                backgroundColor: transparentScaffold
                    ? Colors.transparent
                    : theme.scaffoldBackgroundColor,
                appBar: AppBar(
                  backgroundColor: transparentScaffold ? Colors.transparent : null,
                  surfaceTintColor: Colors.transparent,
                  elevation: 0,
                  scrolledUnderElevation: 0,
                  flexibleSpace: transparentScaffold
                      ? QoveFrostedAppBarBackground(
                          blurSigma: 20.0,
                          feathered: true,
                          curtainHeight: math.max(
                            120.0,
                            MediaQuery.paddingOf(context).top + kToolbarHeight + 30.0,
                          ),
                        )
                      : null,
                  titleSpacing: 16,
                  title: Row(
                    children: [
                      Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Qove',
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 18,
                              height: 1.05,
                              letterSpacing: -0.4,
                            ),
                          ),
                          Text(
                            'by Qeifry',
                            style: TextStyle(
                              fontWeight: FontWeight.w500,
                              fontSize: 10,
                              height: 1.15,
                              letterSpacing: 0.1,
                              color: theme.colorScheme.secondary.withValues(alpha: 0.80),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(width: 10),
                      Container(
                        width: 1,
                        height: 14,
                        color: theme.colorScheme.secondary.withValues(alpha: 0.25),
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: StatusBadge(
                          status: _connectionManager.status,
                          isConnecting: _connectionManager.isConnecting,
                          onTap: _connectionManager.isPaired
                              ? _connectionManager.reconnect
                              : _openQrPairing,
                        ),
                      ),
                    ],
                  ),
                  actions: [
                    IconButton(
                      tooltip: 'Nara Chat',
                      icon: const Icon(Icons.graphic_eq_rounded, size: 20),
                      onPressed: _openNaraChat,
                    ),
                    IconButton(
                      tooltip: 'Scan QR Pairing',
                      icon: const Icon(Icons.qr_code_scanner_rounded, size: 20),
                      onPressed: _openQrPairing,
                    ),
                    IconButton(
                      tooltip: 'Settings',
                      icon: const Icon(Icons.tune_rounded, size: 20),
                      onPressed: _openSettings,
                    ),
                  ],
                ),
                body: Stack(
                  fit: StackFit.expand,
                  children: [
                    NotificationListener<ScrollNotification>(
                      onNotification: (notification) {
                        if (notification.depth == 0) {
                          if (notification is ScrollStartNotification) {
                            _edgeHapticFired = false;
                          } else if (notification is ScrollUpdateNotification &&
                              notification.dragDetails != null) {
                            final m = notification.metrics;
                            final overscrolled =
                                m.pixels < m.minScrollExtent - 18 ||
                                    m.pixels > m.maxScrollExtent + 18;
                            if (overscrolled && !_edgeHapticFired) {
                              _edgeHapticFired = true;
                              HapticFeedback.selectionClick();
                            } else if (!overscrolled &&
                                m.pixels >= m.minScrollExtent &&
                                m.pixels <= m.maxScrollExtent) {
                              _edgeHapticFired = false;
                            }
                          } else if (notification is ScrollEndNotification) {
                            _edgeHapticFired = false;
                          }
                          return false;
                        }

                        if (notification.metrics.axis == Axis.vertical) {
                          if (notification is ScrollUpdateNotification) {
                            final delta = notification.scrollDelta ?? 0.0;
                            final m = notification.metrics;
                            if (m.pixels <= m.minScrollExtent + 8.0) {
                              _verticalScrollAccum = 0.0;
                              _setNavHidden(false);
                            } else if (delta > 0 &&
                                m.pixels > m.minScrollExtent + 24.0 &&
                                m.maxScrollExtent > 80.0) {
                              _verticalScrollAccum =
                                  (_verticalScrollAccum > 0 ? _verticalScrollAccum : 0.0) +
                                      delta;
                              if (_verticalScrollAccum > 22.0) {
                                _setNavHidden(true);
                                _verticalScrollAccum = 0.0;
                              }
                            } else if (delta < 0) {
                              _verticalScrollAccum =
                                  (_verticalScrollAccum < 0 ? _verticalScrollAccum : 0.0) +
                                      delta;
                              if (_verticalScrollAccum < -14.0) {
                                _setNavHidden(false);
                                _verticalScrollAccum = 0.0;
                              }
                            }
                          } else if (notification is ScrollEndNotification) {
                            _verticalScrollAccum = 0.0;
                          }
                        }
                        return false;
                      },
                      child: PageView(
                        controller: _pageController,
                        physics: const BouncingScrollPhysics(),
                        onPageChanged: (i) {
                          if (_programmaticTargetTab != null) {
                            if (i == _programmaticTargetTab) {
                              _programmaticTargetTab = null;
                            } else {
                              return;
                            }
                          }
                          if (i != _tabIndex) {
                            HapticFeedback.selectionClick();
                            _setNavHidden(false);
                            setState(() => _tabIndex = i);
                          }
                        },
                        children: [
                          _KeepAliveTab(
                            child: DeckScreen(
                              connectionManager: _connectionManager,
                              audioRoutingController: _audioRoutingController,
                              phoneMicController: widget.phoneMicController,
                              jarvisController: _jarvisController,
                              onScanQr: _openQrPairing,
                            ),
                          ),
                          _KeepAliveTab(
                            child: AppsScreen(
                              connectionManager: _connectionManager,
                              phoneMicController: widget.phoneMicController,
                              jarvisController: _jarvisController,
                            ),
                          ),
                          _KeepAliveTab(
                            child: ClipDropScreen(
                              connectionManager: _connectionManager,
                              jarvisController: _jarvisController,
                              sharedTextNotifier: widget.sharedHandoffNotifier,
                              openDownloadsRequestNotifier:
                                  widget.openDownloadsRequestNotifier,
                              subTabIndexNotifier: _filesSubTabNotifier,
                              useExternalSubTabPill: true,
                              isActive: _tabIndex == 2,
                              onSubfolderCanGoUpChanged:
                                  _handleFilesSubfolderCanGoUpChanged,
                              onSubfolderBackHandled:
                                  _handleFilesSubfolderBackHandled,
                            ),
                          ),
                          _KeepAliveTab(
                            child: MonitorScreen(
                              connectionManager: _connectionManager,
                              isVisible: _tabIndex == 3,
                            ),
                          ),
                          _KeepAliveTab(
                            child: GuardScreen(
                              connectionManager: _connectionManager,
                            ),
                          ),
                        ],
                      ),
                    ),
                    // Floating Files sub-tab pill: rendered inside Scaffold.body so its
                    // z-index is naturally BEHIND bottomNavigationBar, emerging cleanly
                    // from behind the main navbar and tracking both vertical auto-hide
                    // and real-time horizontal PageView swipes.
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: filesPillBottom,
                      child: AnimatedBuilder(
                        animation: Listenable.merge([
                          _pageController,
                          _navHideCtrl,
                          _pillEmergeCtrl,
                          _filesSubTabNotifier,
                          DownloadManager.instance,
                        ]),
                        builder: (context, _) {
                          final currentPage = (_pageController.hasClients &&
                                  _pageController.positions.length == 1)
                              ? (_pageController.page ?? _tabIndex.toDouble())
                              : _tabIndex.toDouble();
                          final rawProximity =
                              (1.0 - (currentPage - 2.0).abs()).clamp(0.0, 1.0);
                          final swipeT =
                              Curves.easeOutCubic.transform(rawProximity);
                          final hideT = _navHideCtrl.value;
                          final emergeT =
                              Curves.easeOutBack.transform(_pillEmergeCtrl.value);
                          final emergeDy = (1.0 - emergeT) * 14.0;

                          final swipeDropY = (1.0 - swipeT) * 66.0;
                          final scrollTuckY = hideT * (navHideTravel + 58.0);
                          final totalTranslateY =
                              swipeDropY + scrollTuckY + emergeDy;

                          final swipeScale =
                              lerpDouble(0.84, 1.0, swipeT) ?? 1.0;
                          final hideScale =
                              lerpDouble(1.0, 0.90, hideT) ?? 1.0;
                          final totalScale = swipeScale * hideScale;

                          final swipeOpacity =
                              ((rawProximity - 0.10) / 0.90).clamp(0.0, 1.0);
                          final scrollOpacity =
                              (1.0 - hideT * 1.15).clamp(0.0, 1.0);
                          final totalOpacity =
                              (swipeOpacity * scrollOpacity).clamp(0.0, 1.0);

                          if (totalOpacity <= 0.01 && rawProximity <= 0.01) {
                            return const SizedBox.shrink();
                          }

                          return IgnorePointer(
                            ignoring: totalOpacity < 0.25,
                            child: Center(
                              child: Transform.translate(
                                offset: Offset(0, totalTranslateY),
                                child: Transform.scale(
                                  scale: totalScale,
                                  alignment: Alignment.bottomCenter,
                                  child: Opacity(
                                    opacity: totalOpacity,
                                    child: FilesSubTabPill(
                                      selectedIndex: _filesSubTabNotifier.value,
                                      activeDownloadCount:
                                          DownloadManager.instance.activeCount,
                                      accent: accent,
                                      muted: theme.colorScheme.secondary,
                                      onSelected: (subIdx) {
                                        _setNavHidden(false);
                                        _filesSubTabNotifier.value = subIdx;
                                      },
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
                bottomNavigationBar: AnimatedBuilder(
                  animation: _navHideCtrl,
                  builder: (context, child) {
                    final hideT = _navHideCtrl.value;
                    return IgnorePointer(
                      ignoring: hideT > 0.65,
                      child: Transform.translate(
                        offset: Offset(0, hideT * navHideTravel),
                        child: Opacity(
                          opacity: (1.0 - hideT * 0.85).clamp(0.0, 1.0),
                          child: child,
                        ),
                      ),
                    );
                  },
                  child: _FloatingPillNavBar(
                    selectedIndex: _tabIndex,
                    onSelected: _selectTab,
                    accent: accent,
                  ),
                ),
              ),
              FloatingQuickAccessOverlay(
                connectionManager: _connectionManager,
                controller: _quickAccessController,
                audioRoutingController: _audioRoutingController,
                jarvisController: _jarvisController,
                phoneMicController: widget.phoneMicController,
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Floating frosted pill bottom navigation bar featuring:
/// - RepaintBoundary-wrapped vertical [ShaderMask] (`BlendMode.dstIn`) blur curtain
///   transitioning smoothly from transparent top to solid bottom (zero boxy cut-off).
/// - Pure `_dragOffset` (tab-index space `[0..4]`) draggable active indicator pill:
///   tracks the finger directly without fighting [PageController], triggers crisp
///   haptic ticks on tab boundary crossings, and commits on release with a snappy
///   fast-start -> slow-landing (`Curves.easeOutCubic`) settle.
class _FloatingPillNavBar extends StatefulWidget {
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final Color accent;

  const _FloatingPillNavBar({
    required this.selectedIndex,
    required this.onSelected,
    required this.accent,
  });

  @override
  State<_FloatingPillNavBar> createState() => _FloatingPillNavBarState();
}

class _FloatingPillNavBarState extends State<_FloatingPillNavBar>
    with SingleTickerProviderStateMixin {
  static const _snapCurve = Curves.easeOutCubic;
  static const _items = [
    (Icons.dashboard_outlined, Icons.dashboard_rounded, 'Deck'),
    (Icons.apps_outlined, Icons.apps_rounded, 'Apps'),
    (Icons.folder_outlined, Icons.folder_rounded, 'Files'),
    (Icons.monitor_heart_outlined, Icons.monitor_heart_rounded, 'Monitor'),
    (Icons.shield_outlined, Icons.shield_rounded, 'Guard'),
  ];

  late final AnimationController _pillAnimCtrl;

  /// Non-null strictly while a finger is actively dragging the pill, in tab-index
  /// space `[0.0 .. 4.0]`. Never overwritten by [PageController] mid-drag.
  double? _dragOffset;
  int _lastCrossedTab = 0;
  double _animFrom = 0.0;
  double _animTo = 0.0;

  double get _maxIndex => (_items.length - 1).toDouble();

  double get _animatedOffset {
    final t = _snapCurve.transform(_pillAnimCtrl.value);
    return lerpDouble(_animFrom, _animTo, t) ?? _animTo;
  }

  double get _indicatorOffset => _dragOffset ?? _animatedOffset;

  double _dxToTabOffset(double localDx, double trackWidth) {
    if (trackWidth <= 1.0) return widget.selectedIndex.toDouble();
    final pillW = trackWidth / _items.length;
    final travel = trackWidth - pillW;
    if (travel <= 1.0) return 0.0;
    final norm = ((localDx - pillW * 0.5) / travel).clamp(0.0, 1.0);
    return norm * _maxIndex;
  }

  int _dxToTabIndex(double localDx, double trackWidth) {
    if (trackWidth <= 1.0) return widget.selectedIndex;
    final raw = (localDx / (trackWidth / _items.length)).floor();
    return raw.clamp(0, _items.length - 1);
  }

  @override
  void initState() {
    super.initState();
    _animFrom = widget.selectedIndex.toDouble();
    _animTo = _animFrom;
    _lastCrossedTab = widget.selectedIndex;
    _pillAnimCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 240),
      value: 1.0,
    );
  }

  @override
  void didUpdateWidget(covariant _FloatingPillNavBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Ignore external tab updates while the finger owns `_dragOffset`.
    if (_dragOffset != null) return;
    if (oldWidget.selectedIndex != widget.selectedIndex) {
      final target = widget.selectedIndex.toDouble();
      if ((_animTo - target).abs() > 0.001) {
        _animFrom = _animatedOffset;
        _animTo = target;
        _lastCrossedTab = widget.selectedIndex;
        _pillAnimCtrl.forward(from: 0.0);
      }
    }
  }

  @override
  void dispose() {
    _pillAnimCtrl.dispose();
    super.dispose();
  }

  void _commitToTab(int target, {required double fromOffset}) {
    final clampedTarget = target.clamp(0, _items.length - 1);
    setState(() {
      _dragOffset = null;
      _lastCrossedTab = clampedTarget;
      _animFrom = fromOffset;
      _animTo = clampedTarget.toDouble();
    });
    _pillAnimCtrl.forward(from: 0.0);
    widget.onSelected(clampedTarget);
  }

  void _handleTapUp(TapUpDetails details, double trackWidth) {
    final target = _dxToTabIndex(details.localPosition.dx, trackWidth);
    HapticFeedback.selectionClick();
    _commitToTab(target, fromOffset: _indicatorOffset);
  }

  void _handleDragStart(DragStartDetails details, double trackWidth) {
    _pillAnimCtrl.stop();
    final nextOffset = _dxToTabOffset(details.localPosition.dx, trackWidth);
    final crossed = nextOffset.round().clamp(0, _items.length - 1);
    HapticFeedback.selectionClick();
    setState(() {
      _dragOffset = nextOffset;
      _lastCrossedTab = crossed;
    });
  }

  void _handleDragUpdate(DragUpdateDetails details, double trackWidth) {
    final nextOffset = _dxToTabOffset(details.localPosition.dx, trackWidth);
    final crossed = nextOffset.round().clamp(0, _items.length - 1);
    if (crossed != _lastCrossedTab) {
      HapticFeedback.selectionClick();
    }
    setState(() {
      _dragOffset = nextOffset;
      _lastCrossedTab = crossed;
    });
  }

  void _handleDragEnd(DragEndDetails details) {
    final start = _dragOffset ?? _animatedOffset;
    final velocity = details.primaryVelocity ?? 0.0;
    int target = start.round().clamp(0, _items.length - 1);
    if (velocity > 420 && target < _items.length - 1 && (start - target) > -0.25) {
      target += 1;
    } else if (velocity < -420 && target > 0 && (start - target) < 0.25) {
      target -= 1;
    }
    if (target != _lastCrossedTab) {
      HapticFeedback.selectionClick();
    }
    _commitToTab(target, fromOffset: start);
  }

  void _handleDragCancel() {
    final start = _dragOffset ?? _animatedOffset;
    final target = start.round().clamp(0, _items.length - 1);
    _commitToTab(target, fromOffset: start);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = widget.accent;
    final muted = theme.colorScheme.secondary;
    final fadeBase = theme.scaffoldBackgroundColor;

    return RepaintBoundary(
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // Feathered vertical matte curtain — zero hard rectangular box edge!
          Positioned.fill(
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      fadeBase.withValues(alpha: 0.0),
                      fadeBase.withValues(alpha: 0.82),
                      fadeBase,
                    ],
                    stops: const [0.0, 0.44, 0.84],
                  ),
                ),
              ),
            ),
          ),
          // Machined Double-Bezel Plain Floating NavBar (NO inner pill box!)
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
              child: GlassSurface(
                enableBlur: false,
                borderRadius: BorderRadius.circular(28),
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
                child: SizedBox(
                  height: 50,
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final trackWidth = constraints.maxWidth;

                      return GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTapUp: (d) => _handleTapUp(d, trackWidth),
                        onHorizontalDragStart: (d) => _handleDragStart(d, trackWidth),
                        onHorizontalDragUpdate: (d) => _handleDragUpdate(d, trackWidth),
                        onHorizontalDragEnd: _handleDragEnd,
                        onHorizontalDragCancel: _handleDragCancel,
                        child: AnimatedBuilder(
                          animation: _pillAnimCtrl,
                          builder: (context, _) {
                            final offset = _indicatorOffset;
                            final activeIdx = offset.round().clamp(0, _items.length - 1);

                            return Row(
                              children: [
                                for (int i = 0; i < _items.length; i++)
                                  Expanded(
                                    child: Builder(
                                      builder: (_) {
                                        final proximity =
                                            (1.0 - (offset - i).abs()).clamp(0.0, 1.0);
                                        final isPrimary = activeIdx == i;
                                        final color =
                                            Color.lerp(muted, accent, proximity) ?? muted;

                                        return Center(
                                          child: AnimatedScale(
                                            duration: const Duration(milliseconds: 160),
                                            curve: Curves.easeOutCubic,
                                            scale: isPrimary ? 1.05 : 1.0,
                                            child: Column(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Icon(
                                                  isPrimary ? _items[i].$2 : _items[i].$1,
                                                  size: 20,
                                                  color: color,
                                                ),
                                                const SizedBox(height: 2),
                                                Text(
                                                  _items[i].$3,
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 10.5,
                                                    fontWeight: isPrimary
                                                        ? FontWeight.w600
                                                        : FontWeight.w500,
                                                    color: color,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        );
                                      },
                                    ),
                                  ),
                              ],
                            );
                          },
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _KeepAliveTab extends StatefulWidget {
  final Widget child;
  const _KeepAliveTab({required this.child});

  @override
  State<_KeepAliveTab> createState() => _KeepAliveTabState();
}

class _KeepAliveTabState extends State<_KeepAliveTab> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}
