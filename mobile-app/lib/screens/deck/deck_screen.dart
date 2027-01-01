import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/audio_routing_controller.dart';
import '../../core/connection_manager.dart';
import '../../core/deck_layout_prefs.dart';
import '../../core/deck_service.dart';
import '../../core/jarvis_controller.dart';
import '../../core/native_media_bridge.dart';
import '../../core/phone_mic_controller.dart';
import '../../core/quick_profiles.dart';
import '../../core/ui_style_prefs.dart';
import '../../models/deck_feature_models.dart';
import '../../widgets/glass_dialog.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/liquid_hold_button.dart';
import '../../widgets/tactile_press.dart';
import '../../widgets/undo_toast.dart';
import '../media/pc_camera_screen.dart';
import '../media/phone_webcam_screen.dart';
import '../media/second_screen_page.dart';
import 'audio_mixer_sheet.dart';
import 'touchpad_screen.dart';
import 'window_manager_sheet.dart';

class DeckScreen extends StatefulWidget {
  final ConnectionManager connectionManager;
  final AudioRoutingController? audioRoutingController;
  final PhoneMicController? phoneMicController;
  final JarvisController? jarvisController;
  final VoidCallback onScanQr;

  const DeckScreen({
    super.key,
    required this.connectionManager,
    this.audioRoutingController,
    this.phoneMicController,
    this.jarvisController,
    required this.onScanQr,
  });

  @override
  State<DeckScreen> createState() => _DeckScreenState();
}

class _DeckScreenState extends State<DeckScreen> {
  static const _prefHiddenSectionsKey = 'coredeck_deck_hidden_sections_v1';

  static const _secQuickProfiles = 'quick_profiles';
  static const _secGameStream = 'game_stream';
  static const _secShortcutPad = 'shortcut_pad';

  late final DeckService _deckService;
  DeckLayoutPrefs _layoutPrefs = DeckLayoutPrefs.defaults();
  List<DeckShortcut> _shortcuts = const [];
  Set<String> _hiddenSections = <String>{};
  PowerTimerStatus _powerStatus = const PowerTimerStatus(
    hasActiveTimer: false,
    remainingSeconds: 0,
  );
  bool _micMuted = false;
  bool _deckEditMode = false;
  bool _loadedForOnline = false;
  bool _isRefreshing = false;
  List<DeckQuickProfile> _profiles = QuickProfilesStore.defaults;
  String? _activeProfileId;
  String? _applyingProfileId;
  bool _launchingGameStream = false;
  bool _stoppingSunshine = false;
  bool _altTabHoldActive = false;
  double _altTabLastStepX = 0;
  DateTime _lastReorderSwapAt = DateTime.fromMillisecondsSinceEpoch(0);
  static const double _altTabStepThresholdPx = 36.0;

  static const List<({String key, String label, IconData icon})> _profileIconChoices = [
    (key: 'work', label: 'Work', icon: Icons.work_outline_rounded),
    (key: 'gaming', label: 'Gaming', icon: Icons.sports_esports_rounded),
    (key: 'watch', label: 'Watch', icon: Icons.movie_outlined),
    (key: 'music', label: 'Music', icon: Icons.headphones_rounded),
    (key: 'meeting', label: 'Meeting', icon: Icons.videocam_outlined),
    (key: 'focus', label: 'Focus', icon: Icons.center_focus_strong_rounded),
    (key: 'code', label: 'Coding', icon: Icons.code_rounded),
    (key: 'bolt', label: 'Quick', icon: Icons.bolt_rounded),
  ];

  static const List<({String key, IconData icon})> _shortcutIconChoices = [
    (key: 'bolt', icon: Icons.bolt_rounded),
    (key: 'screenshot', icon: Icons.screenshot_monitor_rounded),
    (key: 'play_arrow', icon: Icons.play_arrow_rounded),
    (key: 'volume_up', icon: Icons.volume_up_rounded),
    (key: 'desktop_windows', icon: Icons.desktop_windows_rounded),
    (key: 'swap_horiz', icon: Icons.swap_horiz_rounded),
    (key: 'folder', icon: Icons.folder_open_rounded),
    (key: 'memory', icon: Icons.memory_rounded),
    (key: 'link', icon: Icons.open_in_new_rounded),
  ];

  @override
  void initState() {
    super.initState();
    _deckService = DeckService(widget.connectionManager);
    widget.connectionManager.addListener(_onConnectionChanged);
    _loadDeckLayoutPrefs();
    if (widget.connectionManager.status.isOnline) {
      _refreshDeckData();
    }
  }

