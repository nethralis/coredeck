import 'dart:ui' show Offset;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum MonitorIconStyle { plain, glassOutline, solidPill }

/// Shared preferences & live ChangeNotifier for auto-hidden edge tabs,
/// Monitor Mode HUD elements, icon styles, and custom drag-mapped positions.
class AutoHideTabController extends ChangeNotifier {
  static const _prefHeightKey = 'coredeck_autohide_tab_height_v1';
  static const _prefWidthKey = 'coredeck_autohide_tab_width_v1';
  static const _prefOpacityKey = 'coredeck_autohide_tab_opacity_v1';

  static const _prefOrbOpacityKey = 'coredeck_orb_opacity_v1';
  static const _prefOrbSizeKey = 'coredeck_orb_size_v1';
  static const _prefExitBtnSizeKey = 'coredeck_exit_btn_size_v1';
  static const _prefExitBtnOpacityKey = 'coredeck_exit_btn_opacity_v1';
  static const _prefExitIconStyleKey = 'coredeck_exit_icon_style_v1';
  static const _prefToolbarIconStyleKey = 'coredeck_toolbar_icon_style_v1';
  static const _prefShowLatencyBadgeKey = 'coredeck_show_latency_badge_v1';

  static const _prefToolbarNormXKey = 'coredeck_toolbar_norm_x_v1';
  static const _prefToolbarNormYKey = 'coredeck_toolbar_norm_y_v1';
  static const _prefExitNormXKey = 'coredeck_exit_norm_x_v1';
  static const _prefExitNormYKey = 'coredeck_exit_norm_y_v1';
  static const _prefLatencyNormXKey = 'coredeck_latency_norm_x_v1';
  static const _prefLatencyNormYKey = 'coredeck_latency_norm_y_v1';
  static const _prefOrbNormXKey = 'coredeck_orb_norm_x_v1';
  static const _prefOrbNormYKey = 'coredeck_orb_norm_y_v1';

  static const double minHeight = 36.0;
  static const double maxHeight = 72.0;
  static const double defaultHeight = 54.0;

  static const double minWidth = 8.0;
  static const double maxWidth = 16.0;
  static const double defaultWidth = 12.0;

  static const double minOpacity = 0.25;
  static const double maxOpacity = 1.0;
  static const double defaultOpacity = 0.62;

  static const double minOrbOpacity = 0.25;
  static const double maxOrbOpacity = 1.0;
  static const double defaultOrbOpacity = 0.92;

  static const double minOrbSize = 40.0;
  static const double maxOrbSize = 68.0;
  static const double defaultOrbSize = 52.0;

  static const double minExitBtnSize = 28.0;
  static const double maxExitBtnSize = 48.0;
  static const double defaultExitBtnSize = 34.0;

  static const double minExitBtnOpacity = 0.25;
  static const double maxExitBtnOpacity = 1.0;
  static const double defaultExitBtnOpacity = 0.85;

  static const MonitorIconStyle defaultExitIconStyle =
      MonitorIconStyle.glassOutline;
  static const MonitorIconStyle defaultToolbarIconStyle =
      MonitorIconStyle.glassOutline;
  static const bool defaultShowLatencyBadge = true;

  static const Offset defaultToolbarNormPos = Offset(0.02, 0.03);
  static const Offset defaultExitNormPos = Offset(0.96, 0.04);
  static const Offset defaultLatencyNormPos = Offset(0.02, 0.94);

  static final AutoHideTabController instance = AutoHideTabController._();

  AutoHideTabController._();

  double _height = defaultHeight;
  double _width = defaultWidth;
  double _opacity = defaultOpacity;

  double _orbOpacity = defaultOrbOpacity;
  double _orbSize = defaultOrbSize;
  double _exitBtnSize = defaultExitBtnSize;
  double _exitBtnOpacity = defaultExitBtnOpacity;
  MonitorIconStyle _exitIconStyle = defaultExitIconStyle;
  MonitorIconStyle _toolbarIconStyle = defaultToolbarIconStyle;
  bool _showLatencyBadge = defaultShowLatencyBadge;

