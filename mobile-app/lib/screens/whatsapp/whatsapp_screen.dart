import 'package:flutter/material.dart';

import '../../core/connection_manager.dart';
import '../../core/jarvis_controller.dart';
import '../../core/whatsapp_controller.dart';
import '../../core/whatsapp_service.dart';
import '../../widgets/glass_dialog.dart';
import 'whatsapp_chat_list_view.dart';
import 'whatsapp_chat_room_screen.dart';
import 'whatsapp_pairing_view.dart';
import 'whatsapp_widgets.dart';

/// Main WhatsApp Client screen (CoreDeck v0.23.0):
/// - Shows Pairing View (opt-in disclaimer + QR / 8-digit code) when unlinked
/// - Shows 120fps Glass Chat List View when linked
/// - Renders Nara Confirmation Card whenever Nara proposes a WA draft reply (never auto-sends)
class WhatsAppScreen extends StatefulWidget {
  final ConnectionManager? connectionManager;
  final JarvisController? jarvisController;
  final WhatsAppController? controllerOverride;
  final bool showInlineConfirmCard;

  const WhatsAppScreen({
    super.key,
    this.connectionManager,
    this.jarvisController,
    this.controllerOverride,
    this.showInlineConfirmCard = true,
  });

  @override
  State<WhatsAppScreen> createState() => _WhatsAppScreenState();
}

class _WhatsAppScreenState extends State<WhatsAppScreen> {
  late final WhatsAppController _controller;
  late final bool _ownsController;

  @override
  void initState() {
    super.initState();
    if (widget.controllerOverride != null) {
      _controller = widget.controllerOverride!;
      _ownsController = false;
    } else {
      final cm = widget.connectionManager!;
      _controller = WhatsAppController(
        api: WhatsAppService(cm),
        connectionManager: cm,
      );
      _ownsController = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _controller.refreshStatus();
      });
    }
    _controller.addListener(_rebuild);
    widget.jarvisController?.addListener(_rebuild);
  }

  @override
  void dispose() {
    _controller.removeListener(_rebuild);
    widget.jarvisController?.removeListener(_rebuild);
    if (_ownsController) {
      _controller.dispose();
    }
    super.dispose();
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final pendingWa = widget.jarvisController?.pendingWaSend;
    final paired = _controller.status.paired;

    return Theme(
      data: GlassDialogTokens.darkOverlayTheme(context),
      child: Scaffold(
        backgroundColor: const Color(0xFF0A0D12),
        appBar: AppBar(
          backgroundColor: GlassDialogTokens.surfaceBase,
          surfaceTintColor: Colors.transparent,
          title: const Text(
            'WhatsApp',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
          ),
          actions: [
            IconButton(
              tooltip: 'Muat ulang status',
              onPressed: _controller.loadingStatus ? null : _controller.refreshStatus,
              icon: const Icon(Icons.refresh_rounded, size: 20),
            ),
            if (paired)
              IconButton(
                key: const ValueKey('wa_logout_btn'),
                tooltip: 'Putuskan perangkat',
                onPressed: () async {
                  final ok = await showDialog<bool>(
                    context: context,
                    builder: (ctx) => GlassDialogShell(
                      maxWidth: 360,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Putuskan WhatsApp',
                            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: GlassDialogTokens.textPrimary),
                          ),
                          const SizedBox(height: 8),
                          const Text(
                            'Sesi perangkat tertaut di PC akan dihapus dan Anda perlu menautkan ulang.',
                            style: TextStyle(fontSize: 13, color: GlassDialogTokens.textMuted),
                          ),
                          const SizedBox(height: 16),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Batal')),
                              const SizedBox(width: 8),
                              FilledButton(
                                style: FilledButton.styleFrom(backgroundColor: const Color(0xFFDC2626)),
                                onPressed: () => Navigator.of(ctx).pop(true),
                                child: const Text('Putuskan'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  );
                  if (ok == true) {
                    await _controller.logout();
                  }
                },
                icon: const Icon(Icons.logout_rounded, size: 20),
              ),
          ],
        ),
        body: Column(
          children: [
            if (widget.showInlineConfirmCard && pendingWa != null && widget.jarvisController != null)
              WhatsAppNaraConfirmCard(
                pending: pendingWa,
                onConfirm: (finalText) async {
                  await widget.jarvisController!.confirmPendingWaSend(
                    editedText: finalText,
                    apiOverride: _controller.api,
                  );
                },
                onCancel: () => widget.jarvisController!.cancelPendingWaSend(),
              ),
            Expanded(
              child: paired
                  ? WhatsAppChatListView(
                      controller: _controller,
                      connectionManager: widget.connectionManager,
                      onOpenChat: (chat) {
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => WhatsAppChatRoomScreen(
                              controller: _controller,
                              chat: chat,
                              connectionManager: widget.connectionManager,
                            ),
                          ),
                        );
                      },
                    )
                  : WhatsAppPairingView(controller: _controller),
            ),
          ],
        ),
      ),
    );
  }
}
