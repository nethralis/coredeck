import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/connection_manager.dart';
import '../../core/guard_service.dart';
import '../../core/native_media_bridge.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/tactile_press.dart';
import '../image_preview_screen.dart';
import '../media/pc_camera_screen.dart';

class GuardScreen extends StatefulWidget {
  final ConnectionManager connectionManager;

  const GuardScreen({super.key, required this.connectionManager});

  @override
  State<GuardScreen> createState() => _GuardScreenState();
}

class _GuardScreenState extends State<GuardScreen> {
  late final GuardService _service;
  StreamSubscription<Map<String, dynamic>>? _wsSub;

  GuardConfigModel _config = const GuardConfigModel(
    enabled: false,
    alertOnUnlock: true,
    alertOnUsbArrival: true,
    alertOnChargerUnplug: true,
    autoCaptureWebcam: false,
  );
  bool _alarmRinging = false;
  List<GuardAlertModel> _alerts = const [];
  Uint8List? _webcamBytes;
  bool _capturingWebcam = false;
  bool _loadedForOnline = false;

  @override
  void initState() {
    super.initState();
    _service = GuardService(widget.connectionManager);
    widget.connectionManager.addListener(_onConnectionChanged);
    _wsSub = widget.connectionManager.wsEvents.listen(_onWsEvent);
    if (widget.connectionManager.status.isOnline) {
      _refreshStatus();
    }
  }

  @override
  void dispose() {
    _wsSub?.cancel();
    widget.connectionManager.removeListener(_onConnectionChanged);
    super.dispose();
  }

  void _onConnectionChanged() {
    final online = widget.connectionManager.status.isOnline;
    if (online && !_loadedForOnline) {
      _refreshStatus();
    } else if (!online) {
      _loadedForOnline = false;
    }
  }

  void _onWsEvent(Map<String, dynamic> event) {
    if (event['type'] != 'guard_alert') return;
    final rawAlert = event['alert'];
    if (rawAlert is! Map<String, dynamic>) return;

    final alert = GuardAlertModel.fromJson(rawAlert);
    if (!mounted) return;
    HapticFeedback.heavyImpact();

    setState(() {
      final filtered = _alerts.where((a) => a.id != alert.id).toList();
      _alerts = [alert, ...filtered];
    });

    if (alert.hasSnapshot) {
      _loadLatestSnapshotSilently();
    }
  }

  Future<void> _refreshStatus() async {
    _loadedForOnline = true;
    try {
      final st = await _service.getStatus();
      if (!mounted) return;
      setState(() {
        _config = st.config;
        _alarmRinging = st.alarmRinging;
        _alerts = st.alerts;
      });
      if (st.hasLatestSnapshot && _webcamBytes == null) {
        _loadLatestSnapshotSilently();
      }
    } catch (_) {}
  }

