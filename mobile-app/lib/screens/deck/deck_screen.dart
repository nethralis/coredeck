import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/audio_routing_controller.dart';
import '../../core/connection_manager.dart';
import '../../core/deck_service.dart';
import '../../core/jarvis_controller.dart';
import '../../core/native_media_bridge.dart';
import '../../core/phone_mic_controller.dart';
import '../../core/quick_profiles.dart';
import '../../core/ui_style_prefs.dart';
import '../../models/deck_feature_models.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/liquid_hold_button.dart';
import '../../widgets/tactile_press.dart';
import '../../widgets/undo_toast.dart';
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
  static const _prefShortcutOrderKey = 'coredeck_deck_shortcut_order_v1';

  static const _secRemotePower = 'remote_power';
  static const _secQuickProfiles = 'quick_profiles';
  static const _secGameStream = 'game_stream';
  static const _secQuickControls = 'quick_controls';
  static const _secShortcutPad = 'shortcut_pad';

  late final DeckService _deckService;
  List<DeckShortcut> _shortcuts = const [];
  List<String> _savedShortcutOrder = const [];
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
  static const double _altTabStepThresholdPx = 36.0;

  static const List<({String key, String label, IconData icon})> _profileIconChoices = [
    (key: 'work', label: 'Kerja', icon: Icons.work_outline_rounded),
    (key: 'gaming', label: 'Gaming', icon: Icons.sports_esports_rounded),
    (key: 'watch', label: 'Nonton', icon: Icons.movie_outlined),
    (key: 'music', label: 'Musik', icon: Icons.headphones_rounded),
    (key: 'meeting', label: 'Meeting', icon: Icons.videocam_outlined),
    (key: 'focus', label: 'Fokus', icon: Icons.center_focus_strong_rounded),
    (key: 'code', label: 'Coding', icon: Icons.code_rounded),
    (key: 'bolt', label: 'Cepat', icon: Icons.bolt_rounded),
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
    ]);
    final hidden = (prefs.getStringList(_prefHiddenSectionsKey) ?? const []).toSet();
    final legacyProfilesVisible = results[1] as bool;
    if (!legacyProfilesVisible && prefs.getStringList(_prefHiddenSectionsKey) == null) {
      hidden.add(_secQuickProfiles);
    }
    final order = prefs.getStringList(_prefShortcutOrderKey) ?? const [];
    if (mounted) {
      setState(() {
        _profiles = results[0] as List<DeckQuickProfile>;
        _hiddenSections = hidden;
        _savedShortcutOrder = order;
        if (_shortcuts.isNotEmpty) {
          _shortcuts = _applySavedShortcutOrder(_shortcuts, order);
        }
      });
    }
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
    final fromIdx = _shortcuts.indexWhere((s) => s.id == draggedId);
    final toIdx = _shortcuts.indexWhere((s) => s.id == targetId);
    if (fromIdx < 0 || toIdx < 0 || fromIdx == toIdx) return;
    HapticFeedback.selectionClick();
    final updated = List<DeckShortcut>.of(_shortcuts);
    final item = updated.removeAt(fromIdx);
    updated.insert(toIdx, item);
    setState(() {
      _shortcuts = updated;
      _savedShortcutOrder = updated.map((s) => s.id).toList();
    });
  }

  Future<void> _persistShortcutOrder() async {
    final ids = _shortcuts.map((s) => s.id).toList();
    _savedShortcutOrder = ids;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_prefShortcutOrderKey, ids);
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
      final detail = summaryParts.isEmpty ? 'Diterapkan' : summaryParts.join(', ');
      _showSnack('${profile.name} aktif ($detail)');
    } catch (e) {
      if (!mounted) return;
      setState(() => _applyingProfileId = null);
      _showSnack('Gagal terapkan ${profile.name}: $e');
    }
  }

  Future<void> _launchGameStream() async {
    if (_launchingGameStream) return;
    HapticFeedback.mediumImpact();
    setState(() => _launchingGameStream = true);

    try {
      String pcMsg = 'Membuka Moonlight...';
      if (widget.connectionManager.status.isOnline) {
        try {
          final res = await _deckService.ensureSunshineRunning();
          pcMsg = res.message;
        } catch (e) {
          pcMsg = 'Cek Sunshine di PC dilewati ($e)';
        }
      }

      final launched = await NativeMediaBridge.launchAndroidApp('com.limelight');
      if (!mounted) return;
      setState(() {
        _launchingGameStream = false;
        _activeProfileId = 'gaming';
      });

      if (launched) {
        _showSnack('$pcMsg, Moonlight dibuka');
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('$pcMsg. Moonlight (com.limelight) belum terpasang di HP.'),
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
      _showSnack('Gagal mulai Game Stream: $e');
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
      _showSnack('Gagal matikan Sunshine: $e');
    }
  }

  Future<void> _openManageQuickProfilesSheet() async {
    await showSpringModalSheet<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final theme = Theme.of(ctx);
          final accent = theme.colorScheme.primary;
          final muted = theme.colorScheme.secondary;
          final errorColor = theme.colorScheme.error;
          final isGlass = UiStyleController.instance.isGlass;

          return FractionallySizedBox(
            heightFactor: 0.78,
            child: GlassSurface(
              enableBlur: isGlass,
              blurSigma: 20,
              showShadow: false,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
              tintColor: isGlass
                  ? theme.scaffoldBackgroundColor.withValues(alpha: 0.84)
                  : theme.scaffoldBackgroundColor,
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
                    child: Row(
                      children: [
                        Icon(Icons.tune_rounded, size: 19, color: accent),
                        const SizedBox(width: 8),
                        const Expanded(
                          child: Text(
                            'Kelola Quick Profiles',
                            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                          ),
                        ),
                        TextButton.icon(
                          onPressed: () async {
                            final defaults = await QuickProfilesStore.resetToDefaults();
                            if (!mounted) return;
                            setState(() => _profiles = defaults);
                            setSheetState(() {});
                            _showSnack('Quick Profiles dikembalikan ke default.');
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
                      'Tampilkan Quick Profiles di Deck',
                      style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                    ),
                    value: !_isSectionHidden(_secQuickProfiles),
                    onChanged: (_) async {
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
                                    tooltip: 'Hapus Profile',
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
                                      _showSnack('${p.name} dihapus.');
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
                        label: const Text('Tambah Profile Baru'),
                      ),
                    ),
                  ),
                ],
              ),
            ),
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

    final saved = await showSpringModalSheet<DeckQuickProfile>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final theme = Theme.of(ctx);
          final accent = theme.colorScheme.primary;
          final muted = theme.colorScheme.secondary;
          final isGlass = UiStyleController.instance.isGlass;
          return FractionallySizedBox(
            heightFactor: 0.88,
            child: GlassSurface(
              enableBlur: isGlass,
              blurSigma: 20,
              showShadow: false,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
              tintColor: isGlass
                  ? theme.scaffoldBackgroundColor.withValues(alpha: 0.86)
                  : theme.scaffoldBackgroundColor,
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  16,
                  14,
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
                            isNew ? 'Tambah Quick Profile' : 'Atur ${baseProfile.name}',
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
                                labelText: 'Nama Profile (mis. Meeting, Belajar, Musik)',
                                isDense: true,
                              ),
                            ),
                            const SizedBox(height: 12),
                            Text(
                              'Pilih ikon',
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
                              DropdownButtonFormField<String>(
                                initialValue: outputs.any((o) => o.id == selectedDevId)
                                    ? selectedDevId
                                    : '',
                                decoration: const InputDecoration(
                                  isDense: true,
                                  contentPadding:
                                      EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                ),
                                items: [
                                  const DropdownMenuItem(
                                    value: '',
                                    child: Text('Otomatis (sesuai kata kunci di bawah)'),
                                  ),
                                  for (final o in outputs)
                                    DropdownMenuItem(
                                      value: o.id,
                                      child: Text(o.name, overflow: TextOverflow.ellipsis),
                                    ),
                                ],
                                onChanged: (v) {
                                  setSheetState(() {
                                    if (v == null || v.isEmpty) {
                                      selectedDevId = null;
                                      selectedDevName = null;
                                    } else {
                                      selectedDevId = v;
                                      selectedDevName =
                                          outputs.firstWhere((o) => o.id == v).name;
                                    }
                                  });
                                },
                              ),
                              const SizedBox(height: 10),
                            ],
                            TextField(
                              controller: keywordCtrl,
                              decoration: const InputDecoration(
                                labelText: 'Kata Kunci Audio Output (pisahkan koma)',
                                hintText: 'mis. headset, speaker, bluetooth',
                                isDense: true,
                              ),
                            ),
                            const SizedBox(height: 6),
                            SwitchListTile(
                              contentPadding: EdgeInsets.zero,
                              title: const Text(
                                'Mute Mikrofon',
                                style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                              ),
                              subtitle: Text(
                                muteMic
                                    ? 'Mic akan di-mute saat profile aktif'
                                    : 'Mic akan dinyalakan saat profile aktif',
                                style: TextStyle(fontSize: 11.5, color: muted),
                              ),
                              value: muteMic,
                              onChanged: (v) => setSheetState(() => muteMic = v),
                            ),
                            SwitchListTile(
                              contentPadding: EdgeInsets.zero,
                              title: Text(
                                useVolume
                                    ? 'Atur Volume Master (${volume.round()}%)'
                                    : 'Jangan ubah Volume Master',
                                style: const TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              value: useVolume,
                              onChanged: (v) => setSheetState(() => useVolume = v),
                            ),
                            if (useVolume)
                              Slider(
                                value: volume,
                                min: 5,
                                max: 100,
                                divisions: 19,
                                label: '${volume.round()}%',
                                onChanged: (v) => setSheetState(() => volume = v),
                              ),
                            SwitchListTile(
                              contentPadding: EdgeInsets.zero,
                              title: const Text(
                                'Jalankan Hotkey Otomatis (Opsional)',
                                style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                              ),
                              subtitle: Text(
                                hotkeyTokens.isEmpty
                                    ? 'Tidak ada hotkey otomatis'
                                    : hotkeyTokens.join(' + '),
                                style: TextStyle(fontSize: 11.5, color: muted),
                              ),
                              value: showHotkeyPicker,
                              onChanged: (v) => setSheetState(() {
                                showHotkeyPicker = v;
                                if (!v) hotkeyTokens = [];
                              }),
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
                            _showSnack('Nama profile wajib diisi.');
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
                        label: Text(isNew ? 'Tambah Profile' : 'Simpan Profile'),
                      ),
                    ),
                  ],
                ),
              ),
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
      _showSnack(isNew ? '${saved.name} ditambahkan.' : '${saved.name} diperbarui.');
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
        _shortcuts = _applySavedShortcutOrder(fetched, _savedShortcutOrder);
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
        'sleep' => 'Sleep (Tidurkan PC)',
        'restart' => 'Restart PC',
        'shutdown' => delaySeconds > 0
            ? 'Shutdown dalam ${delaySeconds ~/ 60} menit'
            : 'Shutdown PC',
        _ => action,
      };
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('Konfirmasi $label'),
          content: Text('Yakin mau jalankan $label di PC sekarang?'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Batal'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Lanjut'),
            ),
          ],
        ),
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
      _showSnack('Gagal: $e');
    }
  }

  Future<void> _openShutdownTimerDialog() async {
    final chosenMinutes = await showSpringModalSheet<int>(
      context: context,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        final isGlass = UiStyleController.instance.isGlass;
        return GlassSurface(
          enableBlur: isGlass,
          blurSigma: 20,
          showShadow: false,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
          tintColor: isGlass
              ? theme.scaffoldBackgroundColor.withValues(alpha: 0.86)
              : theme.colorScheme.surface,
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Timer Shutdown',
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
                          child: Text('$mins menit'),
                        ),
                    ],
                  ),
                ],
              ),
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
      _showSnack(muted ? 'Mikrofon di-mute' : 'Mikrofon aktif');
    } catch (e) {
      _showSnack('Gagal toggle mic: $e');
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
      _showSnack('Gagal menjalankan ${shortcut.label}: $e');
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

    final created = await showSpringModalSheet<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final theme = Theme.of(ctx);
          final accent = theme.colorScheme.primary;
          final muted = theme.colorScheme.secondary;
          final isGlass = UiStyleController.instance.isGlass;
          return FractionallySizedBox(
            heightFactor: 0.86,
            child: GlassSurface(
              enableBlur: isGlass,
              blurSigma: 20,
              showShadow: false,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
              tintColor: isGlass
                  ? theme.scaffoldBackgroundColor.withValues(alpha: 0.86)
                  : theme.scaffoldBackgroundColor,
              child: Padding(
                padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
                child: Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
                      child: Row(
                        children: [
                          const Expanded(
                            child: Text(
                              'Tambah Shortcut',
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
                          onSelectionChanged: (s) => setSheetState(() => tabMode = s.first),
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
                                            _showSnack('Gagal menambah preset: $e');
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
                                    labelText: 'Nama Tombol (mis. Mute Meet)',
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
                                        label: Text('Kombinasi Tombol'),
                                      ),
                                      ButtonSegment(
                                        value: 'url',
                                        icon: Icon(Icons.link_rounded, size: 16),
                                        label: Text('Buka URL'),
                                      ),
                                    ],
                                    selected: {actionType},
                                    onSelectionChanged: (s) =>
                                        setSheetState(() => actionType = s.first),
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
                                    'Ikon tombol',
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
                                                  ? 'Pilih minimal 1 tombol dulu.'
                                                  : 'Isi URL terlebih dahulu.',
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
                                            _showSnack('Format tidak valid: $e');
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
                                  label: const Text('Simpan Shortcut'),
                                ),
                              ],
                            ),
                    ),
                  ],
                ),
              ),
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
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Hapus "${shortcut.label}"?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Batal'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Hapus'),
          ),
        ],
      ),
    );
    if (ok == true) {
      final backup = shortcut;
      await _deckService.deleteShortcut(shortcut.id);
      await _refreshDeckData();
      if (!mounted) return;
      showUndoBar(
        context,
        message: 'Shortcut "${backup.label}" dihapus',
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
    final bottomPad = math.max(114.0, MediaQuery.paddingOf(context).bottom + 28.0);

    if (!widget.connectionManager.isPaired) {
      return ListView(
        padding: EdgeInsets.fromLTRB(16, 16, 16, bottomPad),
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
                  'Hubungkan ke Windows PC',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.25,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  'Scan QR sekali pakai dari CoreDeck Agent di System Tray laptop untuk autentikasi aman.',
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
      onRefresh: () async {
        await widget.connectionManager.reconnect();
        if (widget.connectionManager.status.isOnline) {
          await _refreshDeckData();
        }
      },
      child: ListView(
        padding: EdgeInsets.fromLTRB(16, 12, 16, bottomPad),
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
                        _deckEditMode ? 'Selesai' : 'Edit',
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
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      child: Row(
                        children: [
                          Icon(Icons.drag_indicator_rounded, size: 16, color: accent),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Sembunyikan section atau seret shortcut untuk mengurutkan.',
                              style: TextStyle(
                                fontSize: 12,
                                color: theme.colorScheme.onSurface,
                                height: 1.35,
                              ),
                            ),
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
              highlightColor: const Color(0xFFF59E0B),
              child: ListTile(
                dense: true,
                leading: const Icon(Icons.timer_rounded, color: Color(0xFFF59E0B)),
                title: Text(
                  'Timer ${_powerStatus.action ?? "shutdown"} aktif',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  '~${(_powerStatus.remainingSeconds / 60).ceil()} menit tersisa',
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
                  child: const Text('Batal'),
                ),
              ),
            ),
          ],

          // =================================================================
          // TOP BENTO CLUSTER — iOS Control Center Asymmetric Grid
          // Left: Monitor Hero (2x2) | Right: Audio (2x1) + Touchpad / Mic (1x1 each)
          // =================================================================
          const SizedBox(height: 14),
          SizedBox(
            height: 158,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  flex: 10,
                  child: _BentoMonitorHeroTile(
                    accent: accent,
                    online: online,
                    onTap: _openSecondScreen,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  flex: 11,
                  child: Column(
                    children: [
                      Expanded(
                        child: widget.audioRoutingController != null
                            ? AnimatedBuilder(
                                animation: widget.audioRoutingController!,
                                builder: (_, __) {
                                  final routed = widget.audioRoutingController!.mode !=
                                      AudioRoutingMode.pc;
                                  return _BentoAudioTile(
                                    accent: accent,
                                    enabled: online,
                                    highlighted: routed,
                                    subtitle: routed
                                        ? widget.audioRoutingController!.mode.shortLabel
                                        : 'Mixer & Output',
                                    onTap: () => showAudioMixerSheet(
                                      context,
                                      _deckService,
                                      audioRoutingController:
                                          widget.audioRoutingController,
                                    ),
                                  );
                                },
                              )
                            : _BentoAudioTile(
                                accent: accent,
                                enabled: online,
                                subtitle: 'Mixer & Output',
                                onTap: () => showAudioMixerSheet(
                                  context,
                                  _deckService,
                                ),
                              ),
                      ),
                      const SizedBox(height: 12),
                      Expanded(
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Expanded(
                              child: _BentoSquareTile(
                                icon: Icons.touch_app_rounded,
                                label: 'Touchpad',
                                accent: accent,
                                enabled: online,
                                onTap: () => Navigator.of(context).push(
                                  MaterialPageRoute(
                                    builder: (_) =>
                                        TouchpadScreen(deckService: _deckService),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: _BentoSquareTile(
                                icon: _micMuted
                                    ? Icons.mic_off_rounded
                                    : Icons.mic_rounded,
                                label: _micMuted ? 'Muted' : 'Mic',
                                accent: _micMuted ? errorColor : accent,
                                highlighted: _micMuted,
                                enabled: online,
                                onTap: _toggleMicQuick,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),

          // =================================================================
          // Quick Power Capsule (compact part of top Bento cluster)
          // =================================================================
          if (_deckEditMode || !_isSectionHidden(_secRemotePower)) ...[
            if (_deckEditMode) ...[
              const SizedBox(height: 16),
              _DeckSectionHeader(
                title: 'Remote Power',
                editMode: _deckEditMode,
                hidden: _isSectionHidden(_secRemotePower),
                onToggleVisibility: () => _toggleSectionHidden(_secRemotePower),
              ),
            ],
            if (!_isSectionHidden(_secRemotePower)) ...[
              const SizedBox(height: 12),
              GlassSurface(
                enableBlur: false,
                borderRadius: BorderRadius.circular(22),
                padding: const EdgeInsets.all(6),
                child: Row(
                  children: [
                    _PowerTile(
                      icon: Icons.lock_outline_rounded,
                      label: 'Lock',
                      enabled: online,
                      onTap: () => _handlePowerAction('lock'),
                    ),
                    const SizedBox(width: 4),
                    _PowerTile(
                      icon: Icons.bedtime_outlined,
                      label: 'Sleep',
                      enabled: online,
                      onTap: () => _handlePowerAction('sleep', confirm: true),
                    ),
                    const SizedBox(width: 4),
                    _PowerTile(
                      icon: Icons.restart_alt_rounded,
                      label: 'Restart',
                      enabled: online,
                      onTap: () => _handlePowerAction('restart', confirm: true),
                    ),
                    const SizedBox(width: 4),
                    _PowerTile(
                      icon: Icons.power_settings_new_rounded,
                      label: 'Off',
                      danger: true,
                      enabled: online,
                      onTap: () => _handlePowerAction('shutdown', confirm: true),
                    ),
                    const SizedBox(width: 4),
                    _PowerTile(
                      icon: Icons.timer_outlined,
                      label: 'Timer',
                      enabled: online,
                      onTap: _openShutdownTimerDialog,
                    ),
                  ],
                ),
              ),
            ],
          ],

          // =================================================================
          // CENTERPIECE: Shortcut Pad (generous wallpaper breathing room)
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
                              'Tambah',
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
                        ? 'Belum ada shortcut. Tap Tambah untuk membuat tombol cepat.'
                        : 'Hubungkan ke PC untuk memuat Shortcut Pad.',
                    style: TextStyle(fontSize: 12.5, color: muted),
                  ),
                )
              else
                _ReorderableShortcutGrid(
                  shortcuts: _shortcuts,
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
                      tooltip: 'Atur Quick Profiles',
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
          // Lower Bento Utilities: Windows, Webcam, Phone-as-Mic
          // =================================================================
          if (_deckEditMode || !_isSectionHidden(_secQuickControls)) ...[
            const SizedBox(height: 24),
            _DeckSectionHeader(
              title: 'Kontrol Lainnya',
              editMode: _deckEditMode,
              hidden: _isSectionHidden(_secQuickControls),
              onToggleVisibility: () => _toggleSectionHidden(_secQuickControls),
            ),
            if (!_isSectionHidden(_secQuickControls)) ...[
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: _BentoFeatureTile(
                      icon: Icons.tab_rounded,
                      title: 'Windows',
                      subtitle: 'Kelola jendela',
                      accent: accent,
                      enabled: online,
                      onTap: () => showWindowManagerSheet(context, _deckService),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _BentoFeatureTile(
                      icon: Icons.videocam_outlined,
                      title: 'Webcam',
                      subtitle: 'Kamera HP ke PC',
                      accent: accent,
                      enabled: online,
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => PhoneWebcamScreen(
                            connectionManager: widget.connectionManager,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              if (widget.phoneMicController != null) ...[
                const SizedBox(height: 12),
                AnimatedBuilder(
                  animation: widget.phoneMicController!,
                  builder: (ctx, _) {
                    final mic = widget.phoneMicController!;
                    final active = mic.isActive;
                    return GlassSurface(
                      enableBlur: false,
                      borderRadius: BorderRadius.circular(20),
                      highlightColor: active ? accent : null,
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      child: Row(
                        children: [
                          Icon(
                            active ? Icons.mic_rounded : Icons.mic_none_rounded,
                            size: 20,
                            color: active ? accent : (online ? accent : muted),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'Phone-as-Mic',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                Text(
                                  active
                                      ? 'Aktif di ${mic.deviceName}'
                                      : 'Mic HP sebagai input laptop',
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
                          Switch(
                            value: active,
                            onChanged: (!online || mic.isConnecting)
                                ? null
                                : (_) async {
                                    HapticFeedback.mediumImpact();
                                    await mic.toggle();
                                    if (mic.error != null) _showSnack(mic.error!);
                                  },
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ],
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
              const SizedBox(height: 12),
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

          if (!_deckEditMode &&
              _isSectionHidden(_secRemotePower) &&
              _isSectionHidden(_secQuickProfiles) &&
              _isSectionHidden(_secGameStream) &&
              _isSectionHidden(_secQuickControls) &&
              _isSectionHidden(_secShortcutPad)) ...[
            const SizedBox(height: 20),
            GlassSurface(
              enableBlur: false,
              borderRadius: BorderRadius.circular(20),
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Semua section Deck disembunyikan.',
                      style: TextStyle(fontSize: 13, color: muted),
                    ),
                  ),
                  const SizedBox(width: 12),
                  FilledButton(
                    onPressed: _toggleDeckEditMode,
                    child: const Text('Edit Tata Letak'),
                  ),
                ],
              ),
            ),
          ],
        ],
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
                        'Ketuk modifier & tombol di bawah untuk menyusun kombinasi',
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
                tooltip: 'Hapus tombol terakhir',
                visualDensity: VisualDensity.compact,
                onPressed: widget.tokens.isEmpty ? null : _backspace,
                icon: const Icon(Icons.backspace_outlined, size: 18),
              ),
              IconButton(
                tooltip: 'Bersihkan semua',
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
                      onTap: () => _toggleModifier(mod.token),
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
                  onSelected: (_) => setState(() => _categoryIdx = i),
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
                    onTap: () => _tapKey(key.token),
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
  final VoidCallback onTap;

  const _PowerTile({
    required this.icon,
    required this.label,
    required this.enabled,
    this.danger = false,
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
    final radius = BorderRadius.circular(14);

    final bgColor = danger
        ? theme.colorScheme.error.withValues(alpha: enabled ? (isDark ? 0.14 : 0.10) : 0.04)
        : (isGlass
            ? Colors.white.withValues(alpha: isDark ? 0.045 : 0.56)
            : theme.scaffoldBackgroundColor);

    final borderColor = danger
        ? theme.colorScheme.error.withValues(alpha: enabled ? 0.30 : 0.10)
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
          padding: const EdgeInsets.symmetric(vertical: 11, horizontal: 4),
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: radius,
            border: Border.all(color: borderColor, width: 0.85),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 19,
                color: enabled && !danger ? accentColor : iconColor,
              ),
              const SizedBox(height: 5),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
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

/// Tall 2x2 iOS Control Center hero Bento tile for opening Monitor mode.
class _BentoMonitorHeroTile extends StatelessWidget {
  final Color accent;
  final bool online;
  final VoidCallback onTap;

  const _BentoMonitorHeroTile({
    required this.accent,
    required this.online,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final muted = theme.colorScheme.secondary;

    return TactilePress(
      enabled: online,
      onTap: onTap,
      pressedScale: 0.96,
      haptic: TactileHaptic.light,
      child: GlassSurface(
        enableBlur: false,
        borderRadius: BorderRadius.circular(24),
        highlightColor: online ? accent : null,
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: (online ? accent : muted)
                        .withValues(alpha: isDark ? 0.20 : 0.14),
                    borderRadius: BorderRadius.circular(13),
                    border: Border.all(
                      color: (online ? accent : muted)
                          .withValues(alpha: isDark ? 0.34 : 0.24),
                      width: 0.9,
                    ),
                  ),
                  child: Icon(
                    Icons.cast_connected_rounded,
                    size: 20,
                    color: online ? accent : muted,
                  ),
                ),
                const Spacer(),
                Icon(
                  Icons.north_east_rounded,
                  size: 16,
                  color: online
                      ? accent.withValues(alpha: 0.85)
                      : muted.withValues(alpha: 0.5),
                ),
              ],
            ),
            const Spacer(),
            Text(
              'Monitor',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.3,
                color: online ? theme.colorScheme.onSurface : muted,
              ),
            ),
            const SizedBox(height: 3),
            Text(
              online ? 'Layar & sentuh' : 'Offline',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                color: muted,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Top-right wide 2x1 Audio Mixer Bento tile inside the Control Center cluster.
class _BentoAudioTile extends StatelessWidget {
  final Color accent;
  final bool enabled;
  final bool highlighted;
  final String subtitle;
  final VoidCallback onTap;

  const _BentoAudioTile({
    required this.accent,
    required this.enabled,
    this.highlighted = false,
    required this.subtitle,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final muted = theme.colorScheme.secondary;

    return TactilePress(
      enabled: enabled,
      onTap: onTap,
      pressedScale: 0.96,
      haptic: TactileHaptic.selection,
      child: GlassSurface(
        enableBlur: false,
        borderRadius: BorderRadius.circular(20),
        highlightColor: highlighted ? accent : null,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: (enabled ? accent : muted)
                    .withValues(alpha: highlighted ? 0.24 : (isDark ? 0.16 : 0.12)),
                borderRadius: BorderRadius.circular(11),
              ),
              child: Icon(
                Icons.graphic_eq_rounded,
                size: 18,
                color: enabled ? accent : muted,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Audio',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: highlighted
                          ? accent
                          : (enabled ? theme.colorScheme.onSurface : muted),
                    ),
                  ),
                  const SizedBox(height: 1),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: muted),
                  ),
                ],
              ),
            ),
            Icon(
              Icons.chevron_right_rounded,
              size: 17,
              color: muted.withValues(alpha: 0.65),
            ),
          ],
        ),
      ),
    );
  }
}

/// Compact 1x1 square Bento button inside the top cluster (Touchpad / Mic).
class _BentoSquareTile extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color accent;
  final bool enabled;
  final bool highlighted;
  final VoidCallback onTap;

  const _BentoSquareTile({
    required this.icon,
    required this.label,
    required this.accent,
    required this.enabled,
    this.highlighted = false,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final muted = theme.colorScheme.secondary;

    return TactilePress(
      enabled: enabled,
      onTap: onTap,
      pressedScale: 0.94,
      haptic: TactileHaptic.selection,
      child: GlassSurface(
        enableBlur: false,
        borderRadius: BorderRadius.circular(20),
        highlightColor: highlighted ? accent : null,
        tintColor: highlighted
            ? accent.withValues(alpha: isDark ? 0.18 : 0.12)
            : null,
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 20,
              color: enabled ? accent : muted,
            ),
            const SizedBox(height: 4),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: highlighted
                    ? accent
                    : (enabled ? theme.colorScheme.onSurface : muted),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Lower Bento utility card (Windows / Webcam) — crisp TactilePress, zero BackdropFilter.
class _BentoFeatureTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final Color accent;
  final bool enabled;
  final VoidCallback onTap;

  const _BentoFeatureTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.accent,
    required this.enabled,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return TactilePress(
      enabled: enabled,
      onTap: onTap,
      pressedScale: 0.96,
      haptic: TactileHaptic.selection,
      child: GlassSurface(
        enableBlur: false,
        borderRadius: BorderRadius.circular(20),
        padding: const EdgeInsets.all(13),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: (enabled ? accent : theme.colorScheme.secondary)
                        .withValues(alpha: isDark ? 0.15 : 0.11),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Icon(
                    icon,
                    size: 18,
                    color: enabled ? accent : theme.colorScheme.secondary,
                  ),
                ),
                const Spacer(),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: theme.colorScheme.secondary.withValues(alpha: 0.65),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, color: theme.colorScheme.secondary),
            ),
          ],
        ),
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

/// Android-launcher style 3-column shortcut grid:
/// - In Edit mode: drag any shortcut and all neighboring tiles smoothly glide into place via
///   direct-child AnimatedPositioned.
/// - In Normal mode: ONLY hold-type shortcuts (`Alt+Tab` hold+slide) use [LiquidHoldButton];
///   all regular tap shortcuts use crisp [TactilePress] for instant feedback & 0% liquid overhead.
class _ReorderableShortcutGrid extends StatelessWidget {
  final List<DeckShortcut> shortcuts;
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
  final ValueChanged<double> onStartAltTab;
  final ValueChanged<double> onUpdateAltTab;
  final VoidCallback onEndAltTab;
  final void Function(String draggedId, String targetId) onReorderLive;
  final VoidCallback onReorderDone;

  const _ReorderableShortcutGrid({
    required this.shortcuts,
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
    required this.onStartAltTab,
    required this.onUpdateAltTab,
    required this.onEndAltTab,
    required this.onReorderLive,
    required this.onReorderDone,
  });

  static const int _columns = 3;
  static const double _gap = 12.0;
  static const double _aspectRatio = 1.05;

  Widget _buildTileVisual(
    BuildContext context,
    DeckShortcut sc, {
    required bool altTab,
    required bool isDraggingFeedback,
  }) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final isGlass = UiStyleController.instance.isGlass;
    final highlightAltTab = online && altTab && !editMode && altTabHoldActive;
    final radius = BorderRadius.circular(20);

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
          Padding(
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
                    altTabHoldActive ? 'Geser kiri / kanan' : 'Tahan & geser',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 9.5, color: accent),
                  ),
                ],
              ],
            ),
          ),
          if (editMode && !isDraggingFeedback) ...[
            Positioned(
              top: 6,
              left: 6,
              child: Icon(
                Icons.drag_indicator_rounded,
                size: 14,
                color: muted.withValues(alpha: 0.75),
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
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final tileW = (constraints.maxWidth - _gap * (_columns - 1)) / _columns;
        final tileH = tileW / _aspectRatio;
        final rows = (shortcuts.length / _columns).ceil();
        final totalH = rows * tileH + (rows > 0 ? (rows - 1) * _gap : 0);

        return SizedBox(
          width: constraints.maxWidth,
          height: totalH,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              for (int i = 0; i < shortcuts.length; i++)
                AnimatedPositioned(
                  key: ValueKey(shortcuts[i].id),
                  duration: const Duration(milliseconds: 220),
                  curve: const Cubic(0.23, 1.0, 0.32, 1.0),
                  left: (i % _columns) * (tileW + _gap),
                  top: (i ~/ _columns) * (tileH + _gap),
                  width: tileW,
                  height: tileH,
                  child: _WiggleTile(
                    active: editMode,
                    seed: i,
                    child: _buildSlotChild(context, shortcuts[i], tileW, tileH),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildSlotChild(
    BuildContext context,
    DeckShortcut sc,
    double tileW,
    double tileH,
  ) {
    final altTab = isAltTab(sc);

    if (editMode) {
      return DragTarget<String>(
        onWillAcceptWithDetails: (details) {
          if (details.data != sc.id) {
            onReorderLive(details.data, sc.id);
          }
          return true;
        },
        builder: (context, candidateData, rejectedData) {
          return Draggable<String>(
            data: sc.id,
            onDragStarted: () => HapticFeedback.lightImpact(),
            onDragEnd: (_) => onReorderDone(),
            onDraggableCanceled: (_, __) => onReorderDone(),
            feedback: Material(
              color: Colors.transparent,
              child: Transform.scale(
                scale: 1.06,
                child: SizedBox(
                  width: tileW,
                  height: tileH,
                  child: _buildTileVisual(
                    context,
                    sc,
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
                altTab: altTab,
                isDraggingFeedback: false,
              ),
            ),
            child: _buildTileVisual(
              context,
              sc,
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
