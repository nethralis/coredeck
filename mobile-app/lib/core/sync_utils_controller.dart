import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'clipdrop_service.dart';
import 'connection_manager.dart';
import 'native_media_bridge.dart';

class PcClipboardImage {
  final Uint8List bytes;
  final String fileName;
  final DateTime receivedAt;

  const PcClipboardImage({
    required this.bytes,
    required this.fileName,
    required this.receivedAt,
  });
}

/// Manages 2-way Image/Screenshot Clipboard Sync, HP->PC Resume Text Sync,
/// optional Shizuku Background Clipboard toggle, and Auto-Copy OTP state.
class SyncUtilsController extends ChangeNotifier {
  static final SyncUtilsController instance = SyncUtilsController._();
  SyncUtilsController._();

  static const _prefImageSyncPcToHp = 'qove_sync_image_pc_to_hp_v1';
  static const _prefAutoSyncResume = 'qove_sync_clip_on_resume_v1';

  final ValueNotifier<PcClipboardImage?> latestPcImage =
      ValueNotifier<PcClipboardImage?>(null);

  bool _loaded = false;
  bool _imageSyncPcToHp = true;
  bool _autoSyncScreenshotHp = false;
  bool _screenshotServiceRunning = false;
  bool _autoSyncClipboardOnResume = true;
  bool _shizukuInstalled = false;
  String? _shizukuVersion;
  bool _shizukuBgClipboard = false;
  bool _autoCopyOtp = false;
  bool _notificationListenerEnabled = false;
  bool _hasMediaImagesPermission = false;

  String? _lastSyncedPhoneText;
  String? _lastKnownPcText;
  String? _lastDownloadedImageName;

  bool get imageSyncPcToHp => _imageSyncPcToHp;
  bool get autoSyncScreenshotHp => _autoSyncScreenshotHp;
  bool get screenshotServiceRunning => _screenshotServiceRunning;
  bool get autoSyncClipboardOnResume => _autoSyncClipboardOnResume;
  bool get shizukuInstalled => _shizukuInstalled;
  String? get shizukuVersion => _shizukuVersion;
  bool get shizukuBgClipboard => _shizukuBgClipboard;
  bool get autoCopyOtp => _autoCopyOtp;
  bool get notificationListenerEnabled => _notificationListenerEnabled;
  bool get hasMediaImagesPermission => _hasMediaImagesPermission;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _imageSyncPcToHp = prefs.getBool(_prefImageSyncPcToHp) ?? true;
    _autoSyncClipboardOnResume = prefs.getBool(_prefAutoSyncResume) ?? true;
    _loaded = true;
    await refreshNativeStatus();
  }

  Future<void> refreshNativeStatus() async {
    final native = await NativeMediaBridge.getSyncUtilsNativeStatus();
    if (native.isNotEmpty) {
      _autoSyncScreenshotHp = native['autoSyncScreenshot'] == true;
      _screenshotServiceRunning = native['screenshotServiceRunning'] == true;
      _autoCopyOtp = native['autoCopyOtp'] == true;
      _notificationListenerEnabled = native['notificationListenerEnabled'] == true;
      _shizukuInstalled = native['shizukuInstalled'] == true;
      _shizukuVersion = native['shizukuVersion']?.toString();
      _shizukuBgClipboard = native['shizukuBgClip'] == true;
      _hasMediaImagesPermission = native['hasMediaImagesPermission'] == true;
      if (native.containsKey('imageSyncPcToHp')) {
        _imageSyncPcToHp = native['imageSyncPcToHp'] != false;
      }
    }
    notifyListeners();
  }

  Future<void> syncNativeBridgeConfig(ConnectionManager cm) async {
    final baseUrl = cm.status.activeBaseUrl;
    final creds = cm.credentials;
    if (cm.status.isOnline && baseUrl != null && creds != null && creds.isValid) {
      await NativeMediaBridge.updateNativeBridgeConfig(
        baseUrl: baseUrl,
        clientId: creds.clientId,
        clientSecret: creds.clientSecretBase64,
      );
    } else if (!cm.isPaired) {
      await NativeMediaBridge.updateNativeBridgeConfig(
        baseUrl: null,
        clientId: null,
        clientSecret: null,
      );
    }
  }

  Future<void> setImageSyncPcToHp(bool enabled) async {
    _imageSyncPcToHp = enabled;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefImageSyncPcToHp, enabled);
    await NativeMediaBridge.setImageSyncPcToHpEnabled(enabled);
  }

  Future<void> setAutoSyncClipboardOnResume(bool enabled) async {
    _autoSyncClipboardOnResume = enabled;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefAutoSyncResume, enabled);
  }

  Future<({bool ok, bool permissionRequired})> setAutoSyncScreenshotHp(
    bool enabled,
  ) async {
    final res = await NativeMediaBridge.setAutoSyncScreenshotEnabled(enabled);
    if (res.ok) {
      _autoSyncScreenshotHp = enabled;
    }
    await refreshNativeStatus();
    return res;
  }

  Future<({bool ok, bool notificationListenerEnabled})> setAutoCopyOtp(
    bool enabled,
  ) async {
    final res = await NativeMediaBridge.setAutoCopyOtpEnabled(enabled);
    if (res.ok) {
      _autoCopyOtp = enabled;
      _notificationListenerEnabled = res.notificationListenerEnabled;
    }
    notifyListeners();
    return res;
  }

  Future<void> setShizukuBgClipboard(bool enabled) async {
    _shizukuBgClipboard = enabled;
    notifyListeners();
    await NativeMediaBridge.setShizukuBgClipEnabled(enabled);
  }

  void recordPcClipboardText(String? text) {
    final trimmed = text?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      _lastKnownPcText = trimmed;
    }
  }

  /// Syncs Android text clipboard -> PC automatically when Qove resumes to foreground,
  /// suppressing echo-back loops when the clipboard already matches the latest PC text.
  Future<bool> syncPhoneClipboardOnResume(ConnectionManager cm) async {
    if (!_loaded) await load();
    if (!_autoSyncClipboardOnResume || !cm.status.isOnline) return false;
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text?.trim();
      if (text == null || text.isEmpty) return false;
      if (text == _lastSyncedPhoneText || text == _lastKnownPcText) {
        return false;
      }
      _lastSyncedPhoneText = text;
      _lastKnownPcText = text;
      await ClipDropService(cm).pushClipboard(text);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Downloads a PC clipboard image/screenshot announced over WebSocket,
  /// renders it into [latestPcImage] for the Drop tab card, and posts an Android
  /// notification with 1-tap "Copy ke Clipboard HP" (FileProvider) & "Save".
  Future<PcClipboardImage?> handleIncomingPcClipboardImage(
    ConnectionManager cm,
    String fileName,
  ) async {
    if (!_loaded) await load();
    if (!_imageSyncPcToHp || !cm.status.isOnline) return null;
    if (fileName.isEmpty || fileName == _lastDownloadedImageName) return latestPcImage.value;
    _lastDownloadedImageName = fileName;

    try {
      final bytes = await ClipDropService(cm).downloadPcFile(fileName);
      if (bytes.isEmpty) return null;
      final item = PcClipboardImage(
        bytes: bytes,
        fileName: fileName,
        receivedAt: DateTime.now(),
      );
      latestPcImage.value = item;
      unawaited(
        NativeMediaBridge.showClipboardImageNotification(
          bytes: bytes,
          fileName: fileName,
        ),
      );
      return item;
    } catch (_) {
      _lastDownloadedImageName = null;
      return null;
    }
  }
}
