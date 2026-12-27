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
import 'widgets/tactile_press.dart';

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
    // 1. If Nara floating overlay is active, close ONLY Nara overlay
    if (_jarvisController.isActive) {
      _jarvisController.cancel();
      return;
    }

    // 2. Double-tap Back on Home to exit cleanly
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
          final isDark = theme.brightness == Brightness.dark;
          final pageView = PageView(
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
          );

          return Stack(
            children: [
              if (isGlass)
                Positioned.fill(
                  child: CoreDeckAmbientBackdrop(preset: widget.themePreset),
                ),
              Scaffold(
                backgroundColor:
                    isGlass ? Colors.transparent : theme.scaffoldBackgroundColor,
                appBar: AppBar(
                  backgroundColor: isGlass ? Colors.transparent : null,
                  flexibleSpace: isGlass
                      ? ClipRect(
                          child: BackdropFilter(
                            filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: (isDark ? const Color(0xFF0A0F18) : Colors.white)
                                    .withValues(alpha: isDark ? 0.52 : 0.70),
                                border: Border(
                                  bottom: BorderSide(
                                    color: isDark
                                        ? Colors.white.withValues(alpha: 0.09)
                                        : Colors.white.withValues(alpha: 0.78),
                                    width: 0.8,
                                  ),
                                ),
                              ),
                            ),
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
                          letterSpacing: -0.3,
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
                body: isGlass ? BackdropGroup(child: pageView) : pageView,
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

class _FloatingPillNavBar extends StatelessWidget {
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final Color accent;

  const _FloatingPillNavBar({
    required this.selectedIndex,
    required this.onSelected,
    required this.accent,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final muted = theme.colorScheme.secondary;
    const items = [
      (Icons.dashboard_outlined, Icons.dashboard_rounded, 'Deck'),
      (Icons.apps_outlined, Icons.apps_rounded, 'Apps'),
      (Icons.folder_outlined, Icons.folder_rounded, 'Files'),
      (Icons.monitor_heart_outlined, Icons.monitor_heart_rounded, 'Monitor'),
      (Icons.shield_outlined, Icons.shield_rounded, 'Guard'),
    ];

    final isGlass = UiStyleController.instance.isGlass;
    final alignmentX = -1.0 + (2.0 * selectedIndex / (items.length - 1));

    return Container(
      color: isGlass ? Colors.transparent : theme.scaffoldBackgroundColor,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 14),
          child: GlassSurface(
            enableBlur: isGlass,
            blurSigma: 18.0,
            borderRadius: BorderRadius.circular(30),
            padding: const EdgeInsets.all(4),
            child: SizedBox(
              height: 50,
              child: LayoutBuilder(
              builder: (context, constraints) {
                final pillWidth = constraints.maxWidth / items.length;
                return Stack(
                  children: [
                    AnimatedAlign(
                      duration: const Duration(milliseconds: 220),
                      curve: const Cubic(0.23, 1.0, 0.32, 1.0),
                      alignment: Alignment(alignmentX, 0),
                      child: Container(
                        width: pillWidth,
                        height: double.infinity,
                        decoration: BoxDecoration(
                          color: accent.withValues(
                            alpha: isGlass
                                ? (isDark ? 0.22 : 0.15)
                                : (isDark ? 0.16 : 0.13),
                          ),
                          borderRadius: BorderRadius.circular(25),
                          border: Border.all(
                            color: accent.withValues(
                              alpha: isGlass
                                  ? (isDark ? 0.44 : 0.30)
                                  : (isDark ? 0.32 : 0.24),
                            ),
                            width: 0.9,
                          ),
                        ),
                      ),
                    ),
                    Row(
                      children: [
                        for (int i = 0; i < items.length; i++)
                          Expanded(
                            child: TactilePress(
                              pressedScale: 0.92,
                              haptic: TactileHaptic.selection,
                              onTap: () => onSelected(i),
                              child: Center(
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      selectedIndex == i ? items[i].$2 : items[i].$1,
                                      size: 20,
                                      color: selectedIndex == i ? accent : muted,
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      items[i].$3,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        fontWeight: selectedIndex == i
                                            ? FontWeight.w600
                                            : FontWeight.w500,
                                        color: selectedIndex == i ? accent : muted,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                );
              },
            ),
            ),
          ),
        ),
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
