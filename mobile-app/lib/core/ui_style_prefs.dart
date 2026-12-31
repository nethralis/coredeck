import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum AppUiStyle {
  matte,
  glass,
  classic,
}

/// Persisted UI Style toggle (`Matte` Double-Bezel default vs `Glass` vs `Classic`).
class UiStyleController extends ChangeNotifier {
  static const _prefKey = 'qove_ui_style_v2';

  static final UiStyleController instance = UiStyleController._();
  UiStyleController._();

  AppUiStyle _style = AppUiStyle.matte;

  AppUiStyle get style => _style;
  bool get isMatte => _style == AppUiStyle.matte;
  bool get isGlass => _style == AppUiStyle.glass;
  bool get isClassic => _style == AppUiStyle.classic;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_prefKey);
    if (saved == AppUiStyle.glass.name) {
      _style = AppUiStyle.glass;
    } else if (saved == AppUiStyle.classic.name) {
      _style = AppUiStyle.classic;
    } else {
      _style = AppUiStyle.matte;
    }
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