  Future<void> _loadDeckLayoutPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final results = await Future.wait([
      QuickProfilesStore.loadProfiles(),
      QuickProfilesStore.isQuickProfilesVisible(),
      DeckLayoutPrefs.load(),
    ]);
    final hidden = (prefs.getStringList(_prefHiddenSectionsKey) ?? const []).toSet();
    final legacyProfilesVisible = results[1] as bool;
    if (!legacyProfilesVisible && prefs.getStringList(_prefHiddenSectionsKey) == null) {
      hidden.add(_secQuickProfiles);
    }
    final loadedLayout = results[2] as DeckLayoutPrefs;
    if (mounted) {
      setState(() {
        _profiles = results[0] as List<DeckQuickProfile>;
        _hiddenSections = hidden;
        _layoutPrefs = loadedLayout;
        if (_shortcuts.isNotEmpty) {
          _shortcuts = _applySavedShortcutOrder(_shortcuts, loadedLayout.shortcutOrder);
        }
      });
    }
  }

  void _reorderBentoLive(String draggedId, String targetId) {
    if (draggedId == targetId) return;
    final now = DateTime.now();
    if (now.difference(_lastReorderSwapAt).inMilliseconds < 150) return;
    final current = List<String>.of(_layoutPrefs.bentoOrder);
    final fromIdx = current.indexOf(draggedId);
    final toIdx = current.indexOf(targetId);
    if (fromIdx < 0 || toIdx < 0 || fromIdx == toIdx) return;
    _lastReorderSwapAt = now;
    HapticFeedback.selectionClick();
    final item = current.removeAt(fromIdx);
    current.insert(toIdx, item);
    setState(() {
      _layoutPrefs = _layoutPrefs.copyWith(bentoOrder: current);
    });
  }

  Future<void> _persistLayoutPrefs() async {
    await _layoutPrefs.save();
  }

  Future<void> _cycleBentoTileSize(String tileId) async {
    HapticFeedback.selectionClick();
    final nextSizes = Map<String, DeckTileSize>.of(_layoutPrefs.bentoSizes);
    nextSizes[tileId] = _layoutPrefs.bentoSizeFor(tileId).next;
    final updated = _layoutPrefs.copyWith(bentoSizes: nextSizes);
    setState(() => _layoutPrefs = updated);
    await updated.save();
  }

  Future<void> _cycleShortcutTileSize(String shortcutId) async {
    HapticFeedback.selectionClick();
    final nextSizes = Map<String, DeckTileSize>.of(_layoutPrefs.shortcutSizes);
    nextSizes[shortcutId] = _layoutPrefs.shortcutSizeFor(shortcutId).next;
    final updated = _layoutPrefs.copyWith(shortcutSizes: nextSizes);
    setState(() => _layoutPrefs = updated);
    await updated.save();
  }

  Future<void> _resetDeckTileLayout() async {
    HapticFeedback.mediumImpact();
    final reset = await DeckLayoutPrefs.resetBentoAndShortcutSizes(
      keepShortcutOrder: _layoutPrefs.shortcutOrder,
    );
    if (!mounted) return;
    setState(() => _layoutPrefs = reset);
    _showSnack('Tile layout and sizes reset to defaults.');
  }

  bool _isSectionHidden(String key) => _hiddenSections.contains(key);

  Future<void> _toggleSectionHidden(String key) async {
    HapticFeedback.selectionClick();
    final next = Set<String>.from(_hiddenSections);
    if (next.contains(key)) {
      next.remove(key);
    } else {
      next.add(key);
    }
    setState(() => _hiddenSections = next);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_prefHiddenSectionsKey, next.toList());
    if (key == _secQuickProfiles) {
      await QuickProfilesStore.setQuickProfilesVisible(!next.contains(_secQuickProfiles));
    }
  }

  void _toggleDeckEditMode() {
    HapticFeedback.selectionClick();
    if (!_deckEditMode) {
      _endNativeAltTab();
    }
    setState(() => _deckEditMode = !_deckEditMode);
  }

  List<DeckShortcut> _applySavedShortcutOrder(
    List<DeckShortcut> incoming,
    List<String> orderIds,
  ) {
    if (orderIds.isEmpty || incoming.length <= 1) return List<DeckShortcut>.of(incoming);
    final rank = <String, int>{
      for (int i = 0; i < orderIds.length; i++) orderIds[i]: i,
    };
    final sorted = List<DeckShortcut>.of(incoming);
    sorted.sort((a, b) {
      final ra = rank[a.id] ?? 100000;
      final rb = rank[b.id] ?? 100000;
      return ra.compareTo(rb);
    });
    return sorted;
  }

  void _reorderShortcutLive(String draggedId, String targetId) {
    if (draggedId == targetId) return;
    final now = DateTime.now();
    if (now.difference(_lastReorderSwapAt).inMilliseconds < 150) return;
    final fromIdx = _shortcuts.indexWhere((s) => s.id == draggedId);
    final toIdx = _shortcuts.indexWhere((s) => s.id == targetId);
    if (fromIdx < 0 || toIdx < 0 || fromIdx == toIdx) return;
    _lastReorderSwapAt = now;
    HapticFeedback.selectionClick();
    final updated = List<DeckShortcut>.of(_shortcuts);
    final item = updated.removeAt(fromIdx);
    updated.insert(toIdx, item);
    setState(() {
      _shortcuts = updated;
      _layoutPrefs = _layoutPrefs.copyWith(
        shortcutOrder: updated.map((s) => s.id).toList(),
      );
    });
  }

  Future<void> _persistShortcutOrder() async {
    final ids = _shortcuts.map((s) => s.id).toList();
    _layoutPrefs = _layoutPrefs.copyWith(shortcutOrder: ids);
    await _layoutPrefs.save();
  }

  IconData _resolveProfileIcon(String key) => switch (key) {
        'work' => Icons.work_outline_rounded,
        'gaming' => Icons.sports_esports_rounded,
        'watch' => Icons.movie_outlined,
        'music' => Icons.headphones_rounded,
        'meeting' => Icons.videocam_outlined,
        'focus' => Icons.center_focus_strong_rounded,
        'code' => Icons.code_rounded,
        'bolt' => Icons.bolt_rounded,
        _ => Icons.tune_rounded,
      };

  void _openPcCamera() {
    HapticFeedback.lightImpact();
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PcCameraScreen(
          connectionManager: widget.connectionManager,
          phoneMicController: widget.phoneMicController,
        ),
      ),
    );
  }

  Future<void> _openPowerActionsSheet() async {
    final online = widget.connectionManager.status.isOnline;
    await showGlassBottomSheet<void>(
      context: context,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        final errorColor = theme.colorScheme.error;
        return SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  'Kontrol Power PC',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    _PowerTile(
                      icon: Icons.lock_outline_rounded,
                      label: 'Lock',
                      enabled: online,
                      onTap: () {
                        Navigator.of(ctx).pop();
                        _handlePowerAction('lock');
                      },
                    ),
                    const SizedBox(width: 6),
                    _PowerTile(
                      icon: Icons.bedtime_outlined,
                      label: 'Sleep',
                      enabled: online,
                      onTap: () {
                        Navigator.of(ctx).pop();
                        _handlePowerAction('sleep', confirm: true);
                      },
                    ),
                    const SizedBox(width: 6),
                    _PowerTile(
                      icon: Icons.power_settings_new_rounded,
                      label: 'Off',
                      danger: true,
                      featuredCenter: true,
                      enabled: online,
                      onTap: () {
                        Navigator.of(ctx).pop();
                        _handlePowerAction('shutdown', confirm: true);
                      },
                    ),
                    const SizedBox(width: 6),
                    _PowerTile(
                      icon: Icons.restart_alt_rounded,
                      label: 'Restart',
                      enabled: online,
                      onTap: () {
                        Navigator.of(ctx).pop();
                        _handlePowerAction('restart', confirm: true);
                      },
                    ),
                    const SizedBox(width: 6),
                    _PowerTile(
                      icon: Icons.timer_outlined,
                      label: 'Timer',
                      enabled: online,
                      onTap: () {
                        Navigator.of(ctx).pop();
                        _openShutdownTimerDialog();
                      },
                    ),
                  ],
                ),
                if (_powerStatus.hasActiveTimer) ...[
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: errorColor,
                      ),
                      onPressed: online
                          ? () {
                              Navigator.of(ctx).pop();
                              _handlePowerAction('cancel');
                            }
                          : null,
                      icon: const Icon(Icons.cancel_outlined, size: 17),
                      label: const Text('Cancel Active Timer'),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _openPhoneMicSheet() async {
    final mic = widget.phoneMicController;
    if (mic == null) return;
    final online = widget.connectionManager.status.isOnline;
    await showGlassBottomSheet<void>(
      context: context,
      builder: (ctx) => AnimatedBuilder(
        animation: mic,
        builder: (ctx, _) {
          final theme = Theme.of(ctx);
          final accent = theme.colorScheme.primary;
          final muted = theme.colorScheme.secondary;
          final active = mic.isActive;
          return SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        active ? Icons.mic_rounded : Icons.mic_none_rounded,
                        size: 20,
                        color: accent,
                      ),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: Text(
                          'Phone-as-Mic',
                          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                        ),
                      ),
                      IconButton(
                        onPressed: () => Navigator.of(ctx).pop(),
                        icon: const Icon(Icons.close_rounded, size: 20),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  if (online && !mic.vbCableDetected) ...[
                    Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(bottom: 10),
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                      decoration: BoxDecoration(
                        color: const Color(0xFFD9A773).withValues(alpha: 0.13),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: const Color(0xFFD9A773).withValues(alpha: 0.42),
                        ),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Padding(
                            padding: EdgeInsets.only(top: 1),
                            child: Icon(
                              Icons.warning_amber_rounded,
                              size: 16,
                              color: Color(0xFFD9A773),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              mic.statusMessage ??
                                  'VB-Cable not installed. Install VB-Audio Virtual Cable to use Phone Mic as a Windows microphone.',
                              style: const TextStyle(
                                fontSize: 11.5,
                                height: 1.38,
                                color: Color(0xFFFDE68A),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text(
                      'Enable Phone-as-Mic',
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text(
                      active
                          ? 'Active on ${mic.deviceName}'
                          : 'Stream phone microphone as PC input',
                      style: TextStyle(fontSize: 12, color: active ? accent : muted),
                    ),
                    value: active,
                    onChanged: (!online || mic.isConnecting)
                        ? null
                        : (_) async {
                            HapticFeedback.mediumImpact();
                            await mic.toggle();
                            if (mic.error != null) _showSnack(mic.error!);
                          },
                  ),
                  if (active) ...[
                    const SizedBox(height: 6),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(999),
                      child: LinearProgressIndicator(
                        value: mic.level.clamp(0.05, 1.0),
                        minHeight: 6,
                        backgroundColor: theme.dividerColor,
                        valueColor: AlwaysStoppedAnimation<Color>(accent),
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                  Divider(height: 16, color: theme.dividerColor),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text(
                      'Loopback to PC Speakers',
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text(
                      mic.loopbackEnabled
                          ? 'On: mic audio monitored through PC speakers.'
                          : 'Off: clean mic input without PC speaker echo.',
                      style: TextStyle(fontSize: 12, color: muted),
                    ),
                    value: mic.loopbackEnabled,
                    onChanged: !online
                        ? null
                        : (enabled) async {
                            HapticFeedback.selectionClick();
                            await mic.setLoopback(enabled);
                          },
                  ),
                  if (mic.loopbackEnabled) ...[
                    const SizedBox(height: 8),
                    Container(
                      key: const ValueKey('phone_mic_loopback_warning'),
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        color: const Color.fromRGBO(18, 22, 32, 0.55),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: const Color(0xFFD9A773).withValues(alpha: 0.32),
                        ),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Padding(
                            padding: EdgeInsets.only(top: 1),
                            child: Icon(
                              Icons.info_outline_rounded,
                              size: 14,
                              color: Color(0xFFD9A773),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              PhoneMicController.loopbackFeedbackWarning,
                              style: TextStyle(
                                fontSize: 11.5,
                                height: 1.35,
                                color: theme.colorScheme.onSurface.withValues(alpha: 0.78),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  void _openSecondScreen() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => SecondScreenPage(
          connectionManager: widget.connectionManager,
          audioRoutingController: widget.audioRoutingController,
          jarvisController: widget.jarvisController,
          phoneMicController: widget.phoneMicController,
        ),
      ),
    );
  }

  Future<void> _applyQuickProfile(DeckQuickProfile profile) async {
    if (_applyingProfileId != null) return;
    HapticFeedback.mediumImpact();
    setState(() => _applyingProfileId = profile.id);

    final summaryParts = <String>[];
    try {
      try {
        final audio = await _deckService.getAudioSnapshot();
        final target = profile.resolveAudioOutput(audio.outputDevices);
        if (target != null && !target.isDefault) {
          await _deckService.switchAudioOutput(target.id);
          summaryParts.add(target.name.split('(').first.trim());
        } else if (target != null) {
          summaryParts.add(target.name.split('(').first.trim());
        }
      } catch (_) {}

      try {
        final muted = await _deckService.toggleMicMute(mute: profile.muteMic, toggle: false);
        if (mounted) setState(() => _micMuted = muted);
        summaryParts.add(muted ? 'Mic Mute' : 'Mic On');
      } catch (_) {}

      if (profile.masterVolume != null) {
        try {
          await _deckService.setMasterAudio(volumePercent: profile.masterVolume, mute: false);
          summaryParts.add('Vol ${profile.masterVolume}%');
        } catch (_) {}
      }

      final keys = profile.parseHotkeyTokens();
      if (keys.isNotEmpty) {
        _deckService.sendKeyboardCombo(keys);
        summaryParts.add(profile.hotkeyPayload!);
      }

      if (!mounted) return;
      setState(() {
        _activeProfileId = profile.id;
        _applyingProfileId = null;
      });
      final detail = summaryParts.isEmpty ? 'Applied' : summaryParts.join(', ');
      _showSnack('${profile.name} active ($detail)');
    } catch (e) {
      if (!mounted) return;
      setState(() => _applyingProfileId = null);
      _showSnack('Failed to apply ${profile.name}: $e');
    }
  }

  Future<void> _launchGameStream() async {
    if (_launchingGameStream) return;
    HapticFeedback.mediumImpact();
    setState(() => _launchingGameStream = true);

    try {
      String pcMsg = 'Opening Moonlight...';
      if (widget.connectionManager.status.isOnline) {
        try {
          final res = await _deckService.ensureSunshineRunning();
          pcMsg = res.message;
        } catch (e) {
          pcMsg = 'Skipped PC Sunshine check ($e)';
        }
      }

      final launched = await NativeMediaBridge.launchAndroidApp('com.limelight');
      if (!mounted) return;
      setState(() {
        _launchingGameStream = false;
        _activeProfileId = 'gaming';
      });

      if (launched) {
        _showSnack('$pcMsg, Moonlight opened');
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('$pcMsg. Moonlight (com.limelight) is not installed on this phone.'),
            duration: const Duration(seconds: 4),
            action: SnackBarAction(
              label: 'Play Store',
              onPressed: () {
                NativeMediaBridge.openExternalUrl(
                  'https://play.google.com/store/apps/details?id=com.limelight',
                );
              },
            ),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _launchingGameStream = false);
      _showSnack('Failed to start Game Stream: $e');
    }
  }

  Future<void> _stopSunshine() async {
    if (_stoppingSunshine) return;
    HapticFeedback.mediumImpact();
    setState(() => _stoppingSunshine = true);
    try {
      final res = await _deckService.stopSunshine();
      if (!mounted) return;
      setState(() => _stoppingSunshine = false);
      _showSnack(res.message);
    } catch (e) {
      if (!mounted) return;
      setState(() => _stoppingSunshine = false);
      _showSnack('Failed to stop Sunshine: $e');
    }
  }

  Future<void> _openManageQuickProfilesSheet() async {
    await showGlassBottomSheet<void>(
      context: context,
      heightFactor: 0.78,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final theme = Theme.of(ctx);
          final accent = theme.colorScheme.primary;
          final muted = theme.colorScheme.secondary;
          final errorColor = theme.colorScheme.error;

          return Column(
            children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
                    child: Row(
                      children: [
                        Icon(Icons.tune_rounded, size: 19, color: accent),
                        const SizedBox(width: 8),
                        const Expanded(
                          child: Text(
                            'Manage Quick Profiles',
                            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                          ),
                        ),
                        TextButton.icon(
                          onPressed: () async {
                            final defaults = await QuickProfilesStore.resetToDefaults();
                            if (!mounted) return;
                            setState(() => _profiles = defaults);
                            setSheetState(() {});
                            _showSnack('Quick Profiles reset to defaults.');
                          },
                          icon: const Icon(Icons.restart_alt_rounded, size: 17),
                          label: const Text('Reset', style: TextStyle(fontSize: 12)),
                        ),
                        IconButton(
                          onPressed: () => Navigator.of(ctx).pop(),
                          icon: const Icon(Icons.close_rounded, size: 20),
                        ),
                      ],
                    ),
                  ),
                  SwitchListTile(
                    dense: true,
                    title: const Text(
                      'Show Quick Profiles on Deck',
                      style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                    ),
                    value: !_isSectionHidden(_secQuickProfiles),
                    onChanged: (_) async {
                      HapticFeedback.selectionClick();
                      await _toggleSectionHidden(_secQuickProfiles);
                      setSheetState(() {});
                    },
                  ),
                  Divider(height: 1, color: theme.dividerColor),
                  Expanded(
                    child: ListView.separated(
                      padding: const EdgeInsets.all(14),
                      itemCount: _profiles.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 8),
                      itemBuilder: (_, idx) {
                        final p = _profiles[idx];
                        return Card(
                          child: ListTile(
                            dense: true,
                            leading: Container(
                              width: 34,
                              height: 34,
                              decoration: BoxDecoration(
                                color: accent.withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(9),
                              ),
                              child: Icon(_resolveProfileIcon(p.iconKey), size: 18, color: accent),
                            ),
                            title: Text(
                              p.name,
                              style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                            ),
                            subtitle: Text(
                              p.audioDeviceName != null
                                  ? p.audioDeviceName!.split('(').first.trim()
                                  : (p.subtitle.isNotEmpty
                                      ? p.subtitle
                                      : p.autoSummarySubtitle()),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11.5, color: muted),
                            ),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton(
                                  tooltip: 'Edit Profile',
                                  visualDensity: VisualDensity.compact,
                                  icon: Icon(Icons.edit_outlined, size: 18, color: accent),
                                  onPressed: () async {
                                    await _editQuickProfile(p);
                                    if (ctx.mounted) setSheetState(() {});
                                  },
                                ),
                                if (_profiles.length > 1)
                                  IconButton(
                                    tooltip: 'Delete Profile',
                                    visualDensity: VisualDensity.compact,
                                    icon: Icon(
                                      Icons.delete_outline_rounded,
                                      size: 18,
                                      color: errorColor,
                                    ),
                                    onPressed: () async {
                                      final next =
                                          _profiles.where((item) => item.id != p.id).toList();
                                      setState(() => _profiles = next);
                                      setSheetState(() {});
                                      await QuickProfilesStore.saveProfiles(next);
                                      _showSnack('Deleted ${p.name}.');
                                    },
                                  ),
                              ],
                            ),
                            onTap: () async {
                              await _editQuickProfile(p);
                              if (ctx.mounted) setSheetState(() {});
                            },
                          ),
                        );
                      },
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                    child: SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed: () async {
                          await _editQuickProfile(null);
                          if (ctx.mounted) setSheetState(() {});
                        },
                        icon: const Icon(Icons.add_rounded, size: 18),
                        label: const Text('Add New Profile'),
                      ),
                    ),
                  ),
                ],
          );
        },
      ),
    );
  }

  Future<void> _editQuickProfile(DeckQuickProfile? existing) async {
    final isNew = existing == null;
    final baseProfile = existing ??
        DeckQuickProfile(
          id: 'custom_${DateTime.now().millisecondsSinceEpoch}',
          name: '',
          subtitle: '',
          iconKey: 'bolt',
          audioKeywords: const ['headset'],
          muteMic: false,
          masterVolume: 70,
          hotkeyPayload: null,
        );

    List<AudioOutputDevice> outputs = const [];
    if (widget.connectionManager.status.isOnline) {
      try {
        final snap = await _deckService.getAudioSnapshot();
        outputs = snap.outputDevices;
      } catch (_) {}
    }
    if (!mounted) return;

    final nameCtrl = TextEditingController(text: baseProfile.name);
    final keywordCtrl = TextEditingController(text: baseProfile.audioKeywords.join(', '));
    String selectedIconKey = baseProfile.iconKey;
    String? selectedDevId = baseProfile.audioDeviceId;
    String? selectedDevName = baseProfile.audioDeviceName;
    bool muteMic = baseProfile.muteMic;
    bool useVolume = baseProfile.masterVolume != null;
    double volume = (baseProfile.masterVolume ?? 70).toDouble();
    List<String> hotkeyTokens = List<String>.of(baseProfile.parseHotkeyTokens());
    bool showHotkeyPicker = hotkeyTokens.isNotEmpty;

    final saved = await showGlassBottomSheet<DeckQuickProfile>(
      context: context,
      heightFactor: 0.88,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final theme = Theme.of(ctx);
          final accent = theme.colorScheme.primary;
          final muted = theme.colorScheme.secondary;
          return Padding(
            padding: EdgeInsets.fromLTRB(
              16,
              10,
              16,
              MediaQuery.of(ctx).viewInsets.bottom + 18,
            ),
            child: Column(
              children: [
                    Row(
                      children: [
                        Icon(_resolveProfileIcon(selectedIconKey), color: accent, size: 20),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            isNew ? 'Add Quick Profile' : 'Edit ${baseProfile.name}',
                            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                          ),
                        ),
                        IconButton(
                          onPressed: () => Navigator.of(ctx).pop(),
                          icon: const Icon(Icons.close_rounded, size: 20),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Expanded(
                      child: SingleChildScrollView(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            TextField(
                              controller: nameCtrl,
                              decoration: const InputDecoration(
                                labelText: 'Profile Name (e.g. Meeting, Study, Music)',
                                isDense: true,
                              ),
                            ),
                            const SizedBox(height: 12),
                            Text(
                              'Choose icon',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: muted,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                for (final choice in _profileIconChoices)
                                  InkWell(
                                    borderRadius: BorderRadius.circular(10),
                                    onTap: () =>
                                        setSheetState(() => selectedIconKey = choice.key),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 7,
                                      ),
                                      decoration: BoxDecoration(
                                        color: selectedIconKey == choice.key
                                            ? accent.withValues(alpha: 0.16)
                                            : theme.colorScheme.surface,
                                        borderRadius: BorderRadius.circular(10),
                                        border: Border.all(
                                          color: selectedIconKey == choice.key
                                              ? accent
                                              : theme.dividerColor,
                                          width: selectedIconKey == choice.key ? 1.3 : 1,
                                        ),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            choice.icon,
                                            size: 16,
                                            color:
                                                selectedIconKey == choice.key ? accent : muted,
                                          ),
                                          const SizedBox(width: 5),
                                          Text(
                                            choice.label,
                                            style: TextStyle(
                                              fontSize: 11.5,
                                              fontWeight: selectedIconKey == choice.key
                                                  ? FontWeight.w600
                                                  : FontWeight.w500,
                                              color:
                                                  selectedIconKey == choice.key ? accent : null,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            if (outputs.isNotEmpty) ...[
                              Text(
                                'Audio Output PC',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: muted,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(height: 6),
                              TactilePress(
                                onTap: () async {
                                  final picked = await showGlassOptionsSheet<String>(
                                    context: ctx,
                                    title: 'Select PC Audio Output',
                                    options: [
                                      GlassOptionItem<String>(
                                        value: '',
                                        label: 'Auto (match keywords below)',
                                        selected: selectedDevId == null,
                                      ),
                                      for (final o in outputs)
                                        GlassOptionItem<String>(
                                          value: o.id,
                                          label: o.name,
                                          selected: o.id == selectedDevId,
                                        ),
                                    ],
                                  );
                                  if (picked == null) return;
                                  setSheetState(() {
                                    if (picked.isEmpty) {
                                      selectedDevId = null;
                                      selectedDevName = null;
                                    } else {
                                      selectedDevId = picked;
                                      selectedDevName =
                                          outputs.firstWhere((o) => o.id == picked).name;
                                    }
                                  });
                                },
                                pressedScale: 0.98,
                                child: Container(
                                  width: double.infinity,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 11,
                                  ),
                                  decoration: BoxDecoration(
                                    color: GlassDialogTokens.fieldFill,
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(color: GlassDialogTokens.hairline),
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          selectedDevName ?? 'Auto (match keywords below)',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(fontSize: 13),
                                        ),
                                      ),
                                      Icon(
                                        Icons.keyboard_arrow_down_rounded,
                                        size: 19,
                                        color: muted,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              const SizedBox(height: 10),
                            ],
                            TextField(
                              controller: keywordCtrl,
                              decoration: const InputDecoration(
                                labelText: 'Audio Output Keywords (comma-separated)',
                                hintText: 'e.g. headset, speaker, bluetooth',
                                isDense: true,
                              ),
                            ),
                            const SizedBox(height: 6),
                            SwitchListTile(
                              contentPadding: EdgeInsets.zero,
                              title: const Text(
                                'Mute Microphone',
                                style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                              ),
                              subtitle: Text(
                                muteMic
                                    ? 'Mic will be muted when profile is active'
                                    : 'Mic will be unmuted when profile is active',
                                style: TextStyle(fontSize: 11.5, color: muted),
                              ),
                              value: muteMic,
                              onChanged: (v) {
                                HapticFeedback.selectionClick();
                                setSheetState(() => muteMic = v);
                              },
                            ),
                            SwitchListTile(
                              contentPadding: EdgeInsets.zero,
                              title: Text(
                                useVolume
                                    ? 'Set Master Volume (${volume.round()}%)'
                                    : 'Keep Master Volume unchanged',
                                style: const TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              value: useVolume,
                              onChanged: (v) {
                                HapticFeedback.selectionClick();
                                setSheetState(() => useVolume = v);
                              },
                            ),
                            if (useVolume)
                              Slider(
                                value: volume,
                                min: 5,
                                max: 100,
                                divisions: 19,
                                label: '${volume.round()}%',
                                onChangeStart: (_) => HapticFeedback.selectionClick(),
                                onChanged: (v) {
                                  if (v.round() != volume.round()) {
                                    HapticFeedback.selectionClick();
                                  }
                                  setSheetState(() => volume = v);
                                },
                              ),
                            SwitchListTile(
                              contentPadding: EdgeInsets.zero,
                              title: const Text(
                                'Run Hotkey Automatically (Optional)',
                                style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                              ),
                              subtitle: Text(
                                hotkeyTokens.isEmpty
                                    ? 'No automatic hotkey'
                                    : hotkeyTokens.join(' + '),
                                style: TextStyle(fontSize: 11.5, color: muted),
                              ),
                              value: showHotkeyPicker,
                              onChanged: (v) {
                                HapticFeedback.selectionClick();
                                setSheetState(() {
                                  showHotkeyPicker = v;
                                  if (!v) hotkeyTokens = [];
                                });
                              },
                            ),
                            if (showHotkeyPicker) ...[
                              const SizedBox(height: 6),
                              _VisualHotkeyBuilder(
                                tokens: hotkeyTokens,
                                onChanged: (next) => setSheetState(() => hotkeyTokens = next),
                              ),
                            ],
                            const SizedBox(height: 16),
                          ],
                        ),
                      ),
                    ),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed: () {
                          final cleanName = nameCtrl.text.trim();
                          if (cleanName.isEmpty) {
                            _showSnack('Profile name is required.');
                            return;
                          }
                          final parsedKeywords = keywordCtrl.text
                              .split(',')
                              .map((s) => s.trim().toLowerCase())
                              .where((s) => s.isNotEmpty)
                              .toList();
                          final hk = hotkeyTokens.isEmpty ? null : hotkeyTokens.join('+');
                          final draft = baseProfile.copyWith(
                            name: cleanName,
                            iconKey: selectedIconKey,
                            audioKeywords: parsedKeywords,
                            audioDeviceId: selectedDevId,
                            audioDeviceName: selectedDevName,
                            clearAudioDevice: selectedDevId == null,
                            muteMic: muteMic,
                            masterVolume: useVolume ? volume.round() : null,
                            clearMasterVolume: !useVolume,
                            hotkeyPayload: hk,
                            clearHotkey: hk == null,
                          );
                          final updated = draft.copyWith(
                            subtitle: draft.autoSummarySubtitle(),
                          );
                          Navigator.of(ctx).pop(updated);
                        },
                        icon: const Icon(Icons.save_rounded, size: 18),
                        label: Text(isNew ? 'Add Profile' : 'Save Profile'),
                      ),
                    ),
                  ],
            ),
          );
        },
      ),
    );
    nameCtrl.dispose();
    keywordCtrl.dispose();

    if (saved != null) {
      final List<DeckQuickProfile> updatedList;
      if (isNew) {
        updatedList = [..._profiles, saved];
      } else {
        updatedList = _profiles.map((p) => p.id == saved.id ? saved : p).toList();
      }
      setState(() => _profiles = updatedList);
      await QuickProfilesStore.saveProfiles(updatedList);
      _showSnack(isNew ? 'Added ${saved.name}.' : 'Updated ${saved.name}.');
    }
  }

  @override
  void dispose() {
    _endNativeAltTab();
    widget.connectionManager.removeListener(_onConnectionChanged);
    super.dispose();
  }

  void _startNativeAltTab(double globalX) {
    if (_altTabHoldActive) return;
    HapticFeedback.mediumImpact();
    setState(() {
      _altTabHoldActive = true;
      _altTabLastStepX = globalX;
    });
    _deckService.sendKeyboardKeyState('ALT', down: true);
    _deckService.sendKeyboardCombo(const ['TAB']);
  }

  void _updateNativeAltTab(double globalX) {
    if (!_altTabHoldActive) return;
    double delta = globalX - _altTabLastStepX;
    while (delta >= _altTabStepThresholdPx) {
      HapticFeedback.selectionClick();
      _deckService.sendKeyboardCombo(const ['TAB']);
      _altTabLastStepX += _altTabStepThresholdPx;
      delta = globalX - _altTabLastStepX;
    }
    while (delta <= -_altTabStepThresholdPx) {
      HapticFeedback.selectionClick();
      _deckService.sendKeyboardCombo(const ['SHIFT', 'TAB']);
      _altTabLastStepX -= _altTabStepThresholdPx;
      delta = globalX - _altTabLastStepX;
    }
  }

  void _endNativeAltTab() {
    if (!_altTabHoldActive) return;
    _deckService.sendKeyboardKeyState('ALT', down: false);
    if (mounted) {
      setState(() => _altTabHoldActive = false);
    } else {
      _altTabHoldActive = false;
    }
  }

  void _onConnectionChanged() {
    final online = widget.connectionManager.status.isOnline;
    if (online && !_loadedForOnline) {
      _refreshDeckData();
    } else if (!online) {
      _loadedForOnline = false;
    }
  }

  Future<void> _refreshDeckData() async {
    _loadedForOnline = true;
    if (mounted) setState(() => _isRefreshing = true);
    try {
      final results = await Future.wait([
        _deckService.listShortcuts(),
        _deckService.getPowerStatus(),
      ]);
      if (!mounted) return;
      final fetched = results[0] as List<DeckShortcut>;
      setState(() {
        _shortcuts = _applySavedShortcutOrder(fetched, _layoutPrefs.shortcutOrder);
        _powerStatus = results[1] as PowerTimerStatus;
        _isRefreshing = false;
      });
    } catch (_) {
      if (mounted) setState(() => _isRefreshing = false);
    }
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(milliseconds: 1600)),
    );
  }

  Future<void> _handlePowerAction(
    String action, {
    bool confirm = false,
    int delaySeconds = 0,
  }) async {
    if (confirm) {
      final label = switch (action) {
        'sleep' => 'Sleep PC',
        'restart' => 'Restart PC',
        'shutdown' => delaySeconds > 0
            ? 'Shutdown in ${delaySeconds ~/ 60} min'
            : 'Shutdown PC',
        _ => action,
      };
      final ok = await showGlassConfirmDialog(
        context: context,
        title: 'Confirm $label',
        message: 'Run $label on your PC now?',
        icon: Icons.power_settings_new_rounded,
        cancelLabel: 'Cancel',
        confirmLabel: 'Continue',
        danger: action == 'shutdown' || action == 'restart',
      );
      if (ok != true) return;
    }

    try {
      HapticFeedback.mediumImpact();
      final (msg, status) =
          await _deckService.sendPowerAction(action, delaySeconds: delaySeconds);
      if (!mounted) return;
      setState(() => _powerStatus = status);
      _showSnack(msg);
    } catch (e) {
      _showSnack('Failed: $e');
    }
  }

  Future<void> _openShutdownTimerDialog() async {
    final chosenMinutes = await showGlassBottomSheet<int>(
      context: context,
      builder: (ctx) {
        return SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Shutdown Timer',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final mins in const [5, 15, 30, 60, 120])
                      FilledButton.tonal(
                        onPressed: () => Navigator.of(ctx).pop(mins),
                        child: Text('$mins min'),
                      ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );

    if (chosenMinutes != null) {
      await _handlePowerAction(
        'shutdown',
        confirm: true,
        delaySeconds: chosenMinutes * 60,
      );
    }
  }

  Future<void> _toggleMicQuick() async {
    try {
      HapticFeedback.selectionClick();
      final muted = await _deckService.toggleMicMute(toggle: true);
      if (!mounted) return;
      setState(() => _micMuted = muted);
      _showSnack(muted ? 'Microphone muted' : 'Microphone active');
    } catch (e) {
      _showSnack('Failed to toggle mic: $e');
    }
  }

  bool _isSnipToolShortcut(DeckShortcut shortcut) {
    if (shortcut.actionType != 'hotkey') return false;
    final tokens = shortcut.payload
        .split('+')
        .map((e) => e.trim().toUpperCase())
        .where((e) => e.isNotEmpty)
        .toSet();
    return tokens.length == 3 &&
        tokens.contains('WIN') &&
        tokens.contains('SHIFT') &&
        tokens.contains('S');
  }

  Future<void> _runShortcut(DeckShortcut shortcut) async {
    try {
      HapticFeedback.selectionClick();
      if (_isSnipToolShortcut(shortcut)) {
        _deckService.sendKeyboardCombo(const ['WIN', 'SHIFT', 'S']);
        return;
      }
      await _deckService.runShortcut(shortcut.id);
    } catch (e) {
      _showSnack('Failed to run ${shortcut.label}: $e');
    }
  }

  static const List<({String label, String icon, String payload, String hint})>
      _shortcutPresets = [
    (label: 'Copy', icon: 'content_copy', payload: 'CTRL+C', hint: 'Ctrl+C'),
    (label: 'Paste', icon: 'content_paste', payload: 'CTRL+V', hint: 'Ctrl+V'),
    (label: 'Undo', icon: 'undo', payload: 'CTRL+Z', hint: 'Ctrl+Z'),
    (label: 'Redo', icon: 'redo', payload: 'CTRL+Y', hint: 'Ctrl+Y'),
    (label: 'Alt+Tab', icon: 'swap_horiz', payload: 'ALT+TAB', hint: 'Alt+Tab'),
    (label: 'Desktop', icon: 'desktop_windows', payload: 'WIN+D', hint: 'Win+D'),
    (label: 'Snip Tool', icon: 'screenshot', payload: 'WIN+SHIFT+S', hint: 'Win+Shift+S'),
    (label: 'Task Mgr', icon: 'memory', payload: 'CTRL+SHIFT+ESC', hint: 'Ctrl+Shift+Esc'),
    (label: 'Explorer', icon: 'folder', payload: 'WIN+E', hint: 'Win+E'),
    (label: 'Vol Up', icon: 'volume_up', payload: 'VOLUME_UP', hint: 'Volume +'),
    (label: 'Vol Down', icon: 'volume_down', payload: 'VOLUME_DOWN', hint: 'Volume -'),
    (label: 'Vol Mute', icon: 'volume_off', payload: 'VOLUME_MUTE', hint: 'Mute'),
    (label: 'Play/Pause', icon: 'play_arrow', payload: 'MEDIA_PLAY_PAUSE', hint: 'Media'),
    (label: 'Next Track', icon: 'skip_next', payload: 'MEDIA_NEXT', hint: 'Media'),
    (label: 'Prev Track', icon: 'skip_previous', payload: 'MEDIA_PREV', hint: 'Media'),
    (label: 'Enter', icon: 'keyboard_return', payload: 'ENTER', hint: 'Key'),
    (label: 'Esc', icon: 'cancel', payload: 'ESC', hint: 'Key'),
    (label: 'Space', icon: 'space_bar', payload: 'SPACE', hint: 'Key'),
  ];

  Future<void> _openAddShortcutDialog() async {
    final labelCtrl = TextEditingController();
    final urlCtrl = TextEditingController();
    String tabMode = 'preset';
    String actionType = 'hotkey';
    String selectedIcon = 'bolt';
    List<String> comboTokens = [];
    bool saving = false;

    final created = await showGlassBottomSheet<bool>(
      context: context,
      heightFactor: 0.86,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final theme = Theme.of(ctx);
          final accent = theme.colorScheme.primary;
          final muted = theme.colorScheme.secondary;
          return Padding(
            padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
            child: Column(
              children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
                      child: Row(
                        children: [
                          const Expanded(
                            child: Text(
                              'Add Shortcut',
                              style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.w600),
                            ),
                          ),
                          IconButton(
                            onPressed: () => Navigator.of(ctx).pop(false),
                            icon: const Icon(Icons.close_rounded, size: 20),
                          ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                      child: SizedBox(
                        width: double.infinity,
                        child: SegmentedButton<String>(
                          segments: const [
                            ButtonSegment(
                              value: 'preset',
                              icon: Icon(Icons.grid_view_rounded, size: 16),
                              label: Text('Preset (1-Tap)'),
                            ),
                            ButtonSegment(
                              value: 'custom',
                              icon: Icon(Icons.keyboard_alt_outlined, size: 16),
                              label: Text('Visual Builder'),
                            ),
                          ],
                          selected: {tabMode},
                          onSelectionChanged: (s) {
                            HapticFeedback.selectionClick();
                            setSheetState(() => tabMode = s.first);
                          },
                        ),
                      ),
                    ),
                    Divider(height: 1, color: theme.dividerColor),
                    Expanded(
                      child: tabMode == 'preset'
                          ? GridView.builder(
                              padding: const EdgeInsets.all(14),
                              itemCount: _shortcutPresets.length,
                              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: 3,
                                mainAxisSpacing: 8,
                                crossAxisSpacing: 8,
                                childAspectRatio: 1.15,
                              ),
                              itemBuilder: (_, idx) {
                                final p = _shortcutPresets[idx];
                                return InkWell(
                                  borderRadius: BorderRadius.circular(12),
                                  onTap: saving
                                      ? null
                                      : () async {
                                          setSheetState(() => saving = true);
                                          try {
                                            HapticFeedback.selectionClick();
                                            await _deckService.createShortcut(
                                              label: p.label,
                                              icon: p.icon,
                                              actionType: 'hotkey',
                                              payload: p.payload,
                                            );
                                            if (ctx.mounted) Navigator.of(ctx).pop(true);
                                          } catch (e) {
                                            setSheetState(() => saving = false);
                                            _showSnack('Failed to add preset: $e');
                                          }
                                        },
                                  child: Card(
                                    child: Padding(
                                      padding: const EdgeInsets.all(8),
                                      child: Column(
                                        mainAxisAlignment: MainAxisAlignment.center,
                                        children: [
                                          Icon(
                                            _resolveShortcutIcon(p.icon),
                                            color: accent,
                                            size: 21,
                                          ),
                                          const SizedBox(height: 5),
                                          Text(
                                            p.label,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 11.5,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                          Text(
                                            p.hint,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(fontSize: 10, color: muted),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                );
                              },
                            )
                          : ListView(
                              padding: const EdgeInsets.all(16),
                              children: [
                                TextField(
                                  controller: labelCtrl,
                                  decoration: const InputDecoration(
                                    labelText: 'Button Label (e.g. Mute Meet)',
                                    isDense: true,
                                  ),
                                ),
                                const SizedBox(height: 12),
                                SizedBox(
                                  width: double.infinity,
                                  child: SegmentedButton<String>(
                                    segments: const [
                                      ButtonSegment(
                                        value: 'hotkey',
                                        icon: Icon(Icons.keyboard_rounded, size: 16),
                                        label: Text('Key Combo'),
                                      ),
                                      ButtonSegment(
                                        value: 'url',
                                        icon: Icon(Icons.link_rounded, size: 16),
                                        label: Text('Open URL'),
                                      ),
                                    ],
                                    selected: {actionType},
                                    onSelectionChanged: (s) {
                                      HapticFeedback.selectionClick();
                                      setSheetState(() => actionType = s.first);
                                    },
                                  ),
                                ),
                                const SizedBox(height: 12),
                                if (actionType == 'hotkey') ...[
                                  _VisualHotkeyBuilder(
                                    tokens: comboTokens,
                                    onChanged: (next) =>
                                        setSheetState(() => comboTokens = next),
                                  ),
                                  const SizedBox(height: 14),
                                  Text(
                                    'Button icon',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: muted,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 8,
                                    children: [
                                      for (final ic in _shortcutIconChoices)
                                        InkWell(
                                          borderRadius: BorderRadius.circular(10),
                                          onTap: () =>
                                              setSheetState(() => selectedIcon = ic.key),
                                          child: Container(
                                            width: 38,
                                            height: 38,
                                            decoration: BoxDecoration(
                                              color: selectedIcon == ic.key
                                                  ? accent.withValues(alpha: 0.16)
                                                  : theme.colorScheme.surface,
                                              borderRadius: BorderRadius.circular(10),
                                              border: Border.all(
                                                color: selectedIcon == ic.key
                                                    ? accent
                                                    : theme.dividerColor,
                                                width: selectedIcon == ic.key ? 1.4 : 1,
                                              ),
                                            ),
                                            child: Icon(
                                              ic.icon,
                                              size: 19,
                                              color: selectedIcon == ic.key ? accent : muted,
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ] else
                                  TextField(
                                    controller: urlCtrl,
                                    decoration: const InputDecoration(
                                      labelText: 'URL (https://...)',
                                      isDense: true,
                                    ),
                                  ),
                                const SizedBox(height: 18),
                                FilledButton.icon(
                                  onPressed: saving
                                      ? null
                                      : () async {
                                          final payload = actionType == 'hotkey'
                                              ? comboTokens.join('+')
                                              : urlCtrl.text.trim();
                                          final label = labelCtrl.text.trim().isNotEmpty
                                              ? labelCtrl.text.trim()
                                              : (actionType == 'hotkey'
                                                  ? comboTokens
                                                      .map(_VisualHotkeyBuilder.displayLabel)
                                                      .join('+')
                                                  : 'Link');

                                          if (payload.isEmpty) {
                                            _showSnack(
                                              actionType == 'hotkey'
                                                  ? 'Select at least 1 key first.'
                                                  : 'Enter a URL first.',
                                            );
                                            return;
                                          }

                                          setSheetState(() => saving = true);
                                          try {
                                            await _deckService.createShortcut(
                                              label: label,
                                              icon: actionType == 'url' ? 'link' : selectedIcon,
                                              actionType: actionType,
                                              payload: payload,
                                            );
                                            if (ctx.mounted) Navigator.of(ctx).pop(true);
                                          } catch (e) {
                                            setSheetState(() => saving = false);
                                            _showSnack('Invalid format: $e');
                                          }
                                        },
                                  icon: saving
                                      ? SizedBox(
                                          width: 15,
                                          height: 15,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                            color: theme.colorScheme.onPrimary,
                                          ),
                                        )
                                      : const Icon(Icons.save_rounded, size: 18),
                                  label: const Text('Save Shortcut'),
                                ),
                              ],
                            ),
                    ),
                  ],
            ),
          );
        },
      ),
    );

    labelCtrl.dispose();
    urlCtrl.dispose();
    if (created == true) {
      await _refreshDeckData();
    }
  }

  bool _isAltTabShortcut(DeckShortcut sc) {
    final up = sc.payload.toUpperCase();
    return up.contains('ALT') && up.contains('TAB');
  }

  Future<void> _confirmDeleteShortcut(DeckShortcut shortcut) async {
    final ok = await showGlassConfirmDialog(
      context: context,
      title: 'Delete "${shortcut.label}"?',
      message: 'This shortcut will be removed from Deck.',
      icon: Icons.delete_outline_rounded,
      cancelLabel: 'Cancel',
      confirmLabel: 'Delete',
      danger: true,
    );
    if (ok == true) {
      final backup = shortcut;
      await _deckService.deleteShortcut(shortcut.id);
      await _refreshDeckData();
      if (!mounted) return;
      showUndoBar(
        context,
        message: 'Deleted shortcut "${backup.label}"',
        onUndo: () async {
          try {
            await _deckService.createShortcut(
              label: backup.label,
              icon: backup.icon,
              actionType: backup.actionType,
              payload: backup.payload,
            );
            await _refreshDeckData();
          } catch (_) {}
        },
      );
    }
  }

  IconData _resolveShortcutIcon(String name) {
    return switch (name) {
      'play_arrow' => Icons.play_arrow_rounded,
      'skip_previous' => Icons.skip_previous_rounded,
      'skip_next' => Icons.skip_next_rounded,
      'desktop_windows' => Icons.desktop_windows_rounded,
      'screenshot' => Icons.screenshot_monitor_rounded,
      'memory' => Icons.memory_rounded,
      'link' => Icons.open_in_new_rounded,
      'content_copy' => Icons.content_copy_rounded,
      'content_paste' => Icons.content_paste_rounded,
      'undo' => Icons.undo_rounded,
      'redo' => Icons.redo_rounded,
      'swap_horiz' => Icons.swap_horiz_rounded,
      'folder' => Icons.folder_open_rounded,
      'volume_up' => Icons.volume_up_rounded,
      'volume_down' => Icons.volume_down_rounded,
      'volume_off' => Icons.volume_off_rounded,
      'keyboard_return' => Icons.keyboard_return_rounded,
      'cancel' => Icons.cancel_outlined,
      'space_bar' => Icons.space_bar_rounded,
      _ => Icons.bolt_rounded,
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final accent = theme.colorScheme.primary;
    final muted = theme.colorScheme.secondary;
    final errorColor = theme.colorScheme.error;
    final status = widget.connectionManager.status;
    final creds = widget.connectionManager.credentials;
    final online = status.isOnline;
    final topPad = MediaQuery.paddingOf(context).top;
    final bottomPad = math.max(114.0, MediaQuery.paddingOf(context).bottom + 28.0);

    if (!widget.connectionManager.isPaired) {
      return ListView(
        padding: EdgeInsets.fromLTRB(16, topPad + 16, 16, bottomPad),
        children: [
          GlassSurface(
            enableBlur: false,
            borderRadius: BorderRadius.circular(24),
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: isDark ? 0.16 : 0.12),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: accent.withValues(alpha: 0.30),
                      width: 0.9,
                    ),
                  ),
                  child: Icon(Icons.qr_code_scanner_rounded, color: accent, size: 24),
                ),
                const SizedBox(height: 16),
                const Text(
                  'Connect to Windows PC',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.25,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  'Scan the one-time QR code from Qove Agent in your PC System Tray for secure pairing.',
                  style: TextStyle(fontSize: 13, color: muted, height: 1.45),
                ),
                const SizedBox(height: 18),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: widget.onScanQr,
                    icon: const Icon(Icons.qr_code_2_rounded, size: 18),
                    label: const Text('Scan QR Pairing'),
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    }

    final hostName = status.hostName ?? creds?.hostName ?? 'Windows PC';

    return RefreshIndicator(
      edgeOffset: topPad,
      onRefresh: () async {
        await widget.connectionManager.reconnect();
        if (widget.connectionManager.status.isOnline) {
          await _refreshDeckData();
        }
      },
      child: ShaderMask(
        key: const ValueKey('deck_screen_top_feathered_mask'),
        blendMode: BlendMode.dstIn,
        shaderCallback: (Rect bounds) {
          final h = bounds.height <= 0 ? 1.0 : bounds.height;
          if (topPad <= 24.0) {
            return const LinearGradient(
              colors: [Colors.white, Colors.white],
            ).createShader(bounds);
          }
          final fadeStart = ((topPad - 18.0).clamp(0.0, h) / h).clamp(0.0, 0.30);
          final fadeEnd = ((topPad + 16.0).clamp(1.0, h) / h).clamp(fadeStart + 0.02, 0.38);
          return LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: const [
              Colors.transparent,
              Color(0x99FFFFFF),
              Colors.white,
              Colors.white,
            ],
            stops: [
              0.0,
              fadeStart + (fadeEnd - fadeStart) * 0.45,
              fadeEnd,
              1.0,
            ],
          ).createShader(bounds);
        },
        child: ListView(
        padding: EdgeInsets.fromLTRB(16, topPad + 12, 16, bottomPad),
        children: [
          // =================================================================
          // Minimal Floating PC Status Header (leaves wallpaper open around it)
          // =================================================================
          Row(
            children: [
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: GlassSurface(
                    enableBlur: false,
                    borderRadius: BorderRadius.circular(100),
                    padding: const EdgeInsets.fromLTRB(12, 8, 14, 8),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: online ? accent : muted.withValues(alpha: 0.65),
                          ),
                        ),
                        const SizedBox(width: 9),
                        Flexible(
                          child: Text(
                            hostName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.2,
                            ),
                          ),
                        ),
                        if (!online) ...[
                          const SizedBox(width: 6),
                          Text(
                            'Offline',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: muted,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              TactilePress(
                onTap: _toggleDeckEditMode,
                pressedScale: 0.94,
                child: GlassSurface(
                  enableBlur: false,
                  showShadow: false,
                  borderRadius: BorderRadius.circular(100),
                  highlightColor: _deckEditMode ? accent : null,
                  tintColor: _deckEditMode
                      ? accent
                      : null,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _deckEditMode ? Icons.check_rounded : Icons.edit_outlined,
                        size: 14,
                        color: _deckEditMode
                            ? theme.colorScheme.onPrimary
                            : theme.colorScheme.onSurface,
                      ),
                      const SizedBox(width: 5),
                      Text(
                        _deckEditMode ? 'Done' : 'Edit',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: _deckEditMode
                              ? theme.colorScheme.onPrimary
                              : theme.colorScheme.onSurface,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 8),
              TactilePress(
                enabled: !(widget.connectionManager.isConnecting || _isRefreshing),
                onTap: () async {
                  await widget.connectionManager.reconnect();
                  if (widget.connectionManager.status.isOnline) {
                    await _refreshDeckData();
                  }
                },
                pressedScale: 0.92,
                child: GlassSurface(
                  enableBlur: false,
                  showShadow: false,
                  borderRadius: BorderRadius.circular(100),
                  padding: const EdgeInsets.all(8),
                  child: SizedBox(
                    width: 18,
                    height: 18,
                    child: Center(
                      child: _isRefreshing
                          ? SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: accent,
                              ),
                            )
                          : Icon(
                              Icons.refresh_rounded,
                              size: 18,
                              color: theme.colorScheme.onSurface,
                            ),
                    ),
                  ),
                ),
              ),
            ],
          ),

          // Edit Mode Banner
          AnimatedSize(
            duration: const Duration(milliseconds: 200),
            curve: const Cubic(0.23, 1.0, 0.32, 1.0),
            child: _deckEditMode
                ? Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: GlassSurface(
                      enableBlur: false,
                      showShadow: false,
                      borderRadius: BorderRadius.circular(16),
                      highlightColor: accent,
                      tintColor: accent.withValues(alpha: isDark ? 0.14 : 0.10),
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                      child: Row(
                        children: [
                          Icon(Icons.drag_indicator_rounded, size: 16, color: accent),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Drag tiles to reorder. Tap S/M/L to resize.',
                              style: TextStyle(
                                fontSize: 12,
                                color: theme.colorScheme.onSurface,
                                height: 1.35,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          TextButton(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                              minimumSize: Size.zero,
                            ),
                            onPressed: _resetDeckTileLayout,
                            child: const Text('Reset', style: TextStyle(fontSize: 11.5)),
                          ),
                        ],
                      ),
                    ),
                  )
                : const SizedBox.shrink(),
          ),

          // Active Power Timer Pill
          if (_powerStatus.hasActiveTimer) ...[
            const SizedBox(height: 12),
            GlassSurface(
              enableBlur: false,
              borderRadius: BorderRadius.circular(18),
              highlightColor: const Color(0xFFD9A773),
              child: ListTile(
                dense: true,
                leading: const Icon(Icons.timer_rounded, color: Color(0xFFD9A773)),
                title: Text(
                  'Active ${_powerStatus.action ?? "shutdown"} timer',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  '~${(_powerStatus.remainingSeconds / 60).ceil()} min remaining',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: muted,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                trailing: TextButton(
                  onPressed: online ? () => _handlePowerAction('cancel') : null,
                  child: const Text('Cancel'),
                ),
              ),
            ),
          ],

          // =================================================================
          // CUSTOMIZABLE BENTO GRID (ALL 9 TILES: Order + S/M/L Size)
          // Power capsule strictly CENTERED; PC Camera + Phone Mic Loopback included!
          // =================================================================
          const SizedBox(height: 14),
          _CustomizableBentoGrid(
            tileIds: _layoutPrefs.bentoOrder
                .where((id) => id != DeckBentoIds.phoneMic || widget.phoneMicController != null)
                .toList(),
            sizeFor: _layoutPrefs.bentoSizeFor,
            editMode: _deckEditMode,
            online: online,
            accent: accent,
            muted: muted,
            errorColor: errorColor,
            micMuted: _micMuted,
            audioRoutingController: widget.audioRoutingController,
            phoneMicController: widget.phoneMicController,
            onOpenMonitor: _openSecondScreen,
            onOpenAudio: () => showAudioMixerSheet(
              context,
              _deckService,
              audioRoutingController: widget.audioRoutingController,
            ),
            onOpenTouchpad: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => TouchpadScreen(deckService: _deckService),
              ),
            ),
            onToggleMic: _toggleMicQuick,
            onPowerAction: (action, {bool confirm = false}) =>
                _handlePowerAction(action, confirm: confirm),
            onOpenShutdownTimer: _openShutdownTimerDialog,
            onOpenPowerSheet: _openPowerActionsSheet,
            onOpenWindows: () => showWindowManagerSheet(context, _deckService),
            onOpenPcCamera: _openPcCamera,
            onOpenPhoneWebcam: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => PhoneWebcamScreen(
                  connectionManager: widget.connectionManager,
                ),
              ),
            ),
            onOpenPhoneMicSheet: _openPhoneMicSheet,
            onShowSnack: _showSnack,
            onCycleSize: _cycleBentoTileSize,
            onReorderLive: _reorderBentoLive,
            onReorderDone: _persistLayoutPrefs,
          ),

          // =================================================================
          // CENTERPIECE: Shortcut Pad (custom position & S/M/L size!)
          // Hold-only LiquidHoldButton strictly on Alt+Tab; TactilePress elsewhere!
          // =================================================================
          if (_deckEditMode || !_isSectionHidden(_secShortcutPad)) ...[
            const SizedBox(height: 24),
            _DeckSectionHeader(
              title: 'Shortcut Pad',
              editMode: _deckEditMode,
              hidden: _isSectionHidden(_secShortcutPad),
              onToggleVisibility: () => _toggleSectionHidden(_secShortcutPad),
              showTrailingInEdit: true,
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (!_deckEditMode)
                    TactilePress(
                      enabled: online,
                      onTap: _openAddShortcutDialog,
                      pressedScale: 0.94,
                      child: GlassSurface(
                        enableBlur: false,
                        showShadow: false,
                        borderRadius: BorderRadius.circular(100),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.add_rounded,
                              size: 15,
                              color: online ? accent : muted,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              'Add',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: online ? accent : muted,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
            if (!_isSectionHidden(_secShortcutPad)) ...[
              const SizedBox(height: 12),
              if (_shortcuts.isEmpty)
                GlassSurface(
                  enableBlur: false,
                  borderRadius: BorderRadius.circular(20),
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    online
                        ? 'No shortcuts yet. Tap Add to create a quick button.'
                        : 'Connect to PC to load Shortcut Pad.',
                    style: TextStyle(fontSize: 12.5, color: muted),
                  ),
                )
              else
                _ReorderableShortcutGrid(
                  shortcuts: _shortcuts,
                  sizeFor: _layoutPrefs.shortcutSizeFor,
                  editMode: _deckEditMode,
                  online: online,
                  accent: accent,
                  muted: muted,
                  errorColor: errorColor,
                  altTabHoldActive: _altTabHoldActive,
                  isAltTab: _isAltTabShortcut,
                  resolveIcon: _resolveShortcutIcon,
                  onRunShortcut: _runShortcut,
                  onDeleteShortcut: _confirmDeleteShortcut,
                  onCycleSize: _cycleShortcutTileSize,
                  onStartAltTab: _startNativeAltTab,
                  onUpdateAltTab: _updateNativeAltTab,
                  onEndAltTab: _endNativeAltTab,
                  onReorderLive: _reorderShortcutLive,
                  onReorderDone: _persistShortcutOrder,
                ),
            ],
          ],

          // =================================================================
          // Quick Profiles Horizontal Pills
          // =================================================================
          if (_deckEditMode || !_isSectionHidden(_secQuickProfiles)) ...[
            const SizedBox(height: 24),
            _DeckSectionHeader(
              title: 'Quick Profiles',
              editMode: _deckEditMode,
              hidden: _isSectionHidden(_secQuickProfiles),
              onToggleVisibility: () => _toggleSectionHidden(_secQuickProfiles),
              trailing: !_deckEditMode
                  ? IconButton(
                      tooltip: 'Manage Quick Profiles',
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                      onPressed: _openManageQuickProfilesSheet,
                      icon: Icon(Icons.tune_rounded, size: 17, color: muted),
                    )
                  : null,
            ),
            if (!_isSectionHidden(_secQuickProfiles)) ...[
              const SizedBox(height: 10),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                clipBehavior: Clip.none,
                child: Row(
                  children: [
                    for (int idx = 0; idx < _profiles.length; idx++) ...[
                      if (idx > 0) const SizedBox(width: 10),
                      _QuickProfilePill(
                        profile: _profiles[idx],
                        icon: _resolveProfileIcon(_profiles[idx].iconKey),
                        accent: accent,
                        enabled: online,
                        isActive: _activeProfileId == _profiles[idx].id,
                        isLoading: _applyingProfileId == _profiles[idx].id,
                        onTap: () => _applyQuickProfile(_profiles[idx]),
                        onLongPress: () => _editQuickProfile(_profiles[idx]),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ],

          // =================================================================
          // Game Stream Bento Strip
          // =================================================================
          if (_deckEditMode || !_isSectionHidden(_secGameStream)) ...[
            if (_deckEditMode) ...[
              const SizedBox(height: 20),
              _DeckSectionHeader(
                title: 'Game Stream',
                editMode: _deckEditMode,
                hidden: _isSectionHidden(_secGameStream),
                onToggleVisibility: () => _toggleSectionHidden(_secGameStream),
              ),
            ],
            if (!_isSectionHidden(_secGameStream)) ...[
              const SizedBox(height: 16),
              GlassSurface(
                enableBlur: false,
                borderRadius: BorderRadius.circular(20),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                child: Row(
                  children: [
                    Expanded(
                      child: TactilePress(
                        enabled: !_launchingGameStream,
                        onTap: _launchGameStream,
                        pressedScale: 0.975,
                        child: Row(
                          children: [
                            SizedBox(
                              width: 24,
                              height: 24,
                              child: Center(
                                child: _launchingGameStream
                                    ? SizedBox(
                                        width: 17,
                                        height: 17,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                          color: accent,
                                        ),
                                      )
                                    : Icon(
                                        Icons.videogame_asset_rounded,
                                        size: 20,
                                        color: accent,
                                      ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text(
                                    'Game Stream',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  Text(
                                    'Sunshine & Moonlight',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 11.5, color: muted),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    TactilePress(
                      enabled: !_launchingGameStream,
                      onTap: _launchGameStream,
                      pressedScale: 0.94,
                      haptic: TactileHaptic.light,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
                        decoration: BoxDecoration(
                          color: accent.withValues(alpha: isDark ? 0.18 : 0.14),
                          borderRadius: BorderRadius.circular(11),
                          border: Border.all(
                            color: accent.withValues(alpha: 0.34),
                            width: 0.85,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.play_arrow_rounded, size: 15, color: accent),
                            const SizedBox(width: 3),
                            Text(
                              'Start',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: accent,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    TactilePress(
                      enabled: online && !_stoppingSunshine,
                      onTap: _stopSunshine,
                      pressedScale: 0.94,
                      haptic: TactileHaptic.light,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                        decoration: BoxDecoration(
                          color: errorColor.withValues(alpha: online ? 0.14 : 0.05),
                          borderRadius: BorderRadius.circular(11),
                          border: Border.all(
                            color: errorColor.withValues(alpha: online ? 0.30 : 0.10),
                            width: 0.85,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (_stoppingSunshine)
                              SizedBox(
                                width: 12,
                                height: 12,
                                child: CircularProgressIndicator(
                                  strokeWidth: 1.8,
                                  color: errorColor,
                                ),
                              )
                            else
                              Icon(
                                Icons.stop_rounded,
                                size: 14,
                                color: online ? errorColor : muted.withValues(alpha: 0.5),
                              ),
                            const SizedBox(width: 3),
                            Text(
                              'Stop',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: online ? errorColor : muted.withValues(alpha: 0.5),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ],
      ),
      ),
    );
  }
}

class _VisualHotkeyBuilder extends StatefulWidget {
  final List<String> tokens;
  final ValueChanged<List<String>> onChanged;

  const _VisualHotkeyBuilder({
    required this.tokens,
    required this.onChanged,
  });

  static const List<({String token, String label})> modifiers = [
    (token: 'CTRL', label: 'Ctrl'),
    (token: 'SHIFT', label: 'Shift'),
    (token: 'ALT', label: 'Alt'),
    (token: 'WIN', label: 'Win'),
  ];

  static const Set<String> _modifierSet = {'CTRL', 'SHIFT', 'ALT', 'WIN'};

  static final List<({String token, String label})> _letterKeys = [
    for (int c = 65; c <= 90; c++)
      (token: String.fromCharCode(c), label: String.fromCharCode(c)),
  ];

  static final List<({String token, String label})> _numberKeys = [
    for (int i = 0; i <= 9; i++) (token: '$i', label: '$i'),
  ];

  static final List<({String token, String label})> _functionKeys = [
    for (int i = 1; i <= 12; i++) (token: 'F$i', label: 'F$i'),
  ];

  static const List<({String token, String label})> _navMediaKeys = [
    (token: 'ENTER', label: 'Enter'),
    (token: 'ESC', label: 'Esc'),
    (token: 'TAB', label: 'Tab'),
    (token: 'SPACE', label: 'Space'),
    (token: 'BACKSPACE', label: 'Backspace'),
    (token: 'DELETE', label: 'Delete'),
    (token: 'PRINTSCREEN', label: 'PrtSc'),
    (token: 'UP', label: 'Up'),
    (token: 'DOWN', label: 'Down'),
    (token: 'LEFT', label: 'Left'),
    (token: 'RIGHT', label: 'Right'),
    (token: 'MEDIA_PLAY_PAUSE', label: 'Play/Pause'),
    (token: 'MEDIA_NEXT', label: 'Next'),
    (token: 'MEDIA_PREV', label: 'Prev'),
    (token: 'VOLUME_UP', label: 'Vol+'),
    (token: 'VOLUME_DOWN', label: 'Vol-'),
    (token: 'VOLUME_MUTE', label: 'Mute'),
  ];

  static String displayLabel(String token) {
    final up = token.toUpperCase();
    for (final m in modifiers) {
      if (m.token == up) return m.label;
    }
    for (final k in _navMediaKeys) {
      if (k.token == up) return k.label;
    }
    return up;
  }

  @override
  State<_VisualHotkeyBuilder> createState() => _VisualHotkeyBuilderState();
}

class _VisualHotkeyBuilderState extends State<_VisualHotkeyBuilder> {
  int _categoryIdx = 0;

  static const _categories = ['Huruf', 'Angka', 'Fungsi', 'Navigasi & Media'];

  List<({String token, String label})> get _activeKeys => switch (_categoryIdx) {
        0 => _VisualHotkeyBuilder._letterKeys,
        1 => _VisualHotkeyBuilder._numberKeys,
        2 => _VisualHotkeyBuilder._functionKeys,
        _ => _VisualHotkeyBuilder._navMediaKeys,
      };

  void _toggleModifier(String token) {
    HapticFeedback.selectionClick();
    final next = List<String>.of(widget.tokens);
    if (next.contains(token)) {
      next.remove(token);
    } else {
      final nonMods = next.where((t) => !_VisualHotkeyBuilder._modifierSet.contains(t)).toList();
      final mods = <String>[
        for (final m in _VisualHotkeyBuilder.modifiers)
          if (next.contains(m.token) || m.token == token) m.token,
      ];
      next
        ..clear()
        ..addAll(mods)
        ..addAll(nonMods);
    }
    widget.onChanged(next);
  }

  void _tapKey(String token) {
    HapticFeedback.selectionClick();
    final next = List<String>.of(widget.tokens);
    if (next.contains(token)) {
      next.remove(token);
    } else {
      next.add(token);
    }
    widget.onChanged(next);
  }

  void _backspace() {
    if (widget.tokens.isEmpty) return;
    HapticFeedback.selectionClick();
    final next = List<String>.of(widget.tokens)..removeLast();
    widget.onChanged(next);
  }

  void _clearAll() {
    if (widget.tokens.isEmpty) return;
    HapticFeedback.selectionClick();
    widget.onChanged(const []);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final muted = theme.colorScheme.secondary;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
          decoration: BoxDecoration(
            color: theme.colorScheme.surface,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: widget.tokens.isNotEmpty
                  ? accent.withValues(alpha: 0.5)
                  : theme.dividerColor,
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: widget.tokens.isEmpty
                    ? Text(
                        'Tap modifiers & keys below to build a combo',
                        style: TextStyle(fontSize: 12, color: muted),
                      )
                    : Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          for (int i = 0; i < widget.tokens.length; i++) ...[
                            if (i > 0)
                              Text(
                                '+',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: muted,
                                ),
                              ),
                            InkWell(
                              borderRadius: BorderRadius.circular(8),
                              onTap: () => _tapKey(widget.tokens[i]),
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                                decoration: BoxDecoration(
                                  color: accent.withValues(alpha: 0.16),
                                  borderRadius: BorderRadius.circular(8),
                                  border: Border.all(color: accent.withValues(alpha: 0.45)),
                                ),
                                child: Text(
                                  _VisualHotkeyBuilder.displayLabel(widget.tokens[i]),
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: accent,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
              ),
              IconButton(
                tooltip: 'Remove last key',
                visualDensity: VisualDensity.compact,
                onPressed: widget.tokens.isEmpty ? null : _backspace,
                icon: const Icon(Icons.backspace_outlined, size: 18),
              ),
              IconButton(
                tooltip: 'Clear all',
                visualDensity: VisualDensity.compact,
                onPressed: widget.tokens.isEmpty ? null : _clearAll,
                icon: const Icon(Icons.clear_all_rounded, size: 19),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Text(
          'Modifier',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: muted,
          ),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            for (int i = 0; i < _VisualHotkeyBuilder.modifiers.length; i++) ...[
              if (i > 0) const SizedBox(width: 6),
              Expanded(
                child: Builder(
                  builder: (_) {
                    final mod = _VisualHotkeyBuilder.modifiers[i];
                    final active = widget.tokens.contains(mod.token);
                    return InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: () {
                        HapticFeedback.selectionClick();
                        _toggleModifier(mod.token);
                      },
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 140),
                        padding: const EdgeInsets.symmetric(vertical: 9),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: active
                              ? accent.withValues(alpha: 0.18)
                              : theme.colorScheme.surface,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: active ? accent : theme.dividerColor,
                            width: active ? 1.4 : 1,
                          ),
                        ),
                        child: Text(
                          mod.label,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: active ? accent : null,
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 12),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (int i = 0; i < _categories.length; i++) ...[
                if (i > 0) const SizedBox(width: 6),
                ChoiceChip(
                  label: Text(_categories[i]),
                  selected: _categoryIdx == i,
                  onSelected: (_) {
                    HapticFeedback.selectionClick();
                    setState(() => _categoryIdx = i);
                  },
                  showCheckmark: false,
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final key in _activeKeys)
              Builder(
                builder: (_) {
                  final active = widget.tokens.contains(key.token);
                  return InkWell(
                    borderRadius: BorderRadius.circular(9),
                    onTap: () {
                      HapticFeedback.selectionClick();
                      _tapKey(key.token);
                    },
                    child: Container(
                      constraints: BoxConstraints(
                        minWidth: _categoryIdx == 3 ? 66 : 42,
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        color: active
                            ? accent.withValues(alpha: 0.18)
                            : theme.colorScheme.surface,
                        borderRadius: BorderRadius.circular(9),
                        border: Border.all(
                          color: active ? accent : theme.dividerColor,
                          width: active ? 1.3 : 1,
                        ),
                      ),
                      child: Text(
                        key.label,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: active ? accent : null,
                        ),
                      ),
                    ),
                  );
                },
              ),
          ],
        ),
      ],
    );
  }
}

/// Crisp tap-only Remote Power dock button using TactilePress (zero liquid overhead).
class _PowerTile extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool enabled;
  final bool danger;
  final bool featuredCenter;
  final bool compact;
  final VoidCallback onTap;

  const _PowerTile({
    required this.icon,
    required this.label,
    required this.enabled,
    this.danger = false,
    this.featuredCenter = false,
    this.compact = false,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final isGlass = UiStyleController.instance.isGlass;
    final accentColor = danger ? theme.colorScheme.error : theme.colorScheme.primary;
    final iconColor = !enabled
        ? theme.colorScheme.secondary.withValues(alpha: 0.42)
        : (danger ? theme.colorScheme.error : theme.colorScheme.onSurface);
    final radius = BorderRadius.circular(featuredCenter ? 16 : 13);

    final bgColor = danger
        ? theme.colorScheme.error.withValues(
            alpha: enabled
                ? (featuredCenter ? (isDark ? 0.22 : 0.15) : (isDark ? 0.14 : 0.10))
                : 0.04,
          )
        : (isGlass
            ? Colors.white.withValues(alpha: isDark ? 0.045 : 0.56)
            : theme.scaffoldBackgroundColor);

    final borderColor = danger
        ? theme.colorScheme.error.withValues(
            alpha: enabled ? (featuredCenter ? 0.48 : 0.30) : 0.10,
          )
        : (isGlass
            ? Colors.transparent
            : theme.dividerColor.withValues(alpha: 0.55));

    return Expanded(
      child: TactilePress(
        enabled: enabled,
        onTap: onTap,
        pressedScale: 0.94,
        haptic: danger ? TactileHaptic.medium : TactileHaptic.light,
        child: Container(
          padding: EdgeInsets.symmetric(
            vertical: compact ? 6 : 9,
            horizontal: 3,
          ),
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: radius,
            border: Border.all(
              color: borderColor,
              width: featuredCenter ? 1.1 : 0.85,
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: featuredCenter ? 20 : (compact ? 16 : 18),
                color: enabled && !danger ? accentColor : iconColor,
              ),
              SizedBox(height: compact ? 2 : 4),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: compact ? 10 : 10.5,
                  fontWeight: featuredCenter ? FontWeight.w700 : FontWeight.w600,
                  color: enabled
                      ? (danger ? theme.colorScheme.error : theme.colorScheme.onSurface)
                      : theme.colorScheme.secondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Clean horizontal Quick Profile pill using TactilePress (supports 1-tap apply & long-press edit).
class _QuickProfilePill extends StatelessWidget {
  final DeckQuickProfile profile;
  final IconData icon;
  final Color accent;
  final bool enabled;
  final bool isActive;
  final bool isLoading;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  const _QuickProfilePill({
    required this.profile,
    required this.icon,
    required this.accent,
    required this.enabled,
    required this.isActive,
    required this.isLoading,
    required this.onTap,
    required this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final subLabel = profile.audioDeviceName != null
        ? profile.audioDeviceName!.split('(').first.trim()
        : (profile.subtitle.isNotEmpty ? profile.subtitle : profile.autoSummarySubtitle());

    return TactilePress(
      enabled: enabled,
      onTap: onTap,
      onLongPress: onLongPress,
      pressedScale: 0.955,
      haptic: TactileHaptic.light,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 118, maxWidth: 168),
        child: GlassSurface(
          enableBlur: false,
          borderRadius: BorderRadius.circular(16),
          highlightColor: isActive ? accent : null,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 30,
                height: 30,
                decoration: BoxDecoration(
                  color: (isActive ? accent : (enabled ? accent : theme.colorScheme.secondary))
                      .withValues(alpha: isActive ? 0.22 : (isDark ? 0.14 : 0.11)),
                  borderRadius: BorderRadius.circular(9),
                ),
                child: isLoading
                    ? Padding(
                        padding: const EdgeInsets.all(6),
                        child: CircularProgressIndicator(strokeWidth: 2, color: accent),
                      )
                    : Icon(
                        icon,
                        size: 16,
                        color: enabled ? accent : theme.colorScheme.secondary,
                      ),
              ),
              const SizedBox(width: 9),
              Flexible(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      profile.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: isActive ? accent : null,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      subLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.5,
                        color: theme.colorScheme.secondary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Crisp monochrome size badge (`S` / `M` / `L`) shown in Edit mode.
class _TileSizeBadge extends StatelessWidget {
  final DeckTileSize size;
  final VoidCallback onTap;

  const _TileSizeBadge({
    required this.size,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return TactilePress(
      onTap: onTap,
      pressedScale: 0.86,
      haptic: TactileHaptic.selection,
      child: Container(
        constraints: const BoxConstraints(minWidth: 24, minHeight: 22),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: const Color.fromRGBO(16, 19, 26, 0.88),
          borderRadius: BorderRadius.circular(7),
          border: Border.all(
            color: Colors.white.withValues(alpha: 0.34),
            width: 0.9,
          ),
        ),
        alignment: Alignment.center,
        child: Text(
          size.badgeLabel,
          style: const TextStyle(
            fontSize: 10.5,
            fontWeight: FontWeight.w700,
            color: Colors.white,
            letterSpacing: 0.2,
          ),
        ),
      ),
    );
  }
}

/// Fully customizable 2-column Bento grid supporting drag-to-reorder and
/// per-tile `S` / `M` / `L` sizing across all 9 Deck tiles with adaptive info
/// scaling and strictly centered Power controls.
class _CustomizableBentoGrid extends StatelessWidget {
  final List<String> tileIds;
  final DeckTileSize Function(String tileId) sizeFor;
  final bool editMode;
  final bool online;
  final Color accent;
  final Color muted;
  final Color errorColor;
  final bool micMuted;
  final AudioRoutingController? audioRoutingController;
  final PhoneMicController? phoneMicController;
  final VoidCallback onOpenMonitor;
  final VoidCallback onOpenAudio;
  final VoidCallback onOpenTouchpad;
  final VoidCallback onToggleMic;
  final void Function(String action, {bool confirm}) onPowerAction;
  final VoidCallback onOpenShutdownTimer;
  final VoidCallback onOpenPowerSheet;
  final VoidCallback onOpenWindows;
  final VoidCallback onOpenPcCamera;
  final VoidCallback onOpenPhoneWebcam;
  final VoidCallback onOpenPhoneMicSheet;
  final ValueChanged<String> onShowSnack;
  final ValueChanged<String> onCycleSize;
  final void Function(String draggedId, String targetId) onReorderLive;
  final VoidCallback onReorderDone;

  const _CustomizableBentoGrid({
    required this.tileIds,
    required this.sizeFor,
    required this.editMode,
    required this.online,
    required this.accent,
    required this.muted,
    required this.errorColor,
    required this.micMuted,
    required this.audioRoutingController,
    required this.phoneMicController,
    required this.onOpenMonitor,
    required this.onOpenAudio,
    required this.onOpenTouchpad,
    required this.onToggleMic,
    required this.onPowerAction,
    required this.onOpenShutdownTimer,
    required this.onOpenPowerSheet,
    required this.onOpenWindows,
    required this.onOpenPcCamera,
    required this.onOpenPhoneWebcam,
    required this.onOpenPhoneMicSheet,
    required this.onShowSnack,
    required this.onCycleSize,
    required this.onReorderLive,
    required this.onReorderDone,
  });

  static const int _columns = 2;
  static const double _gap = 10.0;
  static const double _unitH = 86.0;

  ({int colSpan, int rowSpan}) _spanFor(String id) {
    return switch (sizeFor(id)) {
      DeckTileSize.compact => (colSpan: 1, rowSpan: 1),
      DeckTileSize.medium => (colSpan: 1, rowSpan: 2),
      DeckTileSize.large => (colSpan: 2, rowSpan: 1),
    };
  }

  @override
  Widget build(BuildContext context) {
    final packed = packDeckGrid(
      orderedIds: tileIds,
      columns: _columns,
      spanFor: _spanFor,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final colW = (constraints.maxWidth - _gap * (_columns - 1)) / _columns;
        final totalH = packed.totalRows == 0
            ? 0.0
            : packed.totalRows * _unitH + (packed.totalRows - 1) * _gap;

        return SizedBox(
          width: constraints.maxWidth,
          height: totalH,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              for (int i = 0; i < packed.placements.length; i++)
                _buildPlacedTile(
                  context,
                  index: i,
                  slot: packed.placements[i],
                  colW: colW,
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildPlacedTile(
    BuildContext context, {
    required int index,
    required PlacedGridTile slot,
    required double colW,
  }) {
    final w = slot.colSpan * colW + (slot.colSpan - 1) * _gap;
    final h = slot.rowSpan * _unitH + (slot.rowSpan - 1) * _gap;
    final tileSize = sizeFor(slot.id);

    return AnimatedPositioned(
      key: ValueKey('bento_${slot.id}'),
      duration: const Duration(milliseconds: 220),
      curve: const Cubic(0.23, 1.0, 0.32, 1.0),
      left: slot.col * (colW + _gap),
      top: slot.row * (_unitH + _gap),
      width: w,
      height: h,
      child: _WiggleTile(
        active: editMode,
        seed: index,
        child: _wrapSlot(context, slot.id, tileSize, w, h),
      ),
    );
  }

  Widget _wrapSlot(
    BuildContext context,
    String id,
    DeckTileSize size,
    double w,
    double h,
  ) {
    Widget visual({bool draggingFeedback = false}) {
      final tileBody = _buildTileContent(
        context,
        id,
        size,
        interactive: !editMode && !draggingFeedback,
        draggingFeedback: draggingFeedback,
      );
      if (!editMode || draggingFeedback) return tileBody;

      return Stack(
        fit: StackFit.expand,
        children: [
          IgnorePointer(child: tileBody),
          Positioned(
            top: 6,
            left: 6,
            child: _TileSizeBadge(
              size: size,
              onTap: () => onCycleSize(id),
            ),
          ),
          Positioned(
            top: 7,
            right: 7,
            child: Icon(
              Icons.drag_indicator_rounded,
              size: 16,
              color: muted.withValues(alpha: 0.85),
            ),
          ),
        ],
      );
    }

    if (!editMode) {
      return visual();
    }

    return DragTarget<String>(
      onWillAcceptWithDetails: (details) {
        if (details.data != id && tileIds.contains(details.data)) {
          onReorderLive(details.data, id);
          return true;
        }
        return false;
      },
      onAcceptWithDetails: (_) => onReorderDone(),
      builder: (_, candidateData, __) => LongPressDraggable<String>(
        delay: const Duration(milliseconds: 110),
        data: id,
        onDragStarted: () => HapticFeedback.mediumImpact(),
        onDragCompleted: onReorderDone,
        onDragEnd: (_) => onReorderDone(),
        onDraggableCanceled: (_, __) => onReorderDone(),
        feedback: Material(
          color: Colors.transparent,
          child: Transform.scale(
            scale: 1.04,
            child: SizedBox(
              width: w,
              height: h,
              child: visual(draggingFeedback: true),
            ),
          ),
        ),
        childWhenDragging: Opacity(opacity: 0.24, child: visual()),
        child: visual(),
      ),
    );
  }

  Widget _buildTileContent(
    BuildContext context,
    String id,
    DeckTileSize size, {
    required bool interactive,
    required bool draggingFeedback,
  }) {
    switch (id) {
      case DeckBentoIds.monitor:
        return _AdaptiveBentoCard(
          size: size,
          icon: Icons.cast_connected_rounded,
          title: 'Monitor',
          metadata: online ? '16:9 Extend, Auto' : 'Offline',
          secondaryDetail: online ? 'Screen & touch' : 'Connect to PC',
          accent: accent,
          enabled: online,
          highlighted: online || draggingFeedback,
          trailingIcon: Icons.north_east_rounded,
          onTap: interactive ? onOpenMonitor : null,
        );

      case DeckBentoIds.audio:
        if (audioRoutingController != null) {
          return AnimatedBuilder(
            animation: audioRoutingController!,
            builder: (_, __) {
              final ctrl = audioRoutingController!;
              final routed = ctrl.mode != AudioRoutingMode.pc;
              return _AdaptiveBentoCard(
                size: size,
                icon: Icons.graphic_eq_rounded,
                title: 'Audio',
                metadata: ctrl.mode.shortLabel,
                secondaryDetail: 'Mixer & Output',
                accent: accent,
                enabled: online,
                highlighted: routed || draggingFeedback,
                trailingIcon: Icons.chevron_right_rounded,
                onTap: interactive ? onOpenAudio : null,
              );
            },
          );
        }
        return _AdaptiveBentoCard(
          size: size,
          icon: Icons.graphic_eq_rounded,
          title: 'Audio',
          metadata: 'PC Only',
          secondaryDetail: 'Mixer & Output',
          accent: accent,
          enabled: online,
          highlighted: draggingFeedback,
          trailingIcon: Icons.chevron_right_rounded,
          onTap: interactive ? onOpenAudio : null,
        );

      case DeckBentoIds.touchpad:
        return _AdaptiveBentoCard(
          size: size,
          icon: Icons.touch_app_rounded,
          title: 'Touchpad',
          metadata: 'Trackpad PC',
          secondaryDetail: 'Gestures & keyboard',
          accent: accent,
          enabled: online,
          highlighted: draggingFeedback,
          trailingIcon: Icons.chevron_right_rounded,
          onTap: interactive ? onOpenTouchpad : null,
        );

      case DeckBentoIds.mic:
        return _AdaptiveBentoCard(
          size: size,
          icon: micMuted ? Icons.mic_off_rounded : Icons.mic_rounded,
          title: size == DeckTileSize.compact
              ? (micMuted ? 'Muted' : 'Mic')
              : 'Mic PC',
          metadata: micMuted ? 'Muted' : 'Active',
          secondaryDetail: micMuted ? 'Tap to unmute' : 'Tap to mute',
          accent: micMuted ? errorColor : accent,
          enabled: online,
          highlighted: micMuted || draggingFeedback,
          onTap: interactive ? onToggleMic : null,
        );

      case DeckBentoIds.power:
        return _buildPowerBentoTile(
          context,
          size,
          interactive: interactive,
          draggingFeedback: draggingFeedback,
        );

      case DeckBentoIds.windows:
        return _AdaptiveBentoCard(
          size: size,
          icon: Icons.tab_rounded,
          title: 'Windows',
          metadata: 'Manage windows',
          secondaryDetail: 'Focus, minimize & close',
          accent: accent,
          enabled: online,
          highlighted: draggingFeedback,
          trailingIcon: Icons.chevron_right_rounded,
          onTap: interactive ? onOpenWindows : null,
        );

      case DeckBentoIds.pcCamera:
        return _AdaptiveBentoCard(
          size: size,
          icon: Icons.photo_camera_front_rounded,
          title: 'PC Camera',
          metadata: 'Live PC camera',
          secondaryDetail: 'Preview, photo & record',
          accent: accent,
          enabled: online,
          highlighted: draggingFeedback,
          trailingIcon: Icons.chevron_right_rounded,
          onTap: interactive ? onOpenPcCamera : null,
        );

      case DeckBentoIds.phoneWebcam:
        return _AdaptiveBentoCard(
          size: size,
          icon: Icons.videocam_outlined,
          title: size == DeckTileSize.compact ? 'Webcam' : 'Phone Webcam',
          metadata: 'Phone cam to PC',
          secondaryDetail: 'Stream MJPEG to OBS',
          accent: accent,
          enabled: online,
          highlighted: draggingFeedback,
          trailingIcon: Icons.chevron_right_rounded,
          onTap: interactive ? onOpenPhoneWebcam : null,
        );

      case DeckBentoIds.phoneMic:
        return _buildPhoneMicBentoTile(
          context,
          size,
          interactive: interactive,
          draggingFeedback: draggingFeedback,
        );

      default:
        return const SizedBox.shrink();
    }
  }

  /// Power Bento Tile: Power (`Off`) is STRICTLY CENTERED in every size!
  Widget _buildPowerBentoTile(
    BuildContext context,
    DeckTileSize size, {
    required bool interactive,
    required bool draggingFeedback,
  }) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    if (size == DeckTileSize.compact) {
      return TactilePress(
        enabled: interactive && online,
        onTap: onOpenPowerSheet,
        pressedScale: 0.95,
        haptic: TactileHaptic.light,
        child: GlassSurface(
          enableBlur: false,
          borderRadius: BorderRadius.circular(20),
          highlightColor: draggingFeedback ? accent : null,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: errorColor.withValues(alpha: online ? (isDark ? 0.18 : 0.12) : 0.06),
                  borderRadius: BorderRadius.circular(11),
                  border: Border.all(
                    color: errorColor.withValues(alpha: online ? 0.36 : 0.12),
                    width: 0.9,
                  ),
                ),
                child: Icon(
                  Icons.power_settings_new_rounded,
                  size: 19,
                  color: online ? errorColor : muted,
                ),
              ),
              const SizedBox(height: 5),
              Text(
                'Power',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: online ? theme.colorScheme.onSurface : muted,
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (size == DeckTileSize.medium) {
      return GlassSurface(
        enableBlur: false,
        borderRadius: BorderRadius.circular(22),
        highlightColor: draggingFeedback ? accent : null,
        padding: const EdgeInsets.all(10),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            // Centered primary Power button
            Expanded(
              flex: 5,
              child: Center(
                child: TactilePress(
                  enabled: interactive && online,
                  onTap: () => onPowerAction('shutdown', confirm: true),
                  pressedScale: 0.94,
                  haptic: TactileHaptic.medium,
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 10),
                    decoration: BoxDecoration(
                      color: errorColor.withValues(
                        alpha: online ? (isDark ? 0.20 : 0.14) : 0.05,
                      ),
                      borderRadius: BorderRadius.circular(15),
                      border: Border.all(
                        color: errorColor.withValues(alpha: online ? 0.44 : 0.12),
                        width: 1.0,
                      ),
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.power_settings_new_rounded,
                          size: 22,
                          color: online ? errorColor : muted,
                        ),
                        const SizedBox(height: 3),
                        Text(
                          'Power Off',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: online ? errorColor : muted,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 6),
            Expanded(
              flex: 3,
              child: Row(
                children: [
                  _PowerTile(
                    icon: Icons.lock_outline_rounded,
                    label: 'Lock',
                    compact: true,
                    enabled: interactive && online,
                    onTap: () => onPowerAction('lock'),
                  ),
                  const SizedBox(width: 5),
                  _PowerTile(
                    icon: Icons.bedtime_outlined,
                    label: 'Sleep',
                    compact: true,
                    enabled: interactive && online,
                    onTap: () => onPowerAction('sleep', confirm: true),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 5),
            Expanded(
              flex: 3,
              child: Row(
                children: [
                  _PowerTile(
                    icon: Icons.restart_alt_rounded,
                    label: 'Restart',
                    compact: true,
                    enabled: interactive && online,
                    onTap: () => onPowerAction('restart', confirm: true),
                  ),
                  const SizedBox(width: 5),
                  _PowerTile(
                    icon: Icons.timer_outlined,
                    label: 'Timer',
                    compact: true,
                    enabled: interactive && online,
                    onTap: onOpenShutdownTimer,
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    // Large (default): 5 symmetric tiles with Power (`Off`) strictly CENTERED (index 2 of 5)
    return GlassSurface(
      enableBlur: false,
      borderRadius: BorderRadius.circular(22),
      highlightColor: draggingFeedback ? accent : null,
      padding: const EdgeInsets.all(6),
      child: Center(
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            _PowerTile(
              icon: Icons.lock_outline_rounded,
              label: 'Lock',
              enabled: interactive && online,
              onTap: () => onPowerAction('lock'),
            ),
            const SizedBox(width: 4),
            _PowerTile(
              icon: Icons.bedtime_outlined,
              label: 'Sleep',
              enabled: interactive && online,
              onTap: () => onPowerAction('sleep', confirm: true),
            ),
            const SizedBox(width: 4),
            _PowerTile(
              icon: Icons.power_settings_new_rounded,
              label: 'Power',
              danger: true,
              featuredCenter: true,
              enabled: interactive && online,
              onTap: () => onPowerAction('shutdown', confirm: true),
            ),
            const SizedBox(width: 4),
            _PowerTile(
              icon: Icons.restart_alt_rounded,
              label: 'Restart',
              enabled: interactive && online,
              onTap: () => onPowerAction('restart', confirm: true),
            ),
            const SizedBox(width: 4),
            _PowerTile(
              icon: Icons.timer_outlined,
              label: 'Timer',
              enabled: interactive && online,
              onTap: onOpenShutdownTimer,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPhoneMicBentoTile(
    BuildContext context,
    DeckTileSize size, {
    required bool interactive,
    required bool draggingFeedback,
  }) {
    final mic = phoneMicController;
    if (mic == null) return const SizedBox.shrink();

    return AnimatedBuilder(
      animation: mic,
      builder: (ctx, _) {
        final theme = Theme.of(ctx);
        final isDark = theme.brightness == Brightness.dark;
        final active = mic.isActive;
        final loopback = mic.loopbackEnabled;
        final loopbackLabel = loopback ? 'Loopback ON' : 'No loopback';

        if (size == DeckTileSize.compact) {
          return _AdaptiveBentoCard(
            size: size,
            icon: active ? Icons.mic_rounded : Icons.mic_none_rounded,
            title: 'Phone Mic',
            metadata: loopbackLabel,
            accent: accent,
            enabled: online,
            highlighted: active || draggingFeedback,
            onTap: interactive ? onOpenPhoneMicSheet : null,
          );
        }

        if (size == DeckTileSize.medium) {
          return TactilePress(
            enabled: interactive && online,
            onTap: onOpenPhoneMicSheet,
            pressedScale: 0.96,
            child: GlassSurface(
              enableBlur: false,
              borderRadius: BorderRadius.circular(22),
              highlightColor: (active || draggingFeedback) ? accent : null,
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 34,
                        height: 34,
                        decoration: BoxDecoration(
                          color: (active ? accent : muted)
                              .withValues(alpha: active ? 0.22 : (isDark ? 0.14 : 0.11)),
                          borderRadius: BorderRadius.circular(11),
                        ),
                        child: Icon(
                          active ? Icons.mic_rounded : Icons.mic_none_rounded,
                          size: 18,
                          color: active ? accent : (online ? accent : muted),
                        ),
                      ),
                      const Spacer(),
                      Transform.scale(
                        scale: 0.84,
                        child: Switch(
                          value: active,
                          onChanged: (!interactive || !online || mic.isConnecting)
                              ? null
                              : (_) async {
                                  HapticFeedback.mediumImpact();
                                  await mic.toggle();
                                  if (mic.error != null) onShowSnack(mic.error!);
                                },
                        ),
                      ),
                    ],
                  ),
                  const Spacer(),
                  const Text(
                    'Phone Mic',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    active ? loopbackLabel : 'Input murni',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: active ? accent : muted),
                  ),
                  const SizedBox(height: 8),
                  TactilePress(
                    enabled: interactive && online,
                    onTap: () async {
                      HapticFeedback.selectionClick();
                      final next = !loopback;
                      final ok = await mic.setLoopback(next);
                      if (ok && next) {
                        onShowSnack(PhoneMicController.loopbackFeedbackWarning);
                      }
                    },
                    pressedScale: 0.95,
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                      decoration: BoxDecoration(
                        color: loopback
                            ? accent.withValues(alpha: 0.18)
                            : theme.colorScheme.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: loopback
                              ? accent.withValues(alpha: 0.55)
                              : theme.dividerColor,
                          width: 0.9,
                        ),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            loopback ? Icons.volume_up_rounded : Icons.volume_off_rounded,
                            size: 13,
                            color: loopback ? accent : muted,
                          ),
                          const SizedBox(width: 5),
                          Flexible(
                            child: Text(
                              loopback ? 'Loopback ON' : 'Loopback OFF',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                color: loopback ? accent : muted,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        }

        // Large (default): Full-width horizontal row with Loopback pill + main Switch
        return TactilePress(
          enabled: interactive && online,
          onTap: onOpenPhoneMicSheet,
          pressedScale: 0.985,
          child: GlassSurface(
            enableBlur: false,
            borderRadius: BorderRadius.circular(20),
            highlightColor: (active || draggingFeedback) ? accent : null,
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
            child: Row(
              children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: (online ? accent : muted)
                        .withValues(alpha: active ? 0.22 : (isDark ? 0.14 : 0.11)),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Icon(
                    active ? Icons.mic_rounded : Icons.mic_none_rounded,
                    size: 19,
                    color: active ? accent : (online ? accent : muted),
                  ),
                ),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Phone-as-Mic',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        active ? '${mic.deviceName} ($loopbackLabel)' : loopbackLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: active ? accent : muted,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                TactilePress(
                  enabled: interactive && online,
                  onTap: () async {
                    HapticFeedback.selectionClick();
                    final next = !loopback;
                    final ok = await mic.setLoopback(next);
                    if (ok && next) {
                      onShowSnack(PhoneMicController.loopbackFeedbackWarning);
                    }
                  },
                  pressedScale: 0.94,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                    decoration: BoxDecoration(
                      color: loopback
                          ? accent.withValues(alpha: 0.18)
                          : theme.colorScheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: loopback
                            ? accent.withValues(alpha: 0.55)
                            : theme.dividerColor,
                        width: 0.9,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          loopback ? Icons.volume_up_rounded : Icons.volume_off_rounded,
                          size: 13,
                          color: loopback ? accent : muted,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          'Loopback',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: loopback ? accent : muted,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Switch(
                  value: active,
                  onChanged: (!interactive || !online || mic.isConnecting)
                      ? null
                      : (_) async {
                          HapticFeedback.mediumImpact();
                          await mic.toggle();
                          if (mic.error != null) onShowSnack(mic.error!);
                        },
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Adaptive Bento card that scales its information density cleanly across
/// `compact` (`S`), `medium` (`M`), and `large` (`L`) without overflow.
class _AdaptiveBentoCard extends StatelessWidget {
  final DeckTileSize size;
  final IconData icon;
  final String title;
  final String metadata;
  final String? secondaryDetail;
  final Color accent;
  final bool enabled;
  final bool highlighted;
  final IconData? trailingIcon;
  final VoidCallback? onTap;

  const _AdaptiveBentoCard({
    required this.size,
    required this.icon,
    required this.title,
    required this.metadata,
    this.secondaryDetail,
    required this.accent,
    required this.enabled,
    this.highlighted = false,
    this.trailingIcon,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final muted = theme.colorScheme.secondary;

    Widget inner;
    if (size == DeckTileSize.compact) {
      inner = Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Container(
              width: 32,
              height: 32,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: (enabled ? accent : muted)
                    .withValues(alpha: highlighted ? 0.22 : (isDark ? 0.14 : 0.11)),
                borderRadius: BorderRadius.circular(10),
                border: highlighted
                    ? Border.all(
                        color: accent.withValues(alpha: 0.36),
                        width: 0.9,
                      )
                    : null,
              ),
              child: Icon(icon, size: 18, color: enabled ? accent : muted),
            ),
            const SizedBox(height: 5),
            Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                height: 1.15,
                fontWeight: FontWeight.w600,
                color: highlighted
                    ? accent
                    : (enabled ? theme.colorScheme.onSurface : muted),
              ),
            ),
          ],
        ),
      );
    } else if (size == DeckTileSize.medium) {
      inner = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 40,
                height: 40,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: (enabled ? accent : muted)
                      .withValues(alpha: highlighted ? 0.22 : (isDark ? 0.16 : 0.12)),
                  borderRadius: BorderRadius.circular(13),
                  border: Border.all(
                    color: (enabled ? accent : muted).withValues(alpha: 0.30),
                    width: 0.9,
                  ),
                ),
                child: Icon(icon, size: 20, color: enabled ? accent : muted),
              ),
              const Spacer(),
              if (trailingIcon != null)
                Icon(
                  trailingIcon,
                  size: 16,
                  color: enabled
                      ? accent.withValues(alpha: 0.82)
                      : muted.withValues(alpha: 0.5),
                ),
            ],
          ),
          const Spacer(),
          Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 15.5,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.25,
              color: enabled ? theme.colorScheme.onSurface : muted,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            metadata,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: highlighted ? accent : muted,
            ),
          ),
          if (secondaryDetail != null && secondaryDetail!.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              secondaryDetail!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                color: muted.withValues(alpha: 0.85),
              ),
            ),
          ],
        ],
      );
    } else {
      // Large: 2-column horizontal bar with full metadata
      inner = Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            width: 40,
            height: 40,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: (enabled ? accent : muted)
                  .withValues(alpha: highlighted ? 0.22 : (isDark ? 0.16 : 0.12)),
              borderRadius: BorderRadius.circular(13),
              border: Border.all(
                color: (enabled ? accent : muted).withValues(alpha: 0.28),
                width: 0.9,
              ),
            ),
            child: Icon(icon, size: 20, color: enabled ? accent : muted),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w600,
                    color: enabled ? theme.colorScheme.onSurface : muted,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  secondaryDetail != null && secondaryDetail!.isNotEmpty
                      ? '$metadata, $secondaryDetail'
                      : metadata,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: highlighted ? accent : muted,
                  ),
                ),
              ],
            ),
          ),
          if (trailingIcon != null)
            Icon(
              trailingIcon,
              size: 18,
              color: enabled ? muted : muted.withValues(alpha: 0.45),
            ),
        ],
      );
    }

    return TactilePress(
      enabled: enabled && onTap != null,
      onTap: onTap,
      pressedScale: 0.96,
      haptic: TactileHaptic.selection,
      child: GlassSurface(
        enableBlur: false,
        borderRadius: BorderRadius.circular(size == DeckTileSize.medium ? 24 : 20),
        highlightColor: highlighted ? accent : null,
        padding: size == DeckTileSize.compact
            ? const EdgeInsets.symmetric(horizontal: 10, vertical: 8)
            : const EdgeInsets.all(14),
        child: inner,
      ),
    );
  }
}

class _DeckSectionHeader extends StatelessWidget {
  final String title;
  final bool editMode;
  final bool hidden;
  final VoidCallback onToggleVisibility;
  final Widget? trailing;
  final bool showTrailingInEdit;

  const _DeckSectionHeader({
    required this.title,
    required this.editMode,
    required this.hidden,
    required this.onToggleVisibility,
    this.trailing,
    this.showTrailingInEdit = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final muted = theme.colorScheme.secondary;

    return Row(
      children: [
        Expanded(
          child: Padding(
            padding: const EdgeInsets.only(left: 2),
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.1,
                color: hidden ? muted.withValues(alpha: 0.55) : muted,
              ),
            ),
          ),
        ),
        if (trailing != null && (!editMode || showTrailingInEdit)) trailing!,
        if (editMode)
          TactilePress(
            onTap: onToggleVisibility,
            pressedScale: 0.94,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 160),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: hidden
                    ? theme.colorScheme.surface
                    : accent.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(9),
                border: Border.all(
                  color: hidden
                      ? theme.dividerColor.withValues(alpha: 0.8)
                      : accent.withValues(alpha: 0.45),
                  width: 0.9,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    hidden ? Icons.visibility_off_outlined : Icons.visibility_outlined,
                    size: 14,
                    color: hidden ? muted : accent,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    hidden ? 'Sembunyi' : 'Tampil',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: hidden ? muted : accent,
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

/// Android-launcher style 3-column shortcut grid with custom per-tile sizes:
/// - `S` (`compact`): 1x1 icon + crisp title
/// - `M` (`medium`): 2x1 horizontal card + formatted hotkey combo / host
/// - `L` (`large`): 3x1 full-width bar + formatted hotkey pill
/// - In Edit mode: drag to reorder + tap monochrome `S`/`M`/`L` badge to resize.
/// - In Normal mode: ONLY hold-type shortcuts (`Alt+Tab`) use [LiquidHoldButton];
///   all regular tap shortcuts use crisp [TactilePress].
class _ReorderableShortcutGrid extends StatelessWidget {
  final List<DeckShortcut> shortcuts;
  final DeckTileSize Function(String shortcutId) sizeFor;
  final bool editMode;
  final bool online;
  final Color accent;
  final Color muted;
  final Color errorColor;
  final bool altTabHoldActive;
  final bool Function(DeckShortcut) isAltTab;
  final IconData Function(String) resolveIcon;
  final ValueChanged<DeckShortcut> onRunShortcut;
  final ValueChanged<DeckShortcut> onDeleteShortcut;
  final ValueChanged<String> onCycleSize;
  final ValueChanged<double> onStartAltTab;
  final ValueChanged<double> onUpdateAltTab;
  final VoidCallback onEndAltTab;
  final void Function(String draggedId, String targetId) onReorderLive;
  final VoidCallback onReorderDone;

  const _ReorderableShortcutGrid({
    required this.shortcuts,
    required this.sizeFor,
    required this.editMode,
    required this.online,
    required this.accent,
    required this.muted,
    required this.errorColor,
    required this.altTabHoldActive,
    required this.isAltTab,
    required this.resolveIcon,
    required this.onRunShortcut,
    required this.onDeleteShortcut,
    required this.onCycleSize,
    required this.onStartAltTab,
    required this.onUpdateAltTab,
    required this.onEndAltTab,
    required this.onReorderLive,
    required this.onReorderDone,
  });

  static const int _columns = 3;
  static const double _gap = 10.0;
  static const double _unitH = 88.0;

  String _formatShortcutMeta(DeckShortcut sc) {
    if (sc.actionType == 'url') {
      final uri = Uri.tryParse(sc.payload.trim());
      if (uri != null && uri.host.isNotEmpty) return uri.host;
      return sc.payload;
    }
    return sc.payload
        .split('+')
        .map((t) => t.trim())
        .where((t) => t.isNotEmpty)
        .map(_VisualHotkeyBuilder.displayLabel)
        .join(' + ');
  }

  ({int colSpan, int rowSpan}) _spanFor(String id) {
    return switch (sizeFor(id)) {
      DeckTileSize.compact => (colSpan: 1, rowSpan: 1),
      DeckTileSize.medium => (colSpan: 2, rowSpan: 1),
      DeckTileSize.large => (colSpan: 3, rowSpan: 1),
    };
  }

  Widget _buildTileVisual(
    BuildContext context,
    DeckShortcut sc,
    DeckTileSize size, {
    required bool altTab,
    required bool isDraggingFeedback,
  }) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final isGlass = UiStyleController.instance.isGlass;
    final highlightAltTab = online && altTab && !editMode && altTabHoldActive;
    final radius = BorderRadius.circular(20);
    final meta = _formatShortcutMeta(sc);

    Widget body;
    if (size == DeckTileSize.compact) {
      body = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: (online ? accent : muted)
                    .withValues(alpha: highlightAltTab ? 0.22 : (isDark ? 0.13 : 0.10)),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(
                resolveIcon(sc.icon),
                color: online ? accent : muted,
                size: 18,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              sc.label,
              maxLines: altTab && !editMode ? 1 : 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                height: 1.2,
              ),
            ),
            if (altTab && !editMode) ...[
              const SizedBox(height: 2),
              Text(
                altTabHoldActive ? 'Slide left / right' : 'Hold & slide',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 9.5, color: accent),
              ),
            ],
          ],
        ),
      );
    } else {
      body = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
        child: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: (online ? accent : muted)
                    .withValues(alpha: highlightAltTab ? 0.22 : (isDark ? 0.15 : 0.11)),
                borderRadius: BorderRadius.circular(11),
              ),
              child: Icon(
                resolveIcon(sc.icon),
                color: online ? accent : muted,
                size: 19,
              ),
            ),
            const SizedBox(width: 11),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    sc.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    altTab && !editMode
                        ? (altTabHoldActive ? 'Slide left / right' : '$meta (Hold & slide)')
                        : meta,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: altTab && !editMode ? accent : muted,
                    ),
                  ),
                ],
              ),
            ),
            if (size == DeckTileSize.large && !editMode) ...[
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: (online ? accent : muted).withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: (online ? accent : muted).withValues(alpha: 0.28),
                    width: 0.85,
                  ),
                ),
                child: Text(
                  meta,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: online ? accent : muted,
                  ),
                ),
              ),
            ],
          ],
        ),
      );
    }

    return GlassSurface(
      enableBlur: false,
      borderRadius: radius,
      highlightColor: (highlightAltTab || isDraggingFeedback) ? accent : null,
      borderColor: editMode && !isDraggingFeedback
          ? theme.dividerColor.withValues(alpha: 0.95)
          : null,
      showShadow: isGlass || isDraggingFeedback,
      child: Stack(
        fit: StackFit.expand,
        children: [
          body,
          if (editMode && !isDraggingFeedback) ...[
            Positioned(
              top: 5,
              left: 5,
              child: _TileSizeBadge(
                size: size,
                onTap: () => onCycleSize(sc.id),
              ),
            ),
            Positioned(
              top: 2,
              right: 2,
              child: TactilePress(
                onTap: () => onDeleteShortcut(sc),
                pressedScale: 0.88,
                haptic: TactileHaptic.light,
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(Icons.cancel_rounded, size: 17, color: errorColor),
                ),
              ),
            ),
            Positioned(
              bottom: 5,
              right: 6,
              child: Icon(
                Icons.drag_indicator_rounded,
                size: 15,
                color: muted.withValues(alpha: 0.82),
              ),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final byId = <String, DeckShortcut>{for (final sc in shortcuts) sc.id: sc};
    final packed = packDeckGrid(
      orderedIds: shortcuts.map((s) => s.id).toList(),
      columns: _columns,
      spanFor: _spanFor,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final colW = (constraints.maxWidth - _gap * (_columns - 1)) / _columns;
        final totalH = packed.totalRows == 0
            ? 0.0
            : packed.totalRows * _unitH + (packed.totalRows - 1) * _gap;

        return SizedBox(
          width: constraints.maxWidth,
          height: totalH,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              for (int i = 0; i < packed.placements.length; i++)
                _buildPlacedShortcut(
                  context,
                  index: i,
                  slot: packed.placements[i],
                  sc: byId[packed.placements[i].id]!,
                  colW: colW,
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildPlacedShortcut(
    BuildContext context, {
    required int index,
    required PlacedGridTile slot,
    required DeckShortcut sc,
    required double colW,
  }) {
    final w = slot.colSpan * colW + (slot.colSpan - 1) * _gap;
    final h = slot.rowSpan * _unitH + (slot.rowSpan - 1) * _gap;
    final tileSize = sizeFor(sc.id);

    return AnimatedPositioned(
      key: ValueKey(sc.id),
      duration: const Duration(milliseconds: 220),
      curve: const Cubic(0.23, 1.0, 0.32, 1.0),
      left: slot.col * (colW + _gap),
      top: slot.row * (_unitH + _gap),
      width: w,
      height: h,
      child: _WiggleTile(
        active: editMode,
        seed: index,
        child: _buildSlotChild(context, sc, tileSize, w, h),
      ),
    );
  }

  Widget _buildSlotChild(
    BuildContext context,
    DeckShortcut sc,
    DeckTileSize tileSize,
    double tileW,
    double tileH,
  ) {
    final altTab = isAltTab(sc);

    if (editMode) {
      return DragTarget<String>(
        onWillAcceptWithDetails: (details) {
          if (details.data != sc.id && shortcuts.any((s) => s.id == details.data)) {
            onReorderLive(details.data, sc.id);
            return true;
          }
          return false;
        },
        onAcceptWithDetails: (_) => onReorderDone(),
        builder: (context, candidateData, rejectedData) {
          return LongPressDraggable<String>(
            delay: const Duration(milliseconds: 110),
            data: sc.id,
            onDragStarted: () => HapticFeedback.mediumImpact(),
            onDragCompleted: onReorderDone,
            onDragEnd: (_) => onReorderDone(),
            onDraggableCanceled: (_, __) => onReorderDone(),
            feedback: Material(
              color: Colors.transparent,
              child: Transform.scale(
                scale: 1.05,
                child: SizedBox(
                  width: tileW,
                  height: tileH,
                  child: _buildTileVisual(
                    context,
                    sc,
                    tileSize,
                    altTab: altTab,
                    isDraggingFeedback: true,
                  ),
                ),
              ),
            ),
            childWhenDragging: Opacity(
              opacity: 0.22,
              child: _buildTileVisual(
                context,
                sc,
                tileSize,
                altTab: altTab,
                isDraggingFeedback: false,
              ),
            ),
            child: _buildTileVisual(
              context,
              sc,
              tileSize,
              altTab: altTab,
              isDraggingFeedback: false,
            ),
          );
        },
      );
    }

    final visual = _buildTileVisual(
      context,
      sc,
      tileSize,
      altTab: altTab,
      isDraggingFeedback: false,
    );

    // Hold-Only Liquid: strictly reserved for Alt+Tab hold+slide shortcut!
    if (online && altTab) {
      return LiquidHoldButton(
        enabled: true,
        liquidColor: accent,
        borderRadius: BorderRadius.circular(20),
        holdScale: 1.035,
        haptic: TactileHaptic.selection,
        cancelOnHorizontalDrag: false,
        onTap: () => onRunShortcut(sc),
        onLongPressStart: (details) => onStartAltTab(details.globalPosition.dx),
        onLongPressMoveUpdate: (details) => onUpdateAltTab(details.globalPosition.dx),
        onLongPressEnd: (_) => onEndAltTab(),
        onLongPressCancel: onEndAltTab,
        child: visual,
      );
    }

    // All regular tap shortcuts use crisp TactilePress (0% liquid animation overhead)
    return TactilePress(
      enabled: online,
      pressedScale: 0.955,
      haptic: TactileHaptic.light,
      onTap: () => onRunShortcut(sc),
      onLongPress: () => onDeleteShortcut(sc),
      child: visual,
    );
  }
}

/// Gentle iOS/Android-style edit wiggle (±1.1 deg) that runs ONLY when [active] is true
/// and stops completely (0% CPU) when Edit mode is turned off or reduced-motion is enabled.
class _WiggleTile extends StatefulWidget {
  final bool active;
  final int seed;
  final Widget child;

  const _WiggleTile({
    required this.active,
    required this.seed,
    required this.child,
  });

  @override
  State<_WiggleTile> createState() => _WiggleTileState();
}

class _WiggleTileState extends State<_WiggleTile> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: Duration(milliseconds: 270 + (widget.seed % 3) * 28),
    );
    if (widget.active) {
      _ctrl.repeat(reverse: true);
    }
  }

  @override
  void didUpdateWidget(covariant _WiggleTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !_ctrl.isAnimating) {
      _ctrl.repeat(reverse: true);
    } else if (!widget.active && _ctrl.isAnimating) {
      _ctrl.stop();
      _ctrl.value = 0.5;
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.active || MediaQuery.disableAnimationsOf(context)) {
      return widget.child;
    }
    final phaseSign = widget.seed.isEven ? 1.0 : -1.0;
    return AnimatedBuilder(
      animation: _ctrl,
      child: widget.child,
      builder: (_, child) {
        final angle = math.sin((_ctrl.value - 0.5) * math.pi) * 0.019 * phaseSign;
        return Transform.rotate(angle: angle, child: child);
      },
    );
  }
}
