import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../core/whatsapp_controller.dart';
import '../../widgets/glass_dialog.dart';

enum _PairMethod { qr, phoneCode }

/// WhatsApp Multi-Device pairing view:
/// - Mandatory opt-in anti-ban disclaimer checkbox BEFORE linking.
/// - Toggleable QR Code (`qr_flutter`) and 8-digit Pairing Code (`XXXX-XXXX`).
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

  @override
  void dispose() {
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
                  'Hubungkan WhatsApp',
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
                          'Mode aman anti-ban',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: GlassDialogTokens.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 6),
                        const Text(
                          'Klien ini memakai protokol perangkat tertaut resmi tanpa auto-reply dan tanpa broadcast massal. Batas kirim 15 pesan per menit dan forward maksimal 5 chat.',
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
                          onChanged: (v) => ctrl.setDisclaimerAccepted(v == true),
                          title: const Text(
                            'Saya paham dan akan memakai akun secara wajar.',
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
                      label: Text('Kode 8 digit'),
                      icon: Icon(Icons.pin_outlined, size: 18),
                    ),
                  ],
                  selected: {_method},
                  onSelectionChanged: (s) => setState(() => _method = s.first),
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
                    style: const TextStyle(fontSize: 12, color: Color(0xFFF87171)),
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
              accepted ? 'Tekan tombol di bawah untuk membuat QR.' : 'Centang persetujuan terlebih dahulu.',
              style: const TextStyle(fontSize: 13, color: GlassDialogTokens.textMuted),
            ),
          ),
        const SizedBox(height: 12),
        FilledButton(
          key: const ValueKey('wa_generate_qr_btn'),
          onPressed: (!accepted || _busy) ? null : _requestQr,
          child: Text(_busy ? 'Membuat QR...' : (qr != null ? 'Buat ulang QR' : 'Tampilkan QR Code')),
        ),
      ],
    );
  }

  Widget _buildCodeSection(WhatsAppController ctrl, bool accepted, Color accent) {
    final code = ctrl.pairingCode;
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
            labelText: 'Nomor WhatsApp',
            hintText: '6281234567890',
          ),
        ),
        const SizedBox(height: 12),
        if (code != null && code.isNotEmpty)
          Container(
            key: const ValueKey('wa_pair_code_display'),
            padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 12),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: GlassDialogTokens.cardFill,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: accent.withValues(alpha: 0.5)),
            ),
            child: Text(
              code,
              style: const TextStyle(
                fontSize: 24,
                fontWeight: FontWeight.w600,
                letterSpacing: 3,
                color: GlassDialogTokens.textPrimary,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ),
        const SizedBox(height: 12),
        FilledButton(
          key: const ValueKey('wa_request_code_btn'),
          onPressed: (!accepted || _busy) ? null : _requestCode,
          child: Text(_busy ? 'Meminta kode...' : 'Minta kode 8 digit'),
        ),
      ],
    );
  }
}
