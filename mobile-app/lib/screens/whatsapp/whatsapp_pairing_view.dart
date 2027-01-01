import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../core/whatsapp_controller.dart';
import '../../widgets/glass_dialog.dart';

enum _PairMethod { qr, phoneCode }

/// WhatsApp Multi-Device pairing view:
/// - Mandatory opt-in anti-ban disclaimer checkbox BEFORE linking.
/// - Toggleable QR Code (`qr_flutter`) and 8-digit Pairing Code (`XXXX-XXXX`)
///   with 1-tap copy button and clear 4-step guide.
class WhatsAppPairingView extends StatefulWidget {
  final WhatsAppController controller;

  const WhatsAppPairingView({super.key, required this.controller});

  @override
  State<WhatsAppPairingView> createState() => _WhatsAppPairingViewState();
}

class _WhatsAppPairingViewState extends State<WhatsAppPairingView> {
  _PairMethod _method = _PairMethod.qr;
  final TextEditingController _phoneCtrl = TextEditingController();
  bool _busy = false;
  bool _copied = false;
  Timer? _copiedTimer;

  @override
  void dispose() {
    _copiedTimer?.cancel();
    _phoneCtrl.dispose();
    super.dispose();
  }

  Future<void> _requestQr() async {
    setState(() => _busy = true);
    try {
      await widget.controller.startQrPairing();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _requestCode() async {
    final phone = _phoneCtrl.text.trim();
    if (phone.isEmpty) return;
    setState(() => _busy = true);
    try {
      await widget.controller.requestPairingCode(phone);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _copyCode(String formattedCode) async {
    final raw = formattedCode.replaceAll(RegExp(r'[\s-]'), '');
    await Clipboard.setData(ClipboardData(text: raw));
    HapticFeedback.lightImpact();
    _copiedTimer?.cancel();
    if (mounted) {
      setState(() => _copied = true);
      ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
          duration: Duration(seconds: 2),
          content: Text('Pairing code copied.'),
        ),
      );
    }
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  Widget _buildGuideStep(int number, List<InlineSpan> spans) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 20,
            height: 20,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.08),
              shape: BoxShape.circle,
            ),
            child: Text(
              '$number',
              style: const TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: GlassDialogTokens.textPrimary,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text.rich(
              TextSpan(
                style: const TextStyle(
                  fontSize: 12.5,
                  height: 1.4,
                  color: GlassDialogTokens.textMuted,
                ),
                children: spans,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final accent = Theme.of(context).colorScheme.primary;
    final accepted = ctrl.disclaimerAccepted;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: GlassDialogTokens.surfaceBase,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: GlassDialogTokens.hairline),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Link WhatsApp',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                    color: GlassDialogTokens.textPrimary,
                  ),
                ),
                const SizedBox(height: 12),
                Material(
                  color: GlassDialogTokens.cardFill,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                    side: const BorderSide(color: GlassDialogTokens.hairline),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Anti-ban safety mode',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: GlassDialogTokens.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 6),
                        const Text(
                          'Uses the official linked-device protocol with no auto-replies or bulk broadcasts. Rate-limited to 15 messages/min and forwarding up to 5 chats.',
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.4,
                            color: GlassDialogTokens.textMuted,
                          ),
                        ),
                        const SizedBox(height: 8),
                        CheckboxListTile(
                          key: const ValueKey('wa_disclaimer_checkbox'),
                          contentPadding: EdgeInsets.zero,
                          dense: true,
                          controlAffinity: ListTileControlAffinity.leading,
                          value: accepted,
                          onChanged: (v) {
                            HapticFeedback.selectionClick();
                            ctrl.setDisclaimerAccepted(v == true);
                          },
                          title: const Text(
                            'I understand and will use this account responsibly.',
                            style: TextStyle(fontSize: 13, color: GlassDialogTokens.textPrimary),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                SegmentedButton<_PairMethod>(
                  segments: const [
                    ButtonSegment(
                      value: _PairMethod.qr,
                      label: Text('QR Code'),
                      icon: Icon(Icons.qr_code_2, size: 18),
                    ),
                    ButtonSegment(
                      value: _PairMethod.phoneCode,
                      label: Text('8-digit code'),
                      icon: Icon(Icons.pin_outlined, size: 18),
                    ),
                  ],
                  selected: {_method},
                  onSelectionChanged: (s) {
                    HapticFeedback.selectionClick();
                    setState(() => _method = s.first);
                  },
                ),
                const SizedBox(height: 16),
                if (_method == _PairMethod.qr)
                  _buildQrSection(ctrl, accepted, accent)
                else
                  _buildCodeSection(ctrl, accepted, accent),
                if (ctrl.error != null && ctrl.error!.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(
                    ctrl.error!,
                    style: const TextStyle(fontSize: 12, color: Color(0xFFD16969)),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildQrSection(WhatsAppController ctrl, bool accepted, Color accent) {
    final qr = ctrl.pendingQr;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (qr != null && qr.isNotEmpty)
          Center(
            child: Container(
              key: const ValueKey('wa_qr_box'),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(14),
              ),
              child: QrImageView(
                data: qr,
                version: QrVersions.auto,
                size: 210,
                backgroundColor: Colors.white,
              ),
            ),
          )
        else
          Container(
            height: 120,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: GlassDialogTokens.cardFill,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: GlassDialogTokens.hairline),
            ),
            child: Text(
              accepted ? 'Tap below to generate a QR code.' : 'Accept the notice above first.',
              style: const TextStyle(fontSize: 13, color: GlassDialogTokens.textMuted),
            ),
          ),
        const SizedBox(height: 12),
        FilledButton(
          key: const ValueKey('wa_generate_qr_btn'),
          onPressed: (!accepted || _busy) ? null : _requestQr,
          child: Text(_busy ? 'Generating QR...' : (qr != null ? 'Regenerate QR' : 'Show QR code')),
        ),
      ],
    );
  }

