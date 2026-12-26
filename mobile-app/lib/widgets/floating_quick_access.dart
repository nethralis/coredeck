import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../core/clipdrop_service.dart';
import '../core/connection_manager.dart';
import '../core/deck_service.dart';
import '../core/quick_access_prefs.dart';
import '../screens/deck/audio_mixer_sheet.dart';
import '../screens/deck/touchpad_screen.dart';
import '../screens/deck/window_manager_sheet.dart';
import '../screens/media/second_screen_page.dart';

class FloatingQuickAccessOverlay extends StatefulWidget {
  final ConnectionManager connectionManager;
  final QuickAccessController controller;

  const FloatingQuickAccessOverlay({
    super.key,
    required this.connectionManager,
    required this.controller,
  });

  @override
  State<FloatingQuickAccessOverlay> createState() => _FloatingQuickAccessOverlayState();
}

class _FloatingQuickAccessOverlayState extends State<FloatingQuickAccessOverlay> {
  bool _expanded = false;
  double? _dragX;
  double? _dragY;

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(milliseconds: 1500)),
    );
  }

  Future<void> _executeAction(QuickAccessActionId actionId) async {
    setState(() => _expanded = false);
    HapticFeedback.selectionClick();

    if (!widget.connectionManager.status.isOnline) {
      _snack('PC sedang offline. Hubungkan via USB atau LAN dulu.');
      return;
    }

    final deckService = DeckService(widget.connectionManager);
    try {
      switch (actionId) {
        case QuickAccessActionId.touchpad:
          await Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => TouchpadScreen(deckService: deckService)),
          );
          break;

        case QuickAccessActionId.micMute:
          final muted = await deckService.toggleMicMute(toggle: true);
          _snack(muted ? 'Mikrofon PC di-mute' : 'Mikrofon PC aktif');
          break;

        case QuickAccessActionId.screenshot:
          _snack('Mengambil screenshot PC...');
          final clipService = ClipDropService(widget.connectionManager);
          final bytes = await clipService.captureScreenshot();
          final dir = await getTemporaryDirectory();
          final file = File('${dir.path}/coredeck_quick_ss_${DateTime.now().millisecondsSinceEpoch}.jpg');
          await file.writeAsBytes(bytes, flush: true);
          await Share.shareXFiles([XFile(file.path)], text: 'CoreDeck PC Screenshot');
          break;

        case QuickAccessActionId.windows:
          await showWindowManagerSheet(context, deckService);
          break;

        case QuickAccessActionId.lockPc:
          await deckService.sendPowerAction('lock');
          _snack('Windows dikunci.');
          break;

        case QuickAccessActionId.audioMixer:
          await showAudioMixerSheet(context, deckService);
          break;

        case QuickAccessActionId.secondScreen:
          await Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => SecondScreenPage(connectionManager: widget.connectionManager),
            ),
          );
          break;

        case QuickAccessActionId.playPause:
          deckService.sendKeyboardCombo(const ['MEDIA_PLAY_PAUSE']);
          _snack('Media Play/Pause dikirim');
          break;
      }
    } catch (e) {
      _snack('Gagal: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([widget.controller, widget.connectionManager]),
      builder: (context, _) {
        if (!widget.controller.enabled || !widget.connectionManager.isPaired) {
          return const SizedBox.shrink();
        }

        final theme = Theme.of(context);
        final isDark = theme.brightness == Brightness.dark;
        final accent = theme.colorScheme.primary;
        final online = widget.connectionManager.status.isOnline;

        return LayoutBuilder(
          builder: (context, constraints) {
            const btnSize = 50.0;
            final maxW = constraints.maxWidth;
            final maxH = constraints.maxHeight;
            final left = (_dragX ?? (widget.controller.normX * maxW - btnSize / 2))
                .clamp(10.0, (maxW - btnSize - 10.0).clamp(10.0, maxW));
            final top = (_dragY ?? (widget.controller.normY * maxH - btnSize / 2))
                .clamp(10.0, (maxH - btnSize - 12.0).clamp(10.0, maxH));

            final openLeftSide = left > maxW * 0.5;
            final openUpward = top > maxH * 0.45;
            final actions = widget.controller.actions;

            return Stack(
              children: [
                if (_expanded)
                  Positioned.fill(
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => setState(() => _expanded = false),
                      child: Container(
                        color: Colors.black.withValues(alpha: isDark ? 0.35 : 0.15),
                      ),
                    ),
                  ),

                // Expandable Action List anchored near the floating button
                if (_expanded)
                  Positioned(
                    left: openLeftSide ? null : left,
                    right: openLeftSide ? (maxW - left - btnSize) : null,
                    top: openUpward ? null : (top + btnSize + 10),
                    bottom: openUpward ? (maxH - top + 10) : null,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxHeight: maxH * 0.65),
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment:
                              openLeftSide ? CrossAxisAlignment.end : CrossAxisAlignment.start,
                          children: [
                            for (final actionId in actions) ...[
                              _QuickActionPill(
                                meta: quickAccessMetaFor(actionId),
                                accent: accent,
                                enabled: online,
                                onTap: () => _executeAction(actionId),
                              ),
                              const SizedBox(height: 8),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),

                // Draggable Floating Trigger Button
                Positioned(
                  left: left,
                  top: top,
                  child: GestureDetector(
                    onTap: () {
                      HapticFeedback.selectionClick();
                      setState(() => _expanded = !_expanded);
                    },
                    onPanStart: (_) {
                      setState(() {
                        _expanded = false;
                        _dragX = left;
                        _dragY = top;
                      });
                    },
                    onPanUpdate: (d) {
                      setState(() {
                        _dragX = ((_dragX ?? left) + d.delta.dx)
                            .clamp(10.0, (maxW - btnSize - 10.0).clamp(10.0, maxW));
                        _dragY = ((_dragY ?? top) + d.delta.dy)
                            .clamp(10.0, (maxH - btnSize - 12.0).clamp(10.0, maxH));
                      });
                    },
                    onPanEnd: (_) {
                      final finalX = ((_dragX ?? left) + btnSize / 2) / maxW;
                      final finalY = ((_dragY ?? top) + btnSize / 2) / maxH;
                      setState(() {
                        _dragX = null;
                        _dragY = null;
                      });
                      widget.controller.setNormalizedPosition(finalX, finalY);
                    },
                    child: Container(
                      width: btnSize,
                      height: btnSize,
                      decoration: BoxDecoration(
                        color: _expanded
                            ? accent
                            : theme.colorScheme.surface.withValues(alpha: 0.96),
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: _expanded
                              ? accent
                              : (online ? accent.withValues(alpha: 0.55) : theme.dividerColor),
                          width: 1.4,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: isDark ? 0.45 : 0.14),
                            blurRadius: 14,
                            offset: const Offset(0, 4),
                          ),
                        ],
                      ),
                      child: Icon(
                        _expanded ? Icons.close_rounded : Icons.bolt_rounded,
                        size: 22,
                        color: _expanded
                            ? Colors.white
                            : (online ? accent : theme.colorScheme.secondary),
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }
}

class _QuickActionPill extends StatelessWidget {
  final QuickAccessActionMeta meta;
  final Color accent;
  final bool enabled;
  final VoidCallback onTap;

  const _QuickActionPill({
    required this.meta,
    required this.accent,
    required this.enabled,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return Material(
      color: theme.colorScheme.surface,
      borderRadius: BorderRadius.circular(12),
      elevation: 0,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: theme.dividerColor, width: 1),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: isDark ? 0.35 : 0.08),
                blurRadius: 10,
                offset: const Offset(0, 3),
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                meta.icon,
                size: 18,
                color: enabled ? accent : theme.colorScheme.secondary,
              ),
              const SizedBox(width: 8),
              Text(
                meta.label,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: enabled ? null : theme.colorScheme.secondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
