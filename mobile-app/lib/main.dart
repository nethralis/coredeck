import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter, lerpDouble;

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
import 'theme/coredeck_theme.dart';
import 'widgets/floating_quick_access.dart';
import 'widgets/glass_dialog.dart';
import 'widgets/glass_surface.dart';
import 'widgets/jarvis_overlay.dart';
import 'widgets/status_badge.dart';
import 'widgets/wallpaper_backdrop.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const CoreDeckApp());
}

class CoreDeckApp extends StatefulWidget {
  const CoreDeckApp({super.key});

  @override
  State<CoreDeckApp> createState() => _CoreDeckAppState();
}

class _CoreDeckAppState extends State<CoreDeckApp> with WidgetsBindingObserver {
  static const _prefThemePresetKey = 'coredeck_theme_preset_v2';
  static const _prefLegacyThemeKey = 'coredeck_theme_mode';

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
  StreamSubscription<Map<String, dynamic>>? _globalWsSub;
  AppThemePreset _themePreset = AppThemePreset.dark;
  bool _wasOnlineForAudioPrewarm = false;

  void _onConnectionChangedForPrewarm() {
    final online = _connectionManager.status.isOnline;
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
              filePrefix: 'CoreDeck_AllScreens',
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

    _globalWsSub = _connectionManager.wsEvents.listen((event) {
      final type = event['type']?.toString() ?? '';
      final evtName = event['event']?.toString() ?? '';
      if (type == 'watcher_finished' || type == 'watch_done' || evtName == 'watch_done') {
        final procName = (event['processName'] ?? event['title'] ?? 'Proses PC').toString().trim();
        final autoSleep = event['autoSleepTriggered'] == true;
        final body = autoSleep
            ? '$procName selesai · PC otomatis masuk mode Sleep.'
            : '$procName udah selesai berjalan di PC.';
        unawaited(
          NativeMediaBridge.showLocalNotification(
            title: 'Proses PC Selesai',
            body: body,
            id: 5182,
          ),
        );
        // Proactive short whisper inside Monitor Mode when a watched build/process finishes!
        if (_jarvisController.activeVideoBounds.value != null) {
          final whisper = autoSleep
              ? 'Eh, $procName udah kelar nih — PC lanjut masuk Sleep.'
              : 'Eh, $procName udah kelar nih.';
          _jarvisController.announceProactiveWhisper(whisper);
        }
        return;
      }

      if (type != 'hung_app_detected') return;
      final ctx = _navigatorKey.currentContext;
      if (ctx == null || !ctx.mounted) return;
      final pid = event['pid'] is int ? event['pid'] as int : int.tryParse('${event['pid']}') ?? 0;
      final title = (event['title'] ?? event['processName'] ?? 'Aplikasi').toString();
      if (pid <= 0) return;
      showGlassConfirmDialog(
        context: ctx,
        title: 'Aplikasi Tidak Merespons',
        message: '"$title" terdeteksi hang di PC. Tutup paksa sekarang?',
        icon: Icons.warning_amber_rounded,
        cancelLabel: 'Abaikan',
        confirmLabel: 'Tutup Paksa',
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
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _connectionManager.removeListener(_onConnectionChangedForPrewarm);
    _globalWsSub?.cancel();
    NativeMediaBridge.setSharedTextCallback(null);
    _sharedHandoffNotifier.dispose();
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
      resolved = CoreDeckTheme.parsePreset(savedPreset);
    } else {
      final legacy = prefs.getString(_prefLegacyThemeKey);
      resolved = legacy == 'light' ? AppThemePreset.light : AppThemePreset.dark;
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
        final activeTheme = CoreDeckTheme.buildTheme(
          _themePreset,
          uiStyle: UiStyleController.instance.style,
        );
        return MaterialApp(
          navigatorKey: _navigatorKey,
          title: 'CoreDeck',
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
              ],
            );
          },
          home: CoreDeckShell(
            connectionManager: _connectionManager,
            audioRoutingController: _audioRoutingController,
            phoneMicController: _phoneMicController,
            quickAccessController: _quickAccessController,
            jarvisController: _jarvisController,
            sharedHandoffNotifier: _sharedHandoffNotifier,
            themePreset: _themePreset,
            onThemePresetChanged: _setThemePreset,
          ),
        );
      },
    );
  }
}

class CoreDeckShell extends StatefulWidget {
  final ConnectionManager connectionManager;
  final AudioRoutingController audioRoutingController;
  final PhoneMicController phoneMicController;
  final QuickAccessController quickAccessController;
  final JarvisController jarvisController;
  final ValueNotifier<String?> sharedHandoffNotifier;
  final AppThemePreset themePreset;
  final ValueChanged<AppThemePreset> onThemePresetChanged;

  const CoreDeckShell({
    super.key,
    required this.connectionManager,
    required this.audioRoutingController,
    required this.phoneMicController,
    required this.quickAccessController,
    required this.jarvisController,
    required this.sharedHandoffNotifier,
    required this.themePreset,
    required this.onThemePresetChanged,
  });

  @override
  State<CoreDeckShell> createState() => _CoreDeckShellState();
}

