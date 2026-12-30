import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/apps_service.dart';
import '../../core/connection_manager.dart';
import '../../core/deck_service.dart';
import '../../core/jarvis_controller.dart';
import '../../core/phone_mic_controller.dart';
import '../../widgets/tactile_press.dart';
import '../deck/discord_sheet.dart';
import '../whatsapp/whatsapp_screen.dart';
import 'browser_apps_sheet.dart';
import 'obs_sheet.dart';
import 'refryt_sheet.dart';
import 'task_manager_sheet.dart';

class AppsScreen extends StatefulWidget {
  final ConnectionManager connectionManager;
  final PhoneMicController phoneMicController;
  final JarvisController? jarvisController;

  const AppsScreen({
    super.key,
    required this.connectionManager,
    required this.phoneMicController,
    this.jarvisController,
  });

  @override
  State<AppsScreen> createState() => _AppsScreenState();
}

class _AppsScreenState extends State<AppsScreen> {
  late final DeckService _deckService = DeckService(widget.connectionManager);
  late final AppsService _appsService = AppsService(widget.connectionManager);

  String? _refrytNowPlaying;
  bool _refrytRunning = false;
  bool _refrytPlaying = false;
  bool _browserExtConnected = false;

  @override
  void initState() {
    super.initState();
    widget.connectionManager.addListener(_onConnChange);
    if (widget.connectionManager.status.isOnline) {
      _loadQuickBadges();
    }
  }

  @override
  void dispose() {
    widget.connectionManager.removeListener(_onConnChange);
    super.dispose();
  }

  void _onConnChange() {
    if (widget.connectionManager.status.isOnline) {
      _loadQuickBadges();
    }
  }