  Offset _customToolbarNormPos = defaultToolbarNormPos;
  Offset _customExitNormPos = defaultExitNormPos;
  Offset _customLatencyNormPos = defaultLatencyNormPos;
  Offset? _customOrbNormPos;

  bool _loaded = false;

  double get height => _height;
  double get width => _width;
  double get opacity => _opacity;

  double get orbOpacity => _orbOpacity;
  double get orbSize => _orbSize;
  double get exitBtnSize => _exitBtnSize;
  double get exitBtnOpacity => _exitBtnOpacity;
  MonitorIconStyle get exitIconStyle => _exitIconStyle;
  MonitorIconStyle get toolbarIconStyle => _toolbarIconStyle;
  bool get showLatencyBadge => _showLatencyBadge;

  Offset get customToolbarNormPos => _customToolbarNormPos;
  Offset get customExitNormPos => _customExitNormPos;
  Offset get customLatencyNormPos => _customLatencyNormPos;
  Offset? get customOrbNormPos => _customOrbNormPos;

  bool get isLoaded => _loaded;

  static MonitorIconStyle _decodeStyle(
    String? raw,
    MonitorIconStyle fallback,
  ) {
    if (raw == null) return fallback;
    for (final style in MonitorIconStyle.values) {
      if (style.name == raw) return style;
    }
    return fallback;
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _height = (prefs.getDouble(_prefHeightKey) ?? defaultHeight)
        .clamp(minHeight, maxHeight);
    _width = (prefs.getDouble(_prefWidthKey) ?? defaultWidth)
        .clamp(minWidth, maxWidth);
    _opacity = (prefs.getDouble(_prefOpacityKey) ?? defaultOpacity)
        .clamp(minOpacity, maxOpacity);

    _orbOpacity = (prefs.getDouble(_prefOrbOpacityKey) ?? defaultOrbOpacity)
        .clamp(minOrbOpacity, maxOrbOpacity);
    _orbSize = (prefs.getDouble(_prefOrbSizeKey) ?? defaultOrbSize)
        .clamp(minOrbSize, maxOrbSize);
    _exitBtnSize = (prefs.getDouble(_prefExitBtnSizeKey) ?? defaultExitBtnSize)
        .clamp(minExitBtnSize, maxExitBtnSize);
    _exitBtnOpacity =
        (prefs.getDouble(_prefExitBtnOpacityKey) ?? defaultExitBtnOpacity)
            .clamp(minExitBtnOpacity, maxExitBtnOpacity);
    _exitIconStyle = _decodeStyle(
      prefs.getString(_prefExitIconStyleKey),
      defaultExitIconStyle,
    );
    _toolbarIconStyle = _decodeStyle(
      prefs.getString(_prefToolbarIconStyleKey),
      defaultToolbarIconStyle,
    );
    _showLatencyBadge =
        prefs.getBool(_prefShowLatencyBadgeKey) ?? defaultShowLatencyBadge;

    _customToolbarNormPos = Offset(
      (prefs.getDouble(_prefToolbarNormXKey) ?? defaultToolbarNormPos.dx)
          .clamp(0.0, 1.0),
      (prefs.getDouble(_prefToolbarNormYKey) ?? defaultToolbarNormPos.dy)
          .clamp(0.0, 1.0),
    );
    _customExitNormPos = Offset(
      (prefs.getDouble(_prefExitNormXKey) ?? defaultExitNormPos.dx)
          .clamp(0.0, 1.0),
      (prefs.getDouble(_prefExitNormYKey) ?? defaultExitNormPos.dy)
          .clamp(0.0, 1.0),
    );
    _customLatencyNormPos = Offset(
      (prefs.getDouble(_prefLatencyNormXKey) ?? defaultLatencyNormPos.dx)
          .clamp(0.0, 1.0),
      (prefs.getDouble(_prefLatencyNormYKey) ?? defaultLatencyNormPos.dy)
          .clamp(0.0, 1.0),
    );

    final orbX = prefs.getDouble(_prefOrbNormXKey);
    final orbY = prefs.getDouble(_prefOrbNormYKey);
    if (orbX != null && orbY != null) {
      _customOrbNormPos = Offset(orbX.clamp(0.0, 1.0), orbY.clamp(0.0, 1.0));
    } else {
      _customOrbNormPos = null;
    }

    _loaded = true;
    notifyListeners();
  }

