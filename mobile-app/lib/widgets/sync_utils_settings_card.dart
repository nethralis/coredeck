import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/native_media_bridge.dart';
import '../core/sync_utils_controller.dart';
import 'glass_dialog.dart';
import 'glass_surface.dart';

/// Solid Warm Charcoal Matte + Double-Bezel Settings Card for:
/// - 2-Way Image / Screenshot Clipboard Sync (PC -> HP & Auto-Sync Screenshot HP -> PC)
/// - HP -> PC Text Clipboard Sync (Resume + Action Process Text + Optional Shizuku)
/// - Daily Utilities (Auto-Copy OTP NotificationListenerService + Ring My Phone)
class SyncUtilsSettingsCard extends StatefulWidget {
  const SyncUtilsSettingsCard({super.key});

  @override
  State<SyncUtilsSettingsCard> createState() => _SyncUtilsSettingsCardState();
}

class _SyncUtilsSettingsCardState extends State<SyncUtilsSettingsCard>
    with WidgetsBindingObserver {
  final SyncUtilsController _ctrl = SyncUtilsController.instance;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _ctrl.refreshNativeStatus();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _ctrl.refreshNativeStatus();
    }
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(milliseconds: 2200)),
    );
  }

  Future<void> _toggleAutoSyncScreenshot(bool enabled) async {
    final res = await _ctrl.setAutoSyncScreenshotHp(enabled);
    if (!mounted) return;
    if (res.permissionRequired) {
      _snack('Allow Photos/Media access first, then re-enable Screenshot Auto-Sync.');
    } else if (enabled && res.ok) {
      _snack('Phone screenshot auto-sync active in background.');
    } else if (!enabled) {
      _snack('Phone screenshot auto-sync turned off.');
    }
  }

  Future<void> _toggleAutoCopyOtp(bool enabled) async {
    final res = await _ctrl.setAutoCopyOtp(enabled);
    if (!mounted) return;
    if (enabled && !res.notificationListenerEnabled) {
      final open = await showGlassConfirmDialog(
        context: context,
        title: 'Enable Notification Access',
        message:
            'To let Qove read OTP codes from SMS/chat notifications and copy them to your PC clipboard, enable "Qove Auto-Copy OTP" in Android Notification Access settings.',
        icon: Icons.notifications_active_outlined,
        cancelLabel: 'Later',
        confirmLabel: 'Open Settings',
      );
      if (open == true) {
        await NativeMediaBridge.openNotificationListenerSettings();
      }
    } else if (enabled) {
      _snack('Auto-Copy OTP (Phone → PC) active.');
    }
  }

  Future<void> _toggleShizukuBgClip(bool enabled) async {
    await _ctrl.refreshNativeStatus();
    if (!mounted) return;
    if (enabled && !_ctrl.shizukuInstalled) {
      await showGlassConfirmDialog(
        context: context,
        title: 'Shizuku Not Detected',
        message:
            'Android 10+ restricts background clipboard reads without Shizuku.\n\n'
            'Install and start Shizuku for this mode, or use Qove\'s built-in rootless alternatives:\n'
            '• Select text in any app → choose "→ Qove PC"\n'
            '• Share image/text → "Qove (Copy to PC Clipboard)"\n'
            '• Auto-sync whenever you return to Qove.',
        icon: Icons.shield_outlined,
        showCancel: false,
        confirmLabel: 'Got it',
      );
      return;
    }
    await _ctrl.setShizukuBgClipboard(enabled);
    if (mounted) {
      _snack(enabled
          ? 'Background Clipboard Sync (Shizuku) enabled.'
          : 'Background Clipboard Sync (Shizuku) disabled.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final muted = theme.colorScheme.secondary;
    final hairline = theme.dividerColor;

    return AnimatedBuilder(
      animation: _ctrl,
      builder: (context, _) {
        return GlassSurface(
          enableBlur: false,
          borderRadius: BorderRadius.circular(20),
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.sync_rounded, size: 19, color: accent),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      'Clipboard Sync & Utilities',
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),

              // 1. Image Clipboard PC -> HP
              _SyncToggleRow(
                icon: Icons.image_outlined,
                title: 'Image Clipboard (PC → Phone)',
                subtitle:
                    'Receive PC clipboard images in the Drop card with 1-tap Copy & Save notifications.',
                value: _ctrl.imageSyncPcToHp,
                onChanged: (v) => _ctrl.setImageSyncPcToHp(v),
              ),
              Divider(height: 14, color: hairline),

              // 2. Auto-Sync Screenshot HP -> PC
              _SyncToggleRow(
                icon: Icons.screenshot_rounded,
                title: 'Auto-Sync Phone Screenshots',
                subtitle: _ctrl.screenshotServiceRunning
                    ? 'Active · New screenshots auto-send to PC clipboard (ready to Ctrl+V).'
                    : 'Auto-send new phone screenshots to PC clipboard via Foreground Service.',
                value: _ctrl.autoSyncScreenshotHp,
                onChanged: _toggleAutoSyncScreenshot,
              ),
              Divider(height: 14, color: hairline),

              // 3. Auto-Sync Clipboard HP -> PC on Resume
              _SyncToggleRow(
                icon: Icons.content_paste_go_rounded,
                title: 'Auto-Sync Text on Open',
                subtitle:
                    'Auto-send your latest phone clipboard text to PC when returning to Qove. Also available via text selection "→ Qove PC".',
                value: _ctrl.autoSyncClipboardOnResume,
                onChanged: (v) => _ctrl.setAutoSyncClipboardOnResume(v),
              ),
              Divider(height: 14, color: hairline),

              // 4. Optional Shizuku Background Clipboard Sync
              _SyncToggleRow(
                icon: Icons.terminal_rounded,
                title: 'Background Clipboard Sync (Shizuku)',
                subtitle: _ctrl.shizukuInstalled
                    ? 'Shizuku detected (${_ctrl.shizukuVersion ?? "active"}) · Background clipboard sync.'
                    : 'Optional · Shizuku not detected on this device.',
                value: _ctrl.shizukuBgClipboard && _ctrl.shizukuInstalled,
                onChanged: _toggleShizukuBgClip,
                badge: _StatusPill(
                  label: _ctrl.shizukuInstalled ? 'Shizuku OK' : 'Optional',
                  active: _ctrl.shizukuInstalled,
                  accent: accent,
                  muted: muted,
                ),
              ),
              Divider(height: 14, color: hairline),

              // 5. Auto-Copy OTP (HP -> PC)
              _SyncToggleRow(
                icon: Icons.password_rounded,
                title: 'Auto-Copy OTP (Phone → PC)',
                subtitle: _ctrl.notificationListenerEnabled
                    ? 'Notification Access active · 4–8 digit OTP codes auto-copy to PC clipboard.'
                    : 'Detect OTP codes from SMS/chat notifications and auto-copy to PC.',
                value: _ctrl.autoCopyOtp,
                onChanged: _toggleAutoCopyOtp,
                badge: !_ctrl.notificationListenerEnabled && _ctrl.autoCopyOtp
                    ? TextButton(
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: () =>
                            NativeMediaBridge.openNotificationListenerSettings(),
                        child: const Text('Grant', style: TextStyle(fontSize: 11.5)),
                      )
                    : null,
              ),
              Divider(height: 14, color: hairline),

              // 6. Ring My Phone info + quick test
              Row(
                children: [
                  Icon(Icons.notifications_active_rounded, size: 18, color: accent),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Ring My Phone',
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'Right-click the Qove tray icon on PC → "Ring Phone" to sound a loud alarm (bypasses silent mode).',
                          style: TextStyle(fontSize: 11.5, color: muted, height: 1.3),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    ),
                    onPressed: () {
                      HapticFeedback.mediumImpact();
                      NativeMediaBridge.startRingPhone(fromHost: 'Local Test');
                    },
                    child: const Text('Test', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

class _SyncToggleRow extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;
  final Widget? badge;

  const _SyncToggleRow({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
    this.badge,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Icon(
            icon,
            size: 18,
            color: value ? theme.colorScheme.primary : theme.colorScheme.secondary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        title,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (badge != null) ...[
                      const SizedBox(width: 6),
                      badge!,
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: theme.colorScheme.secondary,
                    height: 1.3,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          Transform.scale(
            scale: 0.86,
            child: Switch(
              value: value,
              onChanged: (v) {
                HapticFeedback.selectionClick();
                onChanged(v);
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _StatusPill extends StatelessWidget {
  final String label;
  final bool active;
  final Color accent;
  final Color muted;

  const _StatusPill({
    required this.label,
    required this.active,
    required this.accent,
    required this.muted,
  });

  @override
  Widget build(BuildContext context) {
    final color = active ? accent : muted;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.35), width: 0.8),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}