  Widget _buildCodeSection(WhatsAppController ctrl, bool accepted, Color accent) {
    final code = ctrl.pairingCode;
    const boldStyle = TextStyle(
      fontWeight: FontWeight.w600,
      color: GlassDialogTokens.textPrimary,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          key: const ValueKey('wa_phone_input'),
          controller: _phoneCtrl,
          enabled: accepted && !_busy,
          keyboardType: TextInputType.phone,
          style: const TextStyle(color: GlassDialogTokens.textPrimary),
          decoration: const InputDecoration(
            labelText: 'WhatsApp number',
            hintText: '6281234567890',
          ),
        ),
        const SizedBox(height: 12),
        if (code != null && code.isNotEmpty) ...[
          Container(
            key: const ValueKey('wa_pair_code_display'),
            padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 14),
            decoration: BoxDecoration(
              color: GlassDialogTokens.cardFill,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: accent.withValues(alpha: 0.48)),
            ),
            child: Column(
              children: [
                Text(
                  code,
                  style: const TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 3.5,
                    color: GlassDialogTokens.textPrimary,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  key: const ValueKey('wa_copy_pair_code_btn'),
                  onPressed: () => _copyCode(code),
                  icon: Icon(_copied ? Icons.check_rounded : Icons.copy_rounded, size: 16),
                  label: Text(_copied ? 'Copied' : 'Copy code'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],
        FilledButton(
          key: const ValueKey('wa_request_code_btn'),
          onPressed: (!accepted || _busy) ? null : _requestCode,
          child: Text(_busy ? 'Requesting code...' : 'Request 8-digit code'),
        ),
        const SizedBox(height: 16),
        Container(
          key: const ValueKey('wa_pair_code_guide'),
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 4),
          decoration: BoxDecoration(
            color: GlassDialogTokens.cardFill,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: GlassDialogTokens.hairline),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'How to link with an 8-digit code',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: GlassDialogTokens.textPrimary,
                ),
              ),
              const SizedBox(height: 10),
              _buildGuideStep(1, const [
                TextSpan(text: 'Open '),
                TextSpan(text: 'WhatsApp', style: boldStyle),
                TextSpan(text: ' on your primary phone'),
              ]),
              _buildGuideStep(2, const [
                TextSpan(text: 'Tap menu '),
                TextSpan(text: '⋮', style: boldStyle),
                TextSpan(text: ' -> '),
                TextSpan(text: 'Linked devices', style: boldStyle),
              ]),
              _buildGuideStep(3, const [
                TextSpan(text: 'Tap '),
                TextSpan(text: 'Link a device', style: boldStyle),
              ]),
              _buildGuideStep(4, const [
                TextSpan(text: 'Choose '),
                TextSpan(text: '"Link with phone number instead"', style: boldStyle),
                TextSpan(text: ' and enter the code above.'),
              ]),
            ],
          ),
        ),
      ],
    );
  }
}