class _CoreDeckShellState extends State<CoreDeckShell> {
  int _tabIndex = 0;
  int? _programmaticTargetTab;
  late final PageController _pageController;
  DateTime _lastBackPressAt = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    if (widget.sharedHandoffNotifier.value != null) {
      _tabIndex = 2; // Files tab
    }
    _pageController = PageController(initialPage: _tabIndex);
    widget.sharedHandoffNotifier.addListener(_onIncomingShare);
  }

  @override
  void dispose() {
    widget.sharedHandoffNotifier.removeListener(_onIncomingShare);
    _pageController.dispose();
    super.dispose();
  }

  void _selectTab(int idx) {
    if (idx == _tabIndex) return;
    _programmaticTargetTab = idx;
    setState(() => _tabIndex = idx);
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

  void _handleHomeBackPress() {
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
        content: Text('Tekan Back sekali lagi untuk keluar'),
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
    const titles = ['CoreDeck', 'Apps', 'Files', 'Monitor', 'Guard'];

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
          final hasWallpaper = WallpaperPrefs.notifier.value.hasActiveWallpaper;
          final transparentScaffold = isGlass || hasWallpaper;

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
                      ? CoreDeckFrostedAppBarBackground(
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
                      Text(
                        titles[_tabIndex],
                        style: const TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 18,
                          letterSpacing: -0.35,
                        ),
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
                      tooltip: 'Pengaturan',
                      icon: const Icon(Icons.tune_rounded, size: 20),
                      onPressed: _openSettings,
                    ),
                  ],
                ),
                body: PageView(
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
                bottomNavigationBar: _FloatingPillNavBar(
                  selectedIndex: _tabIndex,
                  onSelected: _selectTab,
                  accent: accent,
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
    final isDark = theme.brightness == Brightness.dark;
    final isGlass = UiStyleController.instance.isGlass;
    final hasWallpaper = WallpaperPrefs.notifier.value.hasActiveWallpaper;
    final useFrostedCurtain = isGlass || hasWallpaper;
    final accent = widget.accent;
    final muted = theme.colorScheme.secondary;
    final fadeBase = isDark ? const Color(0xFF05070C) : const Color(0xFFEDF2F8);

    return RepaintBoundary(
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // Feathered vertical ShaderMask (dstIn) blur curtain — zero hard rectangular box edge!
          Positioned.fill(
            child: IgnorePointer(
              child: useFrostedCurtain
                  ? ShaderMask(
                      blendMode: BlendMode.dstIn,
                      shaderCallback: (Rect bounds) => const LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Colors.transparent,
                          Color(0x52000000),
                          Color(0xD8000000),
                          Colors.black,
                        ],
                        stops: [0.0, 0.28, 0.62, 1.0],
                      ).createShader(bounds),
                      child: ClipRect(
                        child: BackdropFilter(
                          filter: ImageFilter.blur(sigmaX: 16.0, sigmaY: 16.0),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [
                                  fadeBase.withValues(alpha: 0.0),
                                  fadeBase.withValues(
                                    alpha: isDark
                                        ? (hasWallpaper ? 0.24 : 0.34)
                                        : (hasWallpaper ? 0.18 : 0.24),
                                  ),
                                  fadeBase.withValues(
                                    alpha: isDark
                                        ? (hasWallpaper ? 0.64 : 0.78)
                                        : (hasWallpaper ? 0.56 : 0.72),
                                  ),
                                ],
                                stops: const [0.0, 0.48, 1.0],
                              ),
                            ),
                            child: const SizedBox.expand(),
                          ),
                        ),
                      ),
                    )
                  : DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            theme.scaffoldBackgroundColor.withValues(alpha: 0.0),
                            theme.scaffoldBackgroundColor.withValues(alpha: 0.85),
                            theme.scaffoldBackgroundColor,
                          ],
                          stops: const [0.0, 0.38, 0.78],
                        ),
                      ),
                    ),
            ),
          ),
          // Floating Pill Dock
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 22, 14, 12),
              child: GlassSurface(
                enableBlur: useFrostedCurtain,
                blurSigma: 20.0,
                borderRadius: BorderRadius.circular(30),
                padding: const EdgeInsets.all(4),
                child: SizedBox(
                  height: 52,
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final trackWidth = constraints.maxWidth;
                      final pillWidth = trackWidth / _items.length;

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
                            final isDragging = _dragOffset != null;
                            final offset = _indicatorOffset;
                            final activeIdx = offset.round().clamp(0, _items.length - 1);

                            return Stack(
                              children: [
                                // Pure GPU-translated indicator pill (never fights PageController)
                                Transform.translate(
                                  offset: Offset(offset * pillWidth, 0),
                                  child: SizedBox(
                                    width: pillWidth,
                                    height: double.infinity,
                                    child: AnimatedScale(
                                      duration: const Duration(milliseconds: 140),
                                      curve: Curves.easeOutCubic,
                                      scale: isDragging ? 1.04 : 1.0,
                                      child: DecoratedBox(
                                        decoration: BoxDecoration(
                                          color: accent.withValues(
                                            alpha: useFrostedCurtain
                                                ? (isDark
                                                    ? (isDragging ? 0.30 : 0.22)
                                                    : (isDragging ? 0.22 : 0.15))
                                                : (isDark ? 0.18 : 0.14),
                                          ),
                                          borderRadius: BorderRadius.circular(26),
                                          border: Border.all(
                                            color: accent.withValues(
                                              alpha: useFrostedCurtain
                                                  ? (isDark
                                                      ? (isDragging ? 0.64 : 0.44)
                                                      : (isDragging ? 0.46 : 0.30))
                                                  : (isDark ? 0.36 : 0.26),
                                            ),
                                            width: isDragging ? 1.15 : 0.9,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                // 5 Tab icons + labels with proximity-interpolated highlight
                                Row(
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
                                            );
                                          },
                                        ),
                                      ),
                                  ],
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