  Future<void> _loadLatestSnapshotSilently() async {
    try {
      final bytes = await _service.fetchLatestSnapshot();
      if (mounted) setState(() => _webcamBytes = bytes);
    } catch (_) {}
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(milliseconds: 1600)),
    );
  }

  Future<void> _saveConfig(GuardConfigModel next) async {
    final prev = _config;
    setState(() => _config = next);
    try {
      final st = await _service.updateConfig(next);
      if (!mounted) return;
      setState(() {
        _config = st.config;
        _alarmRinging = st.alarmRinging;
        _alerts = st.alerts;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _config = prev);
      _snack('Failed to update Guard Mode: $e');
    }
  }

  Future<void> _toggleAlarm() async {
    try {
      HapticFeedback.mediumImpact();
      final ringing = await _service.setAlarm(active: !_alarmRinging);
      if (!mounted) return;
      setState(() => _alarmRinging = ringing);
      _snack(ringing ? 'PC alarm triggered.' : 'Alarm stopped.');
    } catch (e) {
      _snack('Failed to control alarm: $e');
    }
  }

  Future<void> _quickLock() async {
    try {
      HapticFeedback.mediumImpact();
      await _service.lockPc();
      _snack('Windows locked.');
    } catch (e) {
      _snack('Failed to lock PC: $e');
    }
  }

  Future<void> _captureWebcam() async {
    setState(() => _capturingWebcam = true);
    try {
      HapticFeedback.lightImpact();
      final bytes = await _service.captureWebcamSnapshot();
      if (!mounted) return;
      setState(() {
        _webcamBytes = bytes;
        _capturingWebcam = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _capturingWebcam = false);
      _snack('Failed to capture webcam: $e');
    }
  }

  void _openLivePcCamera() {
    HapticFeedback.lightImpact();
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PcCameraScreen(
          connectionManager: widget.connectionManager,
        ),
      ),
    );
  }

  void _openWebcamFullscreen() {
    final bytes = _webcamBytes;
    if (bytes == null) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ImagePreviewScreen(
          imageBytes: bytes,
          title: 'Guard Webcam Snapshot',
          filePrefix: 'CoreDeck_Guard',
        ),
      ),
    );
  }

  Future<void> _saveWebcamToGallery() async {
    final bytes = _webcamBytes;
    if (bytes == null) return;
    try {
      final saved = await NativeMediaBridge.saveJpegToGallery(
        bytes: bytes,
        fileName: 'CoreDeck_Guard_${DateTime.now().millisecondsSinceEpoch}.jpg',
      );
      _snack('Webcam photo saved to Gallery ($saved)');
    } catch (e) {
      _snack('Failed to save to Gallery: $e');
    }
  }

  Future<void> _shareWebcamSnapshot() async {
    final bytes = _webcamBytes;
    if (bytes == null) return;
    try {
      final dir = await getTemporaryDirectory();
      final file = File('${dir.path}/coredeck_guard_${DateTime.now().millisecondsSinceEpoch}.jpg');
      await file.writeAsBytes(bytes, flush: true);
      await Share.shareXFiles([XFile(file.path)], text: 'Qove Guard Webcam');
    } catch (e) {
      _snack('Failed to share photo: $e');
    }
  }

  Future<void> _clearAlerts() async {
    try {
      await _service.clearAlerts();
      if (mounted) setState(() => _alerts = const []);
    } catch (_) {}
  }

  IconData _eventIcon(String type) {
    return switch (type) {
      'unlock' => Icons.lock_open_rounded,
      'usb_inserted' => Icons.usb_rounded,
      'charger_unplugged' => Icons.power_off_rounded,
      _ => Icons.shield_outlined,
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final online = widget.connectionManager.status.isOnline;
    final topPad = MediaQuery.paddingOf(context).top;

    return RefreshIndicator(
      edgeOffset: topPad,
      onRefresh: _refreshStatus,
      child: ListView(
        padding: EdgeInsets.fromLTRB(16, topPad + 12, 16, 136),
        children: [
          // 1. Hero Guard Mode Card
          GlassSurface(
            borderRadius: BorderRadius.circular(18),
            highlightColor: _config.enabled ? accent : null,
            padding: const EdgeInsets.all(14),
            child: Row(
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: (_config.enabled ? accent : theme.colorScheme.secondary)
                          .withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      _config.enabled ? Icons.shield_rounded : Icons.shield_outlined,
                      color: _config.enabled ? accent : theme.colorScheme.secondary,
                      size: 24,
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _config.enabled ? 'Guard Mode Active' : 'Guard Mode Off',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.2,
                            color: _config.enabled ? accent : null,
                          ),
                        ),
                        const SizedBox(height: 2),
                          Text(
                            _config.enabled
                                ? 'Monitoring unlock, new USB, and charger unplug'
                                : 'Enable when stepping away from your PC',
                            style: TextStyle(fontSize: 12, color: theme.colorScheme.secondary),
                          ),
                      ],
                    ),
                  ),
                  Switch(
                    value: _config.enabled,
                    onChanged: online
                        ? (v) {
                            HapticFeedback.lightImpact();
                            _saveConfig(_config.copyWith(enabled: v));
                          }
                        : null,
                  ),
                ],
              ),
          ),

          const SizedBox(height: 12),
          // 2. Quick Response Actions
          Row(
            children: [
              Expanded(
                child: TactilePress(
                  enabled: online,
                  onTap: _quickLock,
                  pressedScale: 0.96,
                  haptic: TactileHaptic.light,
                  child: IgnorePointer(
                    child: FilledButton.tonalIcon(
                      onPressed: online ? () {} : null,
                      icon: const Icon(Icons.lock_rounded, size: 18),
                      label: const Text('Lock PC'),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TactilePress(
                  enabled: online,
                  onTap: _toggleAlarm,
                  pressedScale: 0.96,
                  haptic: TactileHaptic.medium,
                  child: IgnorePointer(
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: _alarmRinging ? const Color(0xFFD16969) : null,
                        foregroundColor: _alarmRinging ? Colors.white : null,
                      ),
                      onPressed: online ? () {} : null,
                      icon: Icon(_alarmRinging ? Icons.volume_off_rounded : Icons.campaign_rounded, size: 18),
                      label: Text(_alarmRinging ? 'Stop Alarm' : 'Alarm'),
                    ),
                  ),
                ),
              ),
            ],
          ),

          const SizedBox(height: 20),
          // 3. Trigger Settings
          Text(
            'Alert Triggers',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.1,
              color: theme.colorScheme.secondary,
            ),
          ),
          const SizedBox(height: 8),
          GlassSurface(
            borderRadius: BorderRadius.circular(18),
            padding: EdgeInsets.zero,
            child: Column(
              children: [
                SwitchListTile(
                  dense: true,
                  title: const Text('Alert on Windows Unlock', style: TextStyle(fontSize: 13.5)),
                  value: _config.alertOnUnlock,
                  onChanged: online
                      ? (v) {
                          HapticFeedback.selectionClick();
                          _saveConfig(_config.copyWith(alertOnUnlock: v));
                        }
                      : null,
                ),
                Divider(height: 1, color: theme.dividerColor),
                SwitchListTile(
                  dense: true,
                  title: const Text('Alert on New USB Device', style: TextStyle(fontSize: 13.5)),
                  value: _config.alertOnUsbArrival,
                  onChanged: online
                      ? (v) {
                          HapticFeedback.selectionClick();
                          _saveConfig(_config.copyWith(alertOnUsbArrival: v));
                        }
                      : null,
                ),
                Divider(height: 1, color: theme.dividerColor),
                SwitchListTile(
                  dense: true,
                  title: const Text('Alert on Charger Unplug', style: TextStyle(fontSize: 13.5)),
                  value: _config.alertOnChargerUnplug,
                  onChanged: online
                      ? (v) {
                          HapticFeedback.selectionClick();
                          _saveConfig(_config.copyWith(alertOnChargerUnplug: v));
                        }
                      : null,
                ),
                Divider(height: 1, color: theme.dividerColor),
                SwitchListTile(
                  dense: true,
                  title: const Text('Auto-capture Webcam on Alert', style: TextStyle(fontSize: 13.5)),
                  subtitle: Text(
                    'Webcam stays completely off while idle',
                    style: TextStyle(fontSize: 11.5, color: theme.colorScheme.secondary),
                  ),
                  value: _config.autoCaptureWebcam,
                  onChanged: online
                      ? (v) {
                          HapticFeedback.selectionClick();
                          _saveConfig(_config.copyWith(autoCaptureWebcam: v));
                        }
                      : null,
                ),
              ],
            ),
          ),

          const SizedBox(height: 20),
          // 4. On-Demand Webcam Snapshot & Live Camera
          Text(
            'Laptop Camera',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.1,
              color: theme.colorScheme.secondary,
            ),
          ),
          const SizedBox(height: 8),
          GlassSurface(
            borderRadius: BorderRadius.circular(18),
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                    children: [
                      Expanded(
                        child: FilledButton.tonalIcon(
                          onPressed: online ? _openLivePcCamera : null,
                          icon: const Icon(Icons.videocam_rounded, size: 18),
                          label: const Text(
                            'Live Camera',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: (online && !_capturingWebcam) ? _captureWebcam : null,
                          icon: _capturingWebcam
                              ? const SizedBox(
                                  width: 15,
                                  height: 15,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                )
                              : const Icon(Icons.camera_alt_outlined, size: 17),
                          label: Text(
                            _capturingWebcam ? 'Capturing...' : 'Take Photo',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (_webcamBytes != null) ...[
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        TextButton.icon(
                          style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                          onPressed: _saveWebcamToGallery,
                          icon: const Icon(Icons.save_alt_rounded, size: 17),
                          label: const Text('Gallery', style: TextStyle(fontSize: 12)),
                        ),
                        const SizedBox(width: 4),
                        TextButton.icon(
                          style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                          onPressed: _shareWebcamSnapshot,
                          icon: const Icon(Icons.share_rounded, size: 17),
                          label: const Text('Share', style: TextStyle(fontSize: 12)),
                        ),
                      ],
                    ),
                  ],
                  if (_webcamBytes != null) ...[
                    const SizedBox(height: 12),
                    GestureDetector(
                      onTap: _openWebcamFullscreen,
                      child: Stack(
                        alignment: Alignment.bottomRight,
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(10),
                            child: Image.memory(
                              _webcamBytes!,
                              width: double.infinity,
                              fit: BoxFit.cover,
                            ),
                          ),
                          Container(
                            margin: const EdgeInsets.all(8),
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.68),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: const Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.fullscreen_rounded, color: Colors.white, size: 15),
                                SizedBox(width: 4),
                                Text(
                                  'Tap to zoom',
                                  style: TextStyle(color: Colors.white, fontSize: 11),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
          ),

          const SizedBox(height: 16),
          // 5. Alert Log
          Row(
            children: [
              Expanded(
                child: Text(
                  'Alert History (${_alerts.length})',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.1,
                    color: theme.colorScheme.secondary,
                  ),
                ),
              ),
              if (_alerts.isNotEmpty)
                TextButton(
                  onPressed: online ? _clearAlerts : null,
                  child: const Text('Clear'),
                ),
            ],
          ),
          if (_alerts.isEmpty)
            GlassSurface(
              borderRadius: BorderRadius.circular(18),
              padding: const EdgeInsets.all(16),
              child: Text(
                'No security alerts yet.',
                style: TextStyle(fontSize: 12.5, color: theme.colorScheme.secondary),
              ),
            )
          else
            for (final a in _alerts) ...[
              GlassSurface(
                borderRadius: BorderRadius.circular(18),
                padding: EdgeInsets.zero,
                child: ListTile(
                  dense: true,
                  leading: Icon(_eventIcon(a.eventType), color: const Color(0xFFD9A773), size: 20),
                  title: Text(a.title, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                  subtitle: Text(
                    a.detail,
                    style: TextStyle(fontSize: 11.5, color: theme.colorScheme.secondary),
                  ),
                  trailing: a.hasSnapshot
                      ? Icon(Icons.photo_camera_rounded, size: 17, color: accent)
                      : null,
                ),
              ),
              const SizedBox(height: 8),
            ],
        ],
      ),
    );
  }
}