  Future<void> setHeight(double value) async {
    final next = value.clamp(minHeight, maxHeight);
    if ((next - _height).abs() < 0.05) return;
    _height = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefHeightKey, next);
  }

  Future<void> setWidth(double value) async {
    final next = value.clamp(minWidth, maxWidth);
    if ((next - _width).abs() < 0.05) return;
    _width = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefWidthKey, next);
  }

  Future<void> setOpacity(double value) async {
    final next = value.clamp(minOpacity, maxOpacity);
    if ((next - _opacity).abs() < 0.005) return;
    _opacity = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefOpacityKey, next);
  }

  Future<void> setOrbOpacity(double value) async {
    final next = value.clamp(minOrbOpacity, maxOrbOpacity);
    if ((next - _orbOpacity).abs() < 0.005) return;
    _orbOpacity = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefOrbOpacityKey, next);
  }

  Future<void> setOrbSize(double value) async {
    final next = value.clamp(minOrbSize, maxOrbSize);
    if ((next - _orbSize).abs() < 0.05) return;
    _orbSize = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefOrbSizeKey, next);
  }

  Future<void> setExitBtnSize(double value) async {
    final next = value.clamp(minExitBtnSize, maxExitBtnSize);
    if ((next - _exitBtnSize).abs() < 0.05) return;
    _exitBtnSize = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefExitBtnSizeKey, next);
  }

  Future<void> setExitBtnOpacity(double value) async {
    final next = value.clamp(minExitBtnOpacity, maxExitBtnOpacity);
    if ((next - _exitBtnOpacity).abs() < 0.005) return;
    _exitBtnOpacity = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefExitBtnOpacityKey, next);
  }

  Future<void> setExitIconStyle(MonitorIconStyle style) async {
    if (_exitIconStyle == style) return;
    _exitIconStyle = style;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefExitIconStyleKey, style.name);
  }

  Future<void> setToolbarIconStyle(MonitorIconStyle style) async {
    if (_toolbarIconStyle == style) return;
    _toolbarIconStyle = style;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefToolbarIconStyleKey, style.name);
  }

  Future<void> setShowLatencyBadge(bool value) async {
    if (_showLatencyBadge == value) return;
    _showLatencyBadge = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefShowLatencyBadgeKey, value);
  }

  Future<void> setCustomToolbarNormPos(Offset value) async {
    final next = Offset(value.dx.clamp(0.0, 1.0), value.dy.clamp(0.0, 1.0));
    if ((next - _customToolbarNormPos).distance < 0.0005) return;
    _customToolbarNormPos = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefToolbarNormXKey, next.dx);
    await prefs.setDouble(_prefToolbarNormYKey, next.dy);
  }

  Future<void> setCustomExitNormPos(Offset value) async {
    final next = Offset(value.dx.clamp(0.0, 1.0), value.dy.clamp(0.0, 1.0));
    if ((next - _customExitNormPos).distance < 0.0005) return;
    _customExitNormPos = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefExitNormXKey, next.dx);
    await prefs.setDouble(_prefExitNormYKey, next.dy);
  }

  Future<void> setCustomLatencyNormPos(Offset value) async {
    final next = Offset(value.dx.clamp(0.0, 1.0), value.dy.clamp(0.0, 1.0));
    if ((next - _customLatencyNormPos).distance < 0.0005) return;
    _customLatencyNormPos = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefLatencyNormXKey, next.dx);
    await prefs.setDouble(_prefLatencyNormYKey, next.dy);
  }

  Future<void> setCustomOrbNormPos(Offset? value) async {
    final next = value == null
        ? null
        : Offset(value.dx.clamp(0.0, 1.0), value.dy.clamp(0.0, 1.0));
    if (_customOrbNormPos == next) return;
    if (_customOrbNormPos != null &&
        next != null &&
        (next - _customOrbNormPos!).distance < 0.0005) {
      return;
    }
    _customOrbNormPos = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    if (next == null) {
      await prefs.remove(_prefOrbNormXKey);
      await prefs.remove(_prefOrbNormYKey);
    } else {
      await prefs.setDouble(_prefOrbNormXKey, next.dx);
      await prefs.setDouble(_prefOrbNormYKey, next.dy);
    }
  }

  Future<void> resetPositions() async {
    _customToolbarNormPos = defaultToolbarNormPos;
    _customExitNormPos = defaultExitNormPos;
    _customLatencyNormPos = defaultLatencyNormPos;
    _customOrbNormPos = null;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefToolbarNormXKey, defaultToolbarNormPos.dx);
    await prefs.setDouble(_prefToolbarNormYKey, defaultToolbarNormPos.dy);
    await prefs.setDouble(_prefExitNormXKey, defaultExitNormPos.dx);
    await prefs.setDouble(_prefExitNormYKey, defaultExitNormPos.dy);
    await prefs.setDouble(_prefLatencyNormXKey, defaultLatencyNormPos.dx);
    await prefs.setDouble(_prefLatencyNormYKey, defaultLatencyNormPos.dy);
    await prefs.remove(_prefOrbNormXKey);
    await prefs.remove(_prefOrbNormYKey);
  }

  Future<void> resetDefaults() async {
    _height = defaultHeight;
    _width = defaultWidth;
    _opacity = defaultOpacity;
    _orbOpacity = defaultOrbOpacity;
    _orbSize = defaultOrbSize;
    _exitBtnSize = defaultExitBtnSize;
    _exitBtnOpacity = defaultExitBtnOpacity;
    _exitIconStyle = defaultExitIconStyle;
    _toolbarIconStyle = defaultToolbarIconStyle;
    _showLatencyBadge = defaultShowLatencyBadge;
    _customToolbarNormPos = defaultToolbarNormPos;
    _customExitNormPos = defaultExitNormPos;
    _customLatencyNormPos = defaultLatencyNormPos;
    _customOrbNormPos = null;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefHeightKey, defaultHeight);
    await prefs.setDouble(_prefWidthKey, defaultWidth);
    await prefs.setDouble(_prefOpacityKey, defaultOpacity);
    await prefs.setDouble(_prefOrbOpacityKey, defaultOrbOpacity);
    await prefs.setDouble(_prefOrbSizeKey, defaultOrbSize);
    await prefs.setDouble(_prefExitBtnSizeKey, defaultExitBtnSize);
    await prefs.setDouble(_prefExitBtnOpacityKey, defaultExitBtnOpacity);
    await prefs.setString(_prefExitIconStyleKey, defaultExitIconStyle.name);
    await prefs.setString(
      _prefToolbarIconStyleKey,
      defaultToolbarIconStyle.name,
    );
    await prefs.setBool(_prefShowLatencyBadgeKey, defaultShowLatencyBadge);
    await prefs.setDouble(_prefToolbarNormXKey, defaultToolbarNormPos.dx);
    await prefs.setDouble(_prefToolbarNormYKey, defaultToolbarNormPos.dy);
    await prefs.setDouble(_prefExitNormXKey, defaultExitNormPos.dx);
    await prefs.setDouble(_prefExitNormYKey, defaultExitNormPos.dy);
    await prefs.setDouble(_prefLatencyNormXKey, defaultLatencyNormPos.dx);
    await prefs.setDouble(_prefLatencyNormYKey, defaultLatencyNormPos.dy);
    await prefs.remove(_prefOrbNormXKey);
    await prefs.remove(_prefOrbNormYKey);
  }
}
