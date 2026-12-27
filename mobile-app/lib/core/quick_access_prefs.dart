import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum QuickAccessActionId {
  touchpad,
  micMute,
  screenshot,
  windows,
  lockPc,
  audioMixer,
  secondScreen,
  playPause,
}

class QuickAccessActionMeta {
  final QuickAccessActionId id;
  final String label;
  final String shortLabel;
  final IconData icon;

  const QuickAccessActionMeta({
    required this.id,
    required this.label,
    required this.shortLabel,
    required this.icon,
  });
}

const List<QuickAccessActionMeta> allQuickAccessActions = [
  QuickAccessActionMeta(
    id: QuickAccessActionId.touchpad,
    label: 'Cursor / Touchpad',
    shortLabel: 'Cursor',
    icon: Icons.touch_app_rounded,
  ),
  QuickAccessActionMeta(
    id: QuickAccessActionId.micMute,
    label: 'Mute / Unmute Mic',
    shortLabel: 'Mic',
    icon: Icons.mic_off_rounded,
  ),
  QuickAccessActionMeta(
    id: QuickAccessActionId.screenshot,
    label: '1-Tap Screenshot PC',
    shortLabel: 'Screen',
    icon: Icons.screenshot_monitor_rounded,
  ),
  QuickAccessActionMeta(
    id: QuickAccessActionId.windows,
    label: 'Window Manager (Alt+Tab)',
    shortLabel: 'Windows',
    icon: Icons.tab_rounded,
  ),
  QuickAccessActionMeta(
    id: QuickAccessActionId.lockPc,
    label: 'Lock Windows PC',
    shortLabel: 'Lock',
    icon: Icons.lock_outline_rounded,
  ),
  QuickAccessActionMeta(
    id: QuickAccessActionId.audioMixer,
    label: 'Audio Mixer & Output',
    shortLabel: 'Audio',
    icon: Icons.graphic_eq_rounded,
  ),
  QuickAccessActionMeta(
    id: QuickAccessActionId.secondScreen,
    label: '2nd Monitor + Touch',
    shortLabel: '2nd Scr',
    icon: Icons.cast_connected_rounded,
  ),
  QuickAccessActionMeta(
    id: QuickAccessActionId.playPause,
    label: 'Media Play / Pause',
    shortLabel: 'Play',
    icon: Icons.play_arrow_rounded,
  ),
];

const List<QuickAccessActionId> defaultQuickAccessActions = [
  QuickAccessActionId.touchpad,
  QuickAccessActionId.micMute,
  QuickAccessActionId.screenshot,
  QuickAccessActionId.windows,
  QuickAccessActionId.lockPc,
];

QuickAccessActionMeta quickAccessMetaFor(QuickAccessActionId id) {
  return allQuickAccessActions.firstWhere((m) => m.id == id);
}

class QuickAccessController extends ChangeNotifier {
  static const _prefEnabledKey = 'coredeck_qa_enabled_v1';
  static const _prefActionsKey = 'coredeck_qa_actions_v1';
  static const _prefPosXKey = 'coredeck_qa_pos_x_v1';
  static const _prefPosYKey = 'coredeck_qa_pos_y_v1';

  bool _enabled = true;
  List<QuickAccessActionId> _actions = List.of(defaultQuickAccessActions);
  double _normX = 1.0; // 0.0 = left edge, 1.0 = right edge
  double _normY = 1.0; // Default: bottom-right right above floating pill navbar

  bool get enabled => _enabled;
  List<QuickAccessActionId> get actions => List.unmodifiable(_actions);
  double get normX => _normX;
  double get normY => _normY;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _enabled = prefs.getBool(_prefEnabledKey) ?? true;
    _normX = (prefs.getDouble(_prefPosXKey) ?? 1.0).clamp(0.0, 1.0);
    _normY = (prefs.getDouble(_prefPosYKey) ?? 1.0).clamp(0.0, 1.0);

    final savedNames = prefs.getStringList(_prefActionsKey);
    if (savedNames != null && savedNames.isNotEmpty) {
      final parsed = <QuickAccessActionId>[];
      for (final name in savedNames) {
        for (final val in QuickAccessActionId.values) {
          if (val.name == name) {
            parsed.add(val);
            break;
          }
        }
      }
      if (parsed.isNotEmpty) {
        _actions = parsed;
      }
    }
    notifyListeners();
  }

  Future<void> setEnabled(bool value) async {
    _enabled = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefEnabledKey, value);
  }

  Future<void> toggleAction(QuickAccessActionId id, bool include) async {
    final next = List<QuickAccessActionId>.of(_actions);
    if (include) {
      if (!next.contains(id)) next.add(id);
    } else {
      if (next.length <= 1) return; // Keep at least 1 action active
      next.remove(id);
    }
    _actions = next;
    notifyListeners();

    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_prefActionsKey, _actions.map((e) => e.name).toList());
  }

  Future<void> moveAction(QuickAccessActionId id, int delta) async {
    final idx = _actions.indexOf(id);
    if (idx < 0) return;
    final target = idx + delta;
    if (target < 0 || target >= _actions.length) return;
    final next = List<QuickAccessActionId>.of(_actions);
    final item = next.removeAt(idx);
    next.insert(target, item);
    _actions = next;
    notifyListeners();

    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_prefActionsKey, _actions.map((e) => e.name).toList());
  }

  Future<void> reorderActions(int oldIndex, int newIndex) async {
    if (oldIndex < 0 || oldIndex >= _actions.length) return;
    var target = newIndex;
    if (target > oldIndex) target -= 1;
    if (target < 0 || target >= _actions.length || target == oldIndex) return;
    final next = List<QuickAccessActionId>.of(_actions);
    final item = next.removeAt(oldIndex);
    next.insert(target, item);
    _actions = next;
    notifyListeners();

    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_prefActionsKey, _actions.map((e) => e.name).toList());
  }

  Future<void> setNormalizedPosition(double x, double y) async {
    _normX = x.clamp(0.0, 1.0);
    _normY = y.clamp(0.0, 1.0);
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefPosXKey, _normX);
    await prefs.setDouble(_prefPosYKey, _normY);
  }

  Future<void> resetPosition() => setNormalizedPosition(1.0, 1.0);
}
