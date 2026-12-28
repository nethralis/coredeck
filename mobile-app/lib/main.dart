import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'core/audio_routing_controller.dart';
import 'core/auto_hide_tab_prefs.dart';
import 'core/connection_manager.dart';
import 'core/deck_service.dart';
import 'core/jarvis_controller.dart';
import 'core/native_media_bridge.dart';
import 'core/phone_mic_controller.dart';
import 'core/quick_access_prefs.dart';
import 'core/ui_style_prefs.dart';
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
import 'theme/coredeck_theme.dart';
import 'widgets/floating_quick_access.dart';
import 'widgets/glass_surface.dart';
import 'widgets/jarvis_overlay.dart';
import 'widgets/status_badge.dart';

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

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadTheme();
    _connectionManager.initialize();
    _quickAccessController.load();
    _jarvisController.load();
    AutoHideTabController.instance.load();
    UiStyleController.instance.load();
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
      if (event['type']?.toString() != 'hung_app_detected') return;
      final ctx = _navigatorKey.currentContext;
      if (ctx == null) return;
      final pid = event['pid'] is int ? event['pid'] as int : int.tryParse('${event['pid']}') ?? 0;
      final title = (event['title'] ?? event['processName'] ?? 'Aplikasi').toString();
      if (pid <= 0) return;
      showDialog<void>(
        context: ctx,
        builder: (dCtx) => AlertDialog(
          title: const Text('Aplikasi Tidak Merespons'),
          content: Text('"$title" terdeteksi hang di PC. Tutup paksa sekarang?'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dCtx).pop(),
              child: const Text('Abaikan'),
            ),
            FilledButton(
              onPressed: () async {
                Navigator.of(dCtx).pop();
                await DeckService(_connectionManager).killHungAppConfirmed(pid);
              },
              child: const Text('Tutup Paksa'),
            ),
          ],
        ),
      );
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
    setState(() => _tabIndex = idx);
    if (_pageController.hasClients) {
      _pageController.animateToPage(
        idx,
        duration: const Duration(milliseconds: 240),
        curve: const Cubic(0.23, 1.0, 0.32, 1.0),
      );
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
            UiStyleController.instance,
          ]),
          builder: (ctx, _) => SettingsScreen(
            connectionManager: _connectionManager,
            quickAccessController: _quickAccessController,
            jarvisController: _jarvisController,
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
        animation: Listenable.merge([_connectionManager, UiStyleController.instance]),
        builder: (context, _) {
          final isGlass = UiStyleController.instance.isGlass;

          return Stack(
            children: [
              if (isGlass)
                Positioned.fill(
                  child: CoreDeckAmbientBackdrop(preset: widget.themePreset),
                ),
              Scaffold(
                extendBody: true,
                backgroundColor:
                    isGlass ? Colors.transparent : theme.scaffoldBackgroundColor,
                appBar: AppBar(
                  backgroundColor: isGlass ? Colors.transparent : null,
                  flexibleSpace: isGlass
                      ? const CoreDeckFrostedAppBarBackground(blurSigma: 16.0)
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
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Floating frosted pill bottom navigation bar featuring:
/// - RepaintBoundary-wrapped Soft Fade Shade + BackdropFilter blur behind the pill so
///   scrolled content visibly dissolves smoothly into dark frosted glass.
/// - Draggable active indicator pill: touch & slide left/right across the 5 tabs with
///   live continuous tracking, boundary selection haptics, smooth icon highlight
///   interpolation, velocity-aware targeting, and spring-snapping release (Emil's curve),
///   while preserving instant 1-tap tab selection.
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

class _FloatingPillNavBarState extends State<_FloatingPillNavBar> {
  static const _snapCurve = Cubic(0.23, 1.0, 0.32, 1.0);
  static const _items = [
    (Icons.dashboard_outlined, Icons.dashboard_rounded, 'Deck'),
    (Icons.apps_outlined, Icons.apps_rounded, 'Apps'),
    (Icons.folder_outlined, Icons.folder_rounded, 'Files'),
    (Icons.monitor_heart_outlined, Icons.monitor_heart_rounded, 'Monitor'),
    (Icons.shield_outlined, Icons.shield_rounded, 'Guard'),
  ];

  bool _isDragging = false;
  double _dragAlignX = -1.0;
  int _hoverIndex = 0;

  double _alignForIndex(int index) {
    return -1.0 + (2.0 * index / (_items.length - 1));
  }

  int _indexForAlign(double alignX) {
    final norm = ((alignX + 1.0) * 0.5).clamp(0.0, 1.0);
    return (norm * (_items.length - 1)).round().clamp(0, _items.length - 1);
  }

  double _dxToAlignX(double localDx, double trackWidth) {
    if (trackWidth <= 1.0) return _alignForIndex(widget.selectedIndex);
    final pillW = trackWidth / _items.length;
    final travel = trackWidth - pillW;
    if (travel <= 1.0) return 0.0;
    final norm = ((localDx - pillW * 0.5) / travel).clamp(0.0, 1.0);
    return -1.0 + norm * 2.0;
  }

  int _dxToTabIndex(double localDx, double trackWidth) {
    if (trackWidth <= 1.0) return widget.selectedIndex;
    final raw = (localDx / (trackWidth / _items.length)).floor();
    return raw.clamp(0, _items.length - 1);
  }

  @override
  void initState() {
    super.initState();
    _hoverIndex = widget.selectedIndex;
    _dragAlignX = _alignForIndex(widget.selectedIndex);
  }

  @override
  void didUpdateWidget(covariant _FloatingPillNavBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_isDragging && oldWidget.selectedIndex != widget.selectedIndex) {
      _hoverIndex = widget.selectedIndex;
      _dragAlignX = _alignForIndex(widget.selectedIndex);
    }
  }

  void _handleTapUp(TapUpDetails details, double trackWidth) {
    final target = _dxToTabIndex(details.localPosition.dx, trackWidth);
    HapticFeedback.selectionClick();
    setState(() {
      _isDragging = false;
      _hoverIndex = target;
      _dragAlignX = _alignForIndex(target);
    });
    widget.onSelected(target);
  }

  void _handleDragStart(DragStartDetails details, double trackWidth) {
    final nextAlign = _dxToAlignX(details.localPosition.dx, trackWidth);
    final nextIndex = _indexForAlign(nextAlign);
    HapticFeedback.selectionClick();
    setState(() {
      _isDragging = true;
      _dragAlignX = nextAlign;
      _hoverIndex = nextIndex;
    });
  }

  void _handleDragUpdate(DragUpdateDetails details, double trackWidth) {
    final nextAlign = _dxToAlignX(details.localPosition.dx, trackWidth);
    final nextIndex = _indexForAlign(nextAlign);
    if (nextIndex != _hoverIndex) {
      HapticFeedback.selectionClick();
    }
    setState(() {
      _dragAlignX = nextAlign;
      _hoverIndex = nextIndex;
    });
  }

  void _handleDragEnd(DragEndDetails details) {
    final velocity = details.primaryVelocity ?? 0.0;
    int target = _hoverIndex;
    if (velocity > 420 && target < _items.length - 1) {
      target += 1;
    } else if (velocity < -420 && target > 0) {
      target -= 1;
    }
    if (target != _hoverIndex) {
      HapticFeedback.selectionClick();
    }
    setState(() {
      _isDragging = false;
      _hoverIndex = target;
      _dragAlignX = _alignForIndex(target);
    });
    widget.onSelected(target);
  }

  void _handleDragCancel() {
    final target = _hoverIndex;
    setState(() {
      _isDragging = false;
      _dragAlignX = _alignForIndex(target);
    });
    widget.onSelected(target);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final isGlass = UiStyleController.instance.isGlass;
    final accent = widget.accent;
    final muted = theme.colorScheme.secondary;
    final fadeBase = isDark ? const Color(0xFF05070C) : const Color(0xFFEDF2F8);

    final activeAlignX = _isDragging ? _dragAlignX : _alignForIndex(widget.selectedIndex);
    final activeHighlightIdx = _isDragging ? _hoverIndex : widget.selectedIndex;

    return RepaintBoundary(
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // Soft Fade Shade + BackdropFilter Blur curtain behind the floating pill
          Positioned.fill(
            child: IgnorePointer(
              child: isGlass
                  ? Stack(
                      fit: StackFit.expand,
                      children: [
                        // Tier 1: gentle onset blur feather so scrolled cards soften smoothly
                        Positioned(
                          left: 0,
                          right: 0,
                          top: 10,
                          bottom: 0,
                          child: ClipRect(
                            child: BackdropFilter(
                              filter: ImageFilter.blur(sigmaX: 4.5, sigmaY: 4.5),
                              child: const SizedBox.expand(),
                            ),
                          ),
                        ),
                        // Tier 2: deeper frosted backdrop behind the floating pill & safe area
                        Positioned(
                          left: 0,
                          right: 0,
                          top: 24,
                          bottom: 0,
                          child: ClipRect(
                            child: BackdropFilter(
                              filter: ImageFilter.blur(sigmaX: 12.0, sigmaY: 12.0),
                              child: const SizedBox.expand(),
                            ),
                          ),
                        ),
                        // Top-to-bottom soft fade shade so content melts seamlessly into dark frosted glass
                        DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [
                                fadeBase.withValues(alpha: 0.0),
                                fadeBase.withValues(alpha: isDark ? 0.30 : 0.22),
                                fadeBase.withValues(alpha: isDark ? 0.68 : 0.60),
                                fadeBase.withValues(alpha: isDark ? 0.90 : 0.86),
                              ],
                              stops: const [0.0, 0.30, 0.66, 1.0],
                            ),
                          ),
                        ),
                      ],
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
              padding: const EdgeInsets.fromLTRB(14, 16, 14, 12),
              child: GlassSurface(
                enableBlur: isGlass,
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
                        child: Stack(
                          children: [
                            // Continuous-drag / spring-snap active indicator pill
                            AnimatedAlign(
                              duration: _isDragging
                                  ? Duration.zero
                                  : const Duration(milliseconds: 240),
                              curve: _snapCurve,
                              alignment: Alignment(activeAlignX, 0),
                              child: AnimatedScale(
                                duration: const Duration(milliseconds: 160),
                                curve: _snapCurve,
                                scale: _isDragging ? 1.04 : 1.0,
                                child: Container(
                                  width: pillWidth,
                                  height: double.infinity,
                                  decoration: BoxDecoration(
                                    color: accent.withValues(
                                      alpha: isGlass
                                          ? (isDark
                                              ? (_isDragging ? 0.28 : 0.22)
                                              : (_isDragging ? 0.20 : 0.15))
                                          : (isDark ? 0.18 : 0.14),
                                    ),
                                    borderRadius: BorderRadius.circular(26),
                                    border: Border.all(
                                      color: accent.withValues(
                                        alpha: isGlass
                                            ? (isDark
                                                ? (_isDragging ? 0.62 : 0.44)
                                                : (_isDragging ? 0.45 : 0.30))
                                            : (isDark ? 0.36 : 0.26),
                                      ),
                                      width: _isDragging ? 1.15 : 0.9,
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
                                        final itemAlign = _alignForIndex(i);
                                        final step = 2.0 / (_items.length - 1);
                                        final proximity = (1.0 -
                                                ((activeAlignX - itemAlign).abs() / step))
                                            .clamp(0.0, 1.0);
                                        final isPrimary = activeHighlightIdx == i;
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
