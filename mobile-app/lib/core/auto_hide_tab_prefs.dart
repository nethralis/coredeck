import 'dart:ui' show Offset;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum MonitorIconStyle { plain, glassOutline, solidPill }

/// Alias for readability in Monitor UI customizer modules.
typedef MonitorUiPrefs = AutoHideTabController;

/// Shared preferences & live ChangeNotifier for auto-hidden edge tabs,
/// Monitor Mode HUD elements, icon styles, scales, opacities, and custom
/// drag-mapped positions.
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
  static const _prefShowVideoLatencyKey = 'coredeck_show_video_latency_v1';
  static const _prefAutoHideCursorKey = 'coredeck_monitor_auto_hide_cursor_v1';

  // CoreDeck v0.21.0 Gaming & Remote Play preferences
  static const _prefGamepadModeKey = 'coredeck_gaming_gamepad_mode_v1';
  static const _prefRumbleEnabledKey = 'coredeck_gaming_rumble_enabled_v1';
  static const _prefGyroAimModeKey = 'coredeck_gaming_gyro_mode_v1';
  static const _prefGyroSensitivityKey = 'coredeck_gaming_gyro_sens_v1';
  static const _prefGyroInvertXKey = 'coredeck_gaming_gyro_invert_x_v1';
  static const _prefGyroInvertYKey = 'coredeck_gaming_gyro_invert_y_v1';
  static const _prefGyroDeadzoneKey = 'coredeck_gaming_gyro_deadzone_v1';
  static const _prefShowMiniLiveHudKey = 'coredeck_gaming_mini_live_hud_v1';
  static const _prefAutoPauseOnGameKey = 'coredeck_gaming_auto_pause_game_v1';
  static const _prefVirtualGamepadEnabledKey = 'coredeck_gaming_virtual_gamepad_v1';
  static const _prefVirtualGamepadPresetKey = 'coredeck_gaming_virtual_gamepad_preset_v1';

  // CoreDeck v0.22.0 Monitor Resolution & Full Default VPad Mode
  static const _prefMonitorResolutionKey = 'coredeck_monitor_resolution_v1';
  static const _prefDefaultFullVpadModeKey = 'coredeck_gaming_vpad_default_full_v1';

  static const _prefToolbarNormXKey = 'coredeck_toolbar_norm_x_v1';
  static const _prefToolbarNormYKey = 'coredeck_toolbar_norm_y_v1';
  static const _prefToolbarScaleKey = 'coredeck_toolbar_scale_v1';
  static const _prefToolbarOpacityKey = 'coredeck_toolbar_opacity_v1';

  static const _prefExitNormXKey = 'coredeck_exit_norm_x_v1';
  static const _prefExitNormYKey = 'coredeck_exit_norm_y_v1';

  static const _prefLatencyNormXKey = 'coredeck_latency_norm_x_v1';
  static const _prefLatencyNormYKey = 'coredeck_latency_norm_y_v1';
  static const _prefLatencyScaleKey = 'coredeck_latency_scale_v1';
  static const _prefLatencyOpacityKey = 'coredeck_latency_opacity_v1';

  static const _prefOrbNormXKey = 'coredeck_orb_norm_x_v1';
  static const _prefOrbNormYKey = 'coredeck_orb_norm_y_v1';

  static const _prefRightBarNormYKey = 'coredeck_right_bar_norm_y_v1';
  static const _prefRightBarScaleKey = 'coredeck_right_bar_scale_v1';
  static const _prefRightBarOpacityKey = 'coredeck_right_bar_opacity_v1';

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
  static const double maxOrbSize = 84.0;
  static const double defaultOrbSize = 58.0;

  static const double minExitBtnSize = 28.0;
  static const double maxExitBtnSize = 48.0;
  static const double defaultExitBtnSize = 32.0;

  static const double minExitBtnOpacity = 0.25;
  static const double maxExitBtnOpacity = 1.0;
  static const double defaultExitBtnOpacity = 0.85;

  static const double minRightBarNormY = 0.22;
  static const double maxRightBarNormY = 0.78;
  static const double defaultRightBarNormY = 0.50;

  static const double minRightBarScale = 0.75;
  static const double maxRightBarScale = 1.35;
  static const double defaultRightBarScale = 1.0;

  static const double minRightBarOpacity = 0.25;
  static const double maxRightBarOpacity = 1.0;
  static const double defaultRightBarOpacity = 0.92;

  static const double minLatencyScale = 0.75;
  static const double maxLatencyScale = 1.35;
  static const double defaultLatencyScale = 1.0;

  static const double minLatencyOpacity = 0.25;
  static const double maxLatencyOpacity = 1.0;
  static const double defaultLatencyOpacity = 0.84;

  static const double minToolbarScale = 0.80;
  static const double maxToolbarScale = 1.25;
  static const double defaultToolbarScale = 1.0;

  static const double minToolbarOpacity = 0.35;
  static const double maxToolbarOpacity = 1.0;
  static const double defaultToolbarOpacity = 0.94;

  static const MonitorIconStyle defaultExitIconStyle =
      MonitorIconStyle.glassOutline;
  static const MonitorIconStyle defaultToolbarIconStyle =
      MonitorIconStyle.glassOutline;
  static const bool defaultShowLatencyBadge = true;
  static const bool defaultShowVideoLatency = false;
  static const bool defaultAutoHideCursor = true;

  static const String defaultGamepadMode = 'auto';
  static const bool defaultRumbleEnabled = true;
  static const String defaultGyroAimMode = 'off';
  static const double minGyroSensitivity = 0.25;
  static const double maxGyroSensitivity = 3.0;
  static const double defaultGyroSensitivity = 1.0;
  static const bool defaultGyroInvertX = false;
  static const bool defaultGyroInvertY = false;
  static const double minGyroDeadzone = 0.0;
  static const double maxGyroDeadzone = 0.15;
  static const double defaultGyroDeadzone = 0.02;
  static const bool defaultShowMiniLiveHud = false; // Strictly D3cold-safe when OFF!
  static const bool defaultAutoPauseOnGame = false;
  static const bool defaultVirtualGamepadEnabled = false;
  static const String defaultVirtualGamepadPreset = 'xbox';
  static const String defaultMonitorResolution = '900p';
  static const List<String> monitorResolutionOptions = <String>[
    '480p',
    '720p',
    '900p',
    '1080p',
  ];
  static const bool defaultDefaultFullVpadMode = true;

  static const Offset defaultToolbarNormPos = Offset(0.02, 0.03);
  // Top-right black bar, safe from Xiaomi 15T curved corner.
  static const Offset defaultExitNormPos = Offset(0.975, 0.0);
  // Bottom-left black bar, nudged UP away from curved corner.
  static const Offset defaultLatencyNormPos = Offset(0.015, 1.0);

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
  bool _showVideoLatency = defaultShowVideoLatency;
  bool _autoHideCursor = defaultAutoHideCursor;

  String _gamepadMode = defaultGamepadMode;
  bool _rumbleEnabled = defaultRumbleEnabled;
  String _gyroAimMode = defaultGyroAimMode;
  double _gyroSensitivity = defaultGyroSensitivity;
  bool _gyroInvertX = defaultGyroInvertX;
  bool _gyroInvertY = defaultGyroInvertY;
  double _gyroDeadzone = defaultGyroDeadzone;
  bool _showMiniLiveHud = defaultShowMiniLiveHud;
  bool _autoPauseOnGame = defaultAutoPauseOnGame;
  bool _virtualGamepadEnabled = defaultVirtualGamepadEnabled;
  String _virtualGamepadPreset = defaultVirtualGamepadPreset;
  String _monitorResolution = defaultMonitorResolution;
  bool _defaultFullVpadMode = defaultDefaultFullVpadMode;

  double _rightBarNormY = defaultRightBarNormY;
  double _rightBarScale = defaultRightBarScale;
  double _rightBarOpacity = defaultRightBarOpacity;

  double _latencyScale = defaultLatencyScale;
  double _latencyOpacity = defaultLatencyOpacity;

  double _toolbarScale = defaultToolbarScale;
  double _toolbarOpacity = defaultToolbarOpacity;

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
  bool get showVideoLatency => _showVideoLatency;
  bool get autoHideCursor => _autoHideCursor;

  String get gamepadMode => _gamepadMode;
  bool get rumbleEnabled => _rumbleEnabled;
  String get gyroAimMode => _gyroAimMode;
  double get gyroSensitivity => _gyroSensitivity;
  bool get gyroInvertX => _gyroInvertX;
  bool get gyroInvertY => _gyroInvertY;
  double get gyroDeadzone => _gyroDeadzone;
  bool get showMiniLiveHud => _showMiniLiveHud;
  bool get autoPauseOnGame => _autoPauseOnGame;
  bool get virtualGamepadEnabled => _virtualGamepadEnabled;
  String get virtualGamepadPreset => _virtualGamepadPreset;
  String get monitorResolution => _monitorResolution;
  bool get defaultFullVpadMode => _defaultFullVpadMode;

  double get rightBarNormY => _rightBarNormY;
  double get rightBarScale => _rightBarScale;
  double get rightBarOpacity => _rightBarOpacity;

  double get latencyScale => _latencyScale;
  double get latencyOpacity => _latencyOpacity;

  double get toolbarScale => _toolbarScale;
  double get toolbarOpacity => _toolbarOpacity;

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

  static String _normalizeGamepadMode(String? raw) {
    final cleaned = (raw ?? '').trim().toLowerCase();
    return switch (cleaned) {
      'auto' || 'xinput' || 'wasd' || 'off' => cleaned,
      _ => defaultGamepadMode,
    };
  }

  static String _normalizeGyroAimMode(String? raw) {
    final cleaned = (raw ?? '').trim().toLowerCase();
    return switch (cleaned) {
      'off' || 'hold_lt' || 'always' => cleaned,
      _ => defaultGyroAimMode,
    };
  }

  static String _normalizeVirtualGamepadPreset(String? raw) {
    final cleaned = (raw ?? '').trim().toLowerCase();
    return cleaned == 'wuwa' ? 'wuwa' : defaultVirtualGamepadPreset;
  }

  static String normalizeMonitorResolution(String? raw) {
    final cleaned = (raw ?? '').trim().toLowerCase();
    return switch (cleaned) {
      '480p' || '720p' || '900p' || '1080p' => cleaned,
      _ => defaultMonitorResolution,
    };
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
    _showVideoLatency =
        prefs.getBool(_prefShowVideoLatencyKey) ?? defaultShowVideoLatency;
    _autoHideCursor =
        prefs.getBool(_prefAutoHideCursorKey) ?? defaultAutoHideCursor;

    _gamepadMode = _normalizeGamepadMode(prefs.getString(_prefGamepadModeKey));
    _rumbleEnabled =
        prefs.getBool(_prefRumbleEnabledKey) ?? defaultRumbleEnabled;
    _gyroAimMode = _normalizeGyroAimMode(prefs.getString(_prefGyroAimModeKey));
    _gyroSensitivity =
        (prefs.getDouble(_prefGyroSensitivityKey) ?? defaultGyroSensitivity)
            .clamp(minGyroSensitivity, maxGyroSensitivity);
    _gyroInvertX = prefs.getBool(_prefGyroInvertXKey) ?? defaultGyroInvertX;
    _gyroInvertY = prefs.getBool(_prefGyroInvertYKey) ?? defaultGyroInvertY;
    _gyroDeadzone =
        (prefs.getDouble(_prefGyroDeadzoneKey) ?? defaultGyroDeadzone)
            .clamp(minGyroDeadzone, maxGyroDeadzone);
    _showMiniLiveHud =
        prefs.getBool(_prefShowMiniLiveHudKey) ?? defaultShowMiniLiveHud;
    _autoPauseOnGame =
        prefs.getBool(_prefAutoPauseOnGameKey) ?? defaultAutoPauseOnGame;
    _virtualGamepadEnabled =
        prefs.getBool(_prefVirtualGamepadEnabledKey) ?? defaultVirtualGamepadEnabled;
    _virtualGamepadPreset = _normalizeVirtualGamepadPreset(
      prefs.getString(_prefVirtualGamepadPresetKey),
    );
    _monitorResolution = normalizeMonitorResolution(
      prefs.getString(_prefMonitorResolutionKey),
    );
    _defaultFullVpadMode =
        prefs.getBool(_prefDefaultFullVpadModeKey) ?? defaultDefaultFullVpadMode;

    _rightBarNormY =
        (prefs.getDouble(_prefRightBarNormYKey) ?? defaultRightBarNormY)
            .clamp(minRightBarNormY, maxRightBarNormY);
    _rightBarScale =
        (prefs.getDouble(_prefRightBarScaleKey) ?? defaultRightBarScale)
            .clamp(minRightBarScale, maxRightBarScale);
    _rightBarOpacity =
        (prefs.getDouble(_prefRightBarOpacityKey) ?? defaultRightBarOpacity)
            .clamp(minRightBarOpacity, maxRightBarOpacity);

    _latencyScale =
        (prefs.getDouble(_prefLatencyScaleKey) ?? defaultLatencyScale)
            .clamp(minLatencyScale, maxLatencyScale);
    _latencyOpacity =
        (prefs.getDouble(_prefLatencyOpacityKey) ?? defaultLatencyOpacity)
            .clamp(minLatencyOpacity, maxLatencyOpacity);

    _toolbarScale =
        (prefs.getDouble(_prefToolbarScaleKey) ?? defaultToolbarScale)
            .clamp(minToolbarScale, maxToolbarScale);
    _toolbarOpacity =
        (prefs.getDouble(_prefToolbarOpacityKey) ?? defaultToolbarOpacity)
            .clamp(minToolbarOpacity, maxToolbarOpacity);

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

  Future<void> setShowVideoLatency(bool value) async {
    if (_showVideoLatency == value) return;
    _showVideoLatency = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefShowVideoLatencyKey, value);
  }

  Future<void> setAutoHideCursor(bool value) async {
    if (_autoHideCursor == value) return;
    _autoHideCursor = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefAutoHideCursorKey, value);
  }

  Future<void> setGamepadMode(String mode) async {
    final next = _normalizeGamepadMode(mode);
    if (_gamepadMode == next) return;
    _gamepadMode = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefGamepadModeKey, next);
  }

  Future<void> setRumbleEnabled(bool value) async {
    if (_rumbleEnabled == value) return;
    _rumbleEnabled = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefRumbleEnabledKey, value);
  }

  Future<void> setGyroAimMode(String mode) async {
    final next = _normalizeGyroAimMode(mode);
    if (_gyroAimMode == next) return;
    _gyroAimMode = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefGyroAimModeKey, next);
  }

  Future<void> setGyroSensitivity(double value) async {
    final next = value.clamp(minGyroSensitivity, maxGyroSensitivity);
    if ((next - _gyroSensitivity).abs() < 0.005) return;
    _gyroSensitivity = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefGyroSensitivityKey, next);
  }

  Future<void> setGyroInvertX(bool value) async {
    if (_gyroInvertX == value) return;
    _gyroInvertX = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefGyroInvertXKey, value);
  }

  Future<void> setGyroInvertY(bool value) async {
    if (_gyroInvertY == value) return;
    _gyroInvertY = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefGyroInvertYKey, value);
  }

  Future<void> setGyroDeadzone(double value) async {
    final next = value.clamp(minGyroDeadzone, maxGyroDeadzone);
    if ((next - _gyroDeadzone).abs() < 0.0005) return;
    _gyroDeadzone = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefGyroDeadzoneKey, next);
  }

  Future<void> setShowMiniLiveHud(bool value) async {
    if (_showMiniLiveHud == value) return;
    _showMiniLiveHud = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefShowMiniLiveHudKey, value);
  }

  Future<void> setAutoPauseOnGame(bool value) async {
    if (_autoPauseOnGame == value) return;
    _autoPauseOnGame = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefAutoPauseOnGameKey, value);
  }

  Future<void> setVirtualGamepadEnabled(bool value) async {
    if (_virtualGamepadEnabled == value) return;
    _virtualGamepadEnabled = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefVirtualGamepadEnabledKey, value);
  }

  Future<void> setVirtualGamepadPreset(String value) async {
    final next = _normalizeVirtualGamepadPreset(value);
    if (_virtualGamepadPreset == next) return;
    _virtualGamepadPreset = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefVirtualGamepadPresetKey, next);
  }

  Future<void> setMonitorResolution(String value) async {
    final next = normalizeMonitorResolution(value);
    if (_monitorResolution == next) return;
    _monitorResolution = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefMonitorResolutionKey, next);
  }

  Future<void> setDefaultFullVpadMode(bool value) async {
    if (_defaultFullVpadMode == value) return;
    _defaultFullVpadMode = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefDefaultFullVpadModeKey, value);
  }

  Future<void> setRightBarNormY(double value) async {
    final next = value.clamp(minRightBarNormY, maxRightBarNormY);
    if ((next - _rightBarNormY).abs() < 0.001) return;
    _rightBarNormY = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefRightBarNormYKey, next);
  }

  Future<void> setRightBarScale(double value) async {
    final next = value.clamp(minRightBarScale, maxRightBarScale);
    if ((next - _rightBarScale).abs() < 0.005) return;
    _rightBarScale = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefRightBarScaleKey, next);
  }

  Future<void> setRightBarOpacity(double value) async {
    final next = value.clamp(minRightBarOpacity, maxRightBarOpacity);
    if ((next - _rightBarOpacity).abs() < 0.005) return;
    _rightBarOpacity = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefRightBarOpacityKey, next);
  }

  Future<void> setLatencyScale(double value) async {
    final next = value.clamp(minLatencyScale, maxLatencyScale);
    if ((next - _latencyScale).abs() < 0.005) return;
    _latencyScale = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefLatencyScaleKey, next);
  }

  Future<void> setLatencyOpacity(double value) async {
    final next = value.clamp(minLatencyOpacity, maxLatencyOpacity);
    if ((next - _latencyOpacity).abs() < 0.005) return;
    _latencyOpacity = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefLatencyOpacityKey, next);
  }

  Future<void> setToolbarScale(double value) async {
    final next = value.clamp(minToolbarScale, maxToolbarScale);
    if ((next - _toolbarScale).abs() < 0.005) return;
    _toolbarScale = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefToolbarScaleKey, next);
  }

  Future<void> setToolbarOpacity(double value) async {
    final next = value.clamp(minToolbarOpacity, maxToolbarOpacity);
    if ((next - _toolbarOpacity).abs() < 0.005) return;
    _toolbarOpacity = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefToolbarOpacityKey, next);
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
    _rightBarNormY = defaultRightBarNormY;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefToolbarNormXKey, defaultToolbarNormPos.dx);
    await prefs.setDouble(_prefToolbarNormYKey, defaultToolbarNormPos.dy);
    await prefs.setDouble(_prefExitNormXKey, defaultExitNormPos.dx);
    await prefs.setDouble(_prefExitNormYKey, defaultExitNormPos.dy);
    await prefs.setDouble(_prefLatencyNormXKey, defaultLatencyNormPos.dx);
    await prefs.setDouble(_prefLatencyNormYKey, defaultLatencyNormPos.dy);
    await prefs.setDouble(_prefRightBarNormYKey, defaultRightBarNormY);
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
    _showVideoLatency = defaultShowVideoLatency;
    _autoHideCursor = defaultAutoHideCursor;
    _gamepadMode = defaultGamepadMode;
    _rumbleEnabled = defaultRumbleEnabled;
    _gyroAimMode = defaultGyroAimMode;
    _gyroSensitivity = defaultGyroSensitivity;
    _gyroInvertX = defaultGyroInvertX;
    _gyroInvertY = defaultGyroInvertY;
    _gyroDeadzone = defaultGyroDeadzone;
    _showMiniLiveHud = defaultShowMiniLiveHud;
    _autoPauseOnGame = defaultAutoPauseOnGame;
    _monitorResolution = defaultMonitorResolution;
    _defaultFullVpadMode = defaultDefaultFullVpadMode;
    _rightBarNormY = defaultRightBarNormY;
    _rightBarScale = defaultRightBarScale;
    _rightBarOpacity = defaultRightBarOpacity;
    _latencyScale = defaultLatencyScale;
    _latencyOpacity = defaultLatencyOpacity;
    _toolbarScale = defaultToolbarScale;
    _toolbarOpacity = defaultToolbarOpacity;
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
    await prefs.setBool(_prefShowVideoLatencyKey, defaultShowVideoLatency);
    await prefs.setBool(_prefAutoHideCursorKey, defaultAutoHideCursor);
    await prefs.setString(_prefGamepadModeKey, defaultGamepadMode);
    await prefs.setBool(_prefRumbleEnabledKey, defaultRumbleEnabled);
    await prefs.setString(_prefGyroAimModeKey, defaultGyroAimMode);
    await prefs.setDouble(_prefGyroSensitivityKey, defaultGyroSensitivity);
    await prefs.setBool(_prefGyroInvertXKey, defaultGyroInvertX);
    await prefs.setBool(_prefGyroInvertYKey, defaultGyroInvertY);
    await prefs.setDouble(_prefGyroDeadzoneKey, defaultGyroDeadzone);
    await prefs.setBool(_prefShowMiniLiveHudKey, defaultShowMiniLiveHud);
    await prefs.setBool(_prefAutoPauseOnGameKey, defaultAutoPauseOnGame);
    await prefs.setString(_prefMonitorResolutionKey, defaultMonitorResolution);
    await prefs.setBool(_prefDefaultFullVpadModeKey, defaultDefaultFullVpadMode);
    await prefs.setDouble(_prefRightBarNormYKey, defaultRightBarNormY);
    await prefs.setDouble(_prefRightBarScaleKey, defaultRightBarScale);
    await prefs.setDouble(_prefRightBarOpacityKey, defaultRightBarOpacity);
    await prefs.setDouble(_prefLatencyScaleKey, defaultLatencyScale);
    await prefs.setDouble(_prefLatencyOpacityKey, defaultLatencyOpacity);
    await prefs.setDouble(_prefToolbarScaleKey, defaultToolbarScale);
    await prefs.setDouble(_prefToolbarOpacityKey, defaultToolbarOpacity);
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
