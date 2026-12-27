import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum AppUiStyle {
  glass,
  classic,
}

/// Persisted UI Style toggle (`Glass` default vs `Classic` rollback) so users keep all v0.16.0
/// features while freely switching between Animated Dark Glass and Classic flat surfaces.
class UiStyleController extends ChangeNotifier {
  static const _prefKey = 'coredeck_ui_style_v1';

  static final UiStyleController instance = UiStyleController._();
  UiStyleController._();

  AppUiStyle _style = AppUiStyle.glass;

  AppUiStyle get style => _style;
  bool get isGlass => _style == AppUiStyle.glass;
  bool get isClassic => _style == AppUiStyle.classic;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_prefKey);
    _style = saved == AppUiStyle.classic.name ? AppUiStyle.classic : AppUiStyle.glass;
    notifyListeners();
  }

  Future<void> setStyle(AppUiStyle next) async {
    if (_style == next) return;
    _style = next;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefKey, next.name);
  }
}
