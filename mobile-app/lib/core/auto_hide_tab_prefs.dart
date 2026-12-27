import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Shared preferences & live ChangeNotifier for auto-hidden edge tabs
/// (used by both Monitor Toolbar collapsed tab and Nara Orb edge tab on Monitor & Deck).
class AutoHideTabController extends ChangeNotifier {
  static const _prefHeightKey = 'coredeck_autohide_tab_height_v1';
  static const _prefWidthKey = 'coredeck_autohide_tab_width_v1';
  static const _prefOpacityKey = 'coredeck_autohide_tab_opacity_v1';

  static const double minHeight = 36.0;
  static const double maxHeight = 72.0;
  static const double defaultHeight = 54.0;

  static const double minWidth = 8.0;
  static const double maxWidth = 16.0;
  static const double defaultWidth = 12.0;

  static const double minOpacity = 0.25;
  static const double maxOpacity = 1.0;
  static const double defaultOpacity = 0.62;

  static final AutoHideTabController instance = AutoHideTabController._();

  AutoHideTabController._();

  double _height = defaultHeight;
  double _width = defaultWidth;
  double _opacity = defaultOpacity;
  bool _loaded = false;

  double get height => _height;
  double get width => _width;
  double get opacity => _opacity;
  bool get isLoaded => _loaded;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _height = (prefs.getDouble(_prefHeightKey) ?? defaultHeight).clamp(minHeight, maxHeight);
    _width = (prefs.getDouble(_prefWidthKey) ?? defaultWidth).clamp(minWidth, maxWidth);
    _opacity = (prefs.getDouble(_prefOpacityKey) ?? defaultOpacity).clamp(minOpacity, maxOpacity);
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

  Future<void> resetDefaults() async {
    _height = defaultHeight;
    _width = defaultWidth;
    _opacity = defaultOpacity;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefHeightKey, defaultHeight);
    await prefs.setDouble(_prefWidthKey, defaultWidth);
    await prefs.setDouble(_prefOpacityKey, defaultOpacity);
  }
}