  Future<void> _loadQuickBadges() async {
    try {
      final results = await Future.wait([
        _appsService.getRefrytSnapshot().catchError((_) => const RefrytSnapshot(
              installed: false,
              currentIndex: -1,
              positionSec: 0,
              volumePercent: 50,
              muted: false,
              shuffle: false,
              repeat: 'off',
              queue: [],
              liked: [],
            )),
        _appsService.getBrowserStatus().catchError((_) => (
              connected: false,
              browserName: 'Helium / Browser',
              tokenHint: '',
            )),
      ]);
      if (!mounted) return;
      final refryt = results[0] as RefrytSnapshot;
      final br = results[1] as ({bool connected, String browserName, String tokenHint});
      setState(() {
        _refrytRunning = refryt.isRunning;
        _refrytPlaying = refryt.isRunning && refryt.isPlaying;
        _refrytNowPlaying = refryt.isRunning ? refryt.nowPlaying?.title : null;
        _browserExtConnected = br.connected;
      });
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final muted = theme.colorScheme.secondary;
    final online = widget.connectionManager.status.isOnline;

    final topPad = MediaQuery.paddingOf(context).top;

    return RefreshIndicator(
      edgeOffset: topPad,
      onRefresh: _loadQuickBadges,
      child: ShaderMask(
        key: const ValueKey('apps_screen_top_feathered_mask'),
        blendMode: BlendMode.dstIn,
        shaderCallback: (Rect bounds) {
          final h = bounds.height <= 0 ? 1.0 : bounds.height;
          final fadeStart = ((topPad - 18.0).clamp(0.0, h) / h).clamp(0.0, 0.30);
          final fadeEnd = ((topPad + 16.0).clamp(1.0, h) / h).clamp(fadeStart + 0.02, 0.38);
          return LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: const [
              Colors.transparent,
              Color(0x99FFFFFF),
              Colors.white,
              Colors.white,
            ],
            stops: [
              0.0,
              fadeStart + (fadeEnd - fadeStart) * 0.45,
              fadeEnd,
              1.0,
            ],
          ).createShader(bounds);
        },
        child: ListView(
          padding: EdgeInsets.fromLTRB(16, topPad + 12, 16, 112),
        children: [
          Text(
            'Integrasi Aplikasi PC',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.1,
              color: muted,
            ),
          ),
          const SizedBox(height: 10),

          _AppIntegrationTile(
            icon: Icons.headset_mic_rounded,
            title: 'Discord',
            subtitle: 'Server favorit, channel voice, mute & deafen',
            accent: accent,
            enabled: online,
            onTap: () => showDiscordControlSheet(context, _deckService),
          ),
          const SizedBox(height: 8),

          _AppIntegrationTile(
            icon: Icons.library_music_rounded,
            title: 'Refryt',
            subtitle: _refrytRunning && _refrytNowPlaying != null
                ? '${_refrytPlaying ? "Playing" : "Paused"}: $_refrytNowPlaying'
                : 'SMTC live seek, per-app volume, Queue/Liked/Recent & Launch/Close',
            liveBadge: _refrytRunning ? (_refrytPlaying ? 'Playing' : 'Paused') : null,
            accent: accent,
            enabled: online,
            onTap: () => showRefrytSheet(context, widget.connectionManager),
          ),
          const SizedBox(height: 8),

          _AppIntegrationTile(
            icon: Icons.forum_rounded,
            title: 'WhatsApp',
            subtitle: 'Client penuh (QR/Code, FTS5 Search, VN/PTT, ClipDrop & Nara AI)',
            liveBadge: 'v0.23',
            accent: accent,
            enabled: online,
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => WhatsAppScreen(
                  connectionManager: widget.connectionManager,
                  jarvisController: widget.jarvisController,
                  showInlineConfirmCard: false,
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),

          _AppIntegrationTile(
            icon: Icons.public_rounded,
            title: 'Helium / Browser',
            subtitle: 'Kontrol tab, klik elemen, Like/Next & rangkum halaman',
            liveBadge: _browserExtConnected ? 'Terhubung' : null,
            accent: accent,
            enabled: online,
            onTap: () => showBrowserAppsSheet(context, widget.connectionManager, initialSegment: 0),
          ),
          const SizedBox(height: 8),

          _AppIntegrationTile(
            icon: Icons.chat_bubble_outline_rounded,
            title: 'WhatsApp Web',
            subtitle: 'Baca pesan terbaru & balas dengan konfirmasi Kirim',
            liveBadge: _browserExtConnected ? 'Siap' : null,
            accent: accent,
            enabled: online,
            onTap: () => showBrowserAppsSheet(context, widget.connectionManager, initialSegment: 1),
          ),
          const SizedBox(height: 8),

          _AppIntegrationTile(
            icon: Icons.memory_rounded,
            title: 'Task Manager',
            subtitle: 'Proses terberat, Not Responding & Force Close aman',
            accent: accent,
            enabled: online,
            onTap: () => showTaskManagerSheet(context, widget.connectionManager),
          ),
          const SizedBox(height: 8),

          _AppIntegrationTile(
            icon: Icons.videocam_rounded,
            title: 'OBS Studio',
            subtitle: 'Virtual Cam, copy URL webcam & Start/Stop Stream',
            accent: accent,
            enabled: online,
            onTap: () => showObsControlSheet(context, widget.connectionManager),
          ),

          const SizedBox(height: 20),
          Text(
            'Perangkat Audio',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.1,
              color: muted,
            ),
          ),
          const SizedBox(height: 10),

          AnimatedBuilder(
            animation: widget.phoneMicController,
            builder: (ctx, _) {
              final mic = widget.phoneMicController;
              final active = mic.isActive;
              return Card(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                  side: BorderSide(
                    color: active ? accent : theme.dividerColor,
                    width: active ? 1.5 : 1,
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 38,
                            height: 38,
                            decoration: BoxDecoration(
                              color: accent.withValues(alpha: active ? 0.20 : 0.12),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Icon(
                              active ? Icons.mic_rounded : Icons.mic_none_rounded,
                              size: 20,
                              color: accent,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'Phone-as-Mic',
                                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  active
                                      ? '${mic.deviceName} (${mic.loopbackEnabled ? "Loopback ON" : "No loopback"})'
                                      : 'Mic HP sebagai input laptop tanpa gema speaker',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 11.5, color: active ? accent : muted),
                                ),
                              ],
                            ),
                          ),
                          Switch(
                            value: active,
                            onChanged: !online || mic.isConnecting
                                ? null
                                : (_) async {
                                    HapticFeedback.mediumImpact();
                                    await mic.toggle();
                                    if (mic.error != null && ctx.mounted) {
                                      ScaffoldMessenger.of(ctx).showSnackBar(
                                        SnackBar(content: Text(mic.error!)),
                                      );
                                    }
                                  },
                          ),
                        ],
                      ),
                      if (active) ...[
                        const SizedBox(height: 10),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: LinearProgressIndicator(
                            value: mic.level.clamp(0.05, 1.0),
                            minHeight: 6,
                            backgroundColor: theme.dividerColor,
                            valueColor: AlwaysStoppedAnimation<Color>(accent),
                          ),
                        ),
                      ],
                      const SizedBox(height: 10),
                      Divider(height: 1, color: theme.dividerColor),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Icon(
                            mic.loopbackEnabled
                                ? Icons.volume_up_rounded
                                : Icons.volume_off_rounded,
                            size: 16,
                            color: mic.loopbackEnabled ? accent : muted,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'Loopback ke Speaker PC',
                                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                                ),
                                Text(
                                  mic.loopbackEnabled
                                      ? 'Suara mic dipantau langsung di speaker PC'
                                      : 'Mati (input murni tanpa echo speaker)',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 11, color: muted),
                                ),
                              ],
                            ),
                          ),
                          Switch(
                            value: mic.loopbackEnabled,
                            onChanged: !online
                                ? null
                                : (enabled) async {
                                    HapticFeedback.selectionClick();
                                    await mic.setLoopback(enabled);
                                  },
                          ),
                        ],
                      ),
                      if (mic.loopbackEnabled) ...[
                        const SizedBox(height: 8),
                        Container(
                          key: const ValueKey('phone_mic_loopback_warning'),
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                          decoration: BoxDecoration(
                            color: const Color.fromRGBO(18, 22, 32, 0.55),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: const Color(0xFFF59E0B).withValues(alpha: 0.32),
                            ),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Padding(
                                padding: EdgeInsets.only(top: 1),
                                child: Icon(
                                  Icons.info_outline_rounded,
                                  size: 14,
                                  color: Color(0xFFF59E0B),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  PhoneMicController.loopbackFeedbackWarning,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    height: 1.35,
                                    color: theme.colorScheme.onSurface.withValues(alpha: 0.78),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              );
            },
          ),
        ],
      ),
      ),
    );
  }
}

class _AppIntegrationTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final String? liveBadge;
  final Color accent;
  final bool enabled;
  final VoidCallback onTap;

  const _AppIntegrationTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    this.liveBadge,
    required this.accent,
    required this.enabled,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.secondary;
    return Opacity(
      opacity: enabled ? 1.0 : 0.55,
      child: TactilePress(
        enabled: enabled,
        onTap: onTap,
        pressedScale: 0.97,
        haptic: TactileHaptic.selection,
        child: Card(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            child: Row(
              children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.11),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(icon, size: 19, color: accent),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Text(
                            title,
                            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                          ),
                          if (liveBadge != null) ...[
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                              decoration: BoxDecoration(
                                color: accent.withValues(alpha: 0.13),
                                borderRadius: BorderRadius.circular(99),
                              ),
                              child: Text(
                                liveBadge!,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: accent,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 3),
                      Text(
                        subtitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: muted, height: 1.3),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Icon(Icons.chevron_right_rounded, size: 20, color: muted),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
