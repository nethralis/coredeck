import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/apps_service.dart';
import '../../core/connection_manager.dart';
import '../../widgets/glass_dialog.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/tactile_press.dart';

Future<void> showBrowserAppsSheet(
  BuildContext context,
  ConnectionManager connectionManager, {
  int initialSegment = 0, // 0 = Helium / Browser, 1 = WhatsApp Web
}) {
  return showGlassBottomSheet<void>(
    context: context,
    heightFactor: 0.90,
    builder: (_) => _BrowserAppsSheetBody(
      connectionManager: connectionManager,
      initialSegment: initialSegment,
    ),
  );
}

class _BrowserAppsSheetBody extends StatefulWidget {
  final ConnectionManager connectionManager;
  final int initialSegment;

  const _BrowserAppsSheetBody({
    required this.connectionManager,
    required this.initialSegment,
  });

  @override
  State<_BrowserAppsSheetBody> createState() => _BrowserAppsSheetBodyState();
}

class _BrowserAppsSheetBodyState extends State<_BrowserAppsSheetBody> {
  late final AppsService _apps = AppsService(widget.connectionManager);
  final TextEditingController _clickTextCtrl = TextEditingController();
  final TextEditingController _waReplyCtrl = TextEditingController();

  late int _segment = widget.initialSegment;
  bool _connected = false;
  String _browserName = 'Helium / Browser';
  List<BrowserTabItem> _tabs = const [];
  String? _summaryTitle;
  String? _summaryText;
  String? _waChatName;
  List<WhatsAppMessageItem> _waMessages = const [];

  bool _loading = true;
  bool _busy = false;
  bool _showSetup = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    _clickTextCtrl.dispose();
    _waReplyCtrl.dispose();
    super.dispose();
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(milliseconds: 1900)),
    );
  }

  Future<void> _refresh() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final st = await _apps.getBrowserStatus();
      if (!mounted) return;
      _connected = st.connected;
      _browserName = st.browserName;

      if (_connected) {
        if (_segment == 0) {
          final res = await _apps.listBrowserTabs();
          _tabs = res.tabs;
          if (!res.ok) _error = res.error;
        } else {
          final wa = await _apps.readWhatsAppMessages();
          _waChatName = wa.chatName;
          _waMessages = wa.messages;
          if (!wa.ok) _error = wa.error;
        }
      } else {
        _showSetup = true;
      }

      if (mounted) setState(() => _loading = false);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _copyExtensionToken() async {
    try {
      final token = await _apps.getBrowserExtensionToken();
      await Clipboard.setData(ClipboardData(text: token));
      HapticFeedback.selectionClick();
      _snack('Token Extension disalin. Paste ke popup CoreDeck Bridge di Helium.');
    } catch (e) {
      _snack('Gagal mengambil token: $e');
    }
  }

  Future<void> _domAction(String action, {Map<String, dynamic>? extra}) async {
    if (_busy) return;
    HapticFeedback.selectionClick();
    setState(() => _busy = true);
    try {
      final res = await _apps.sendBrowserCommand('dom_action', payload: {
        'action': action,
        ...?extra,
      });
      if (!mounted) return;
      setState(() => _busy = false);
      _snack(res.message);
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      _snack('Gagal: $e');
    }
  }

  Future<void> _summarizePage() async {
    if (_busy) return;
    HapticFeedback.mediumImpact();
    setState(() => _busy = true);
    try {
      final res = await _apps.summarizeActivePage();
      if (!mounted) return;
      setState(() {
        _busy = false;
        if (res.ok) {
          _summaryTitle = res.title;
          _summaryText = res.summary;
        }
      });
      if (!res.ok) _snack(res.error ?? 'Gagal merangkum halaman.');
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      _snack('Gagal merangkum: $e');
    }
  }

  Future<void> _confirmAndSendWhatsApp() async {
    final text = _waReplyCtrl.text.trim();
    if (text.isEmpty || _busy) return;
    HapticFeedback.mediumImpact();

    final confirmed = await showGlassConfirmDialog(
      context: context,
      title: 'Konfirmasi Kirim WhatsApp',
      icon: Icons.send_rounded,
      cancelLabel: 'Batal',
      confirmLabel: 'Kirim',
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Kirim pesan ke "${_waChatName ?? 'Chat Aktif'}" di WhatsApp Web?',
            style: const TextStyle(fontSize: 12.5, color: GlassDialogTokens.textMuted),
          ),
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: GlassDialogTokens.fieldFill,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: GlassDialogTokens.hairline),
            ),
            child: Text(
              text,
              style: const TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w500,
                color: GlassDialogTokens.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );

    if (confirmed != true) return;
    setState(() => _busy = true);
    try {
      final res = await _apps.sendWhatsAppReplyConfirmed(text);
      if (!mounted) return;
      setState(() => _busy = false);
      if (res.ok) {
        _waReplyCtrl.clear();
        _snack('Pesan WhatsApp terkirim.');
        Future<void>.delayed(const Duration(milliseconds: 500), () {
          if (mounted) _refresh();
        });
      } else {
        _snack(res.error ?? 'Gagal mengirim pesan.');
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _busy = false);
      _snack('Gagal mengirim: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.primary;
    final muted = theme.colorScheme.secondary;
    final errorColor = theme.colorScheme.error;

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
          child: Row(
            children: [
              Icon(_segment == 0 ? Icons.public_rounded : Icons.chat_outlined, size: 20, color: accent),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _segment == 0 ? _browserName : 'WhatsApp Web',
                      style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700),
                    ),
                    Text(
                      _connected
                          ? 'Extension aktif · 0 kuota Vision'
                          : 'Extension belum terhubung (127.0.0.1:51820)',
                      style: TextStyle(fontSize: 11, color: _connected ? accent : muted),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'Panduan & Token Extension',
                onPressed: () {
                  HapticFeedback.selectionClick();
                  setState(() => _showSetup = !_showSetup);
                },
                icon: Icon(Icons.key_rounded, size: 19, color: _showSetup ? accent : muted),
              ),
              IconButton(
                onPressed: () {
                  HapticFeedback.selectionClick();
                  _refresh();
                },
                icon: const Icon(Icons.refresh_rounded, size: 20),
              ),
              IconButton(
                onPressed: () {
                  HapticFeedback.selectionClick();
                  Navigator.of(context).pop();
                },
                icon: const Icon(Icons.close_rounded, size: 20),
              ),
            ],
          ),
        ),

        // Double-Bezel plain sub-navbar: Helium / Browser | WhatsApp Web (zero bulky pills)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
          child: _BrowserSubNavBar(
            selectedIndex: _segment,
            accent: accent,
            muted: muted,
            onSelected: (idx) {
              if (_segment == idx) return;
              setState(() => _segment = idx);
              _refresh();
            },
          ),
        ),

        if (_showSetup)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: Card(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(color: accent.withValues(alpha: 0.4)),
              ),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Setup CoreDeck Browser Extension (3 Langkah)',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '1. Buka chrome://extensions di Helium lalu aktifkan Developer mode.\n'
                      '2. Klik Load unpacked lalu pilih folder browser-extension CoreDeck.\n'
                      '3. Salin token lokal di bawah ini dan tempel ke popup extension.',
                      style: TextStyle(fontSize: 11.5, color: muted, height: 1.4),
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed: _copyExtensionToken,
                        icon: const Icon(Icons.copy_rounded, size: 16),
                        label: const Text('Copy Auth Token Lokal'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),

        Divider(height: 1, color: theme.dividerColor),

        Expanded(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : !_connected
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          'Pasang CoreDeck Browser Extension di Helium/Chrome lalu masukkan token lokal untuk kontrol tab, DOM, dan WhatsApp Web tanpa kuota Vision.',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 12.5, color: muted, height: 1.45),
                        ),
                      ),
                    )
                  : _segment == 0
                      ? _buildBrowserPanel(theme, accent, muted, errorColor)
                      : _buildWhatsAppPanel(theme, accent, muted),
        ),
      ],
    );
  }

  Widget _buildBrowserPanel(ThemeData theme, Color accent, Color muted, Color errorColor) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
      children: [
        Text(
          'Kontrol Halaman',
          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: muted),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _ActionChipBtn(icon: Icons.play_arrow_rounded, label: 'Play/Pause', onTap: () => _domAction('play_pause')),
            _ActionChipBtn(icon: Icons.thumb_up_outlined, label: 'Like', onTap: () => _domAction('like')),
            _ActionChipBtn(icon: Icons.skip_next_rounded, label: 'Next', onTap: () => _domAction('next')),
            _ActionChipBtn(icon: Icons.skip_previous_rounded, label: 'Prev', onTap: () => _domAction('prev')),
            _ActionChipBtn(icon: Icons.arrow_downward_rounded, label: 'Scroll Down', onTap: () => _domAction('scroll_down')),
            _ActionChipBtn(icon: Icons.arrow_upward_rounded, label: 'Scroll Up', onTap: () => _domAction('scroll_up')),
            _ActionChipBtn(icon: Icons.ondemand_video_rounded, label: 'Video #1', onTap: () => _domAction('click_video', extra: {'index': 1})),
            _ActionChipBtn(icon: Icons.ondemand_video_rounded, label: 'Video #2', onTap: () => _domAction('click_video', extra: {'index': 2})),
            _ActionChipBtn(icon: Icons.summarize_outlined, label: 'Rangkum Halaman', accent: accent, onTap: _summarizePage),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _clickTextCtrl,
                decoration: const InputDecoration(
                  hintText: 'Klik tombol/link berdasarkan teks...',
                  isDense: true,
                ),
                onSubmitted: (v) {
                  if (v.trim().isNotEmpty) {
                    _domAction('click_text', extra: {'text': v.trim()});
                    _clickTextCtrl.clear();
                  }
                },
              ),
            ),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: _busy
                  ? null
                  : () {
                      final q = _clickTextCtrl.text.trim();
                      if (q.isNotEmpty) {
                        _domAction('click_text', extra: {'text': q});
                        _clickTextCtrl.clear();
                      }
                    },
              child: const Text('Klik'),
            ),
          ],
        ),

        if (_summaryText != null) ...[
          const SizedBox(height: 12),
          Card(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: accent.withValues(alpha: 0.45)),
            ),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.auto_awesome_rounded, size: 16, color: accent),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          _summaryTitle?.isNotEmpty == true ? _summaryTitle! : 'Ringkasan Halaman',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                        ),
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        onPressed: () => setState(() => _summaryText = null),
                        icon: const Icon(Icons.close_rounded, size: 16),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(_summaryText!, style: const TextStyle(fontSize: 12.5, height: 1.45)),
                ],
              ),
            ),
          ),
        ],

        const SizedBox(height: 16),
        Text(
          'Tab Terbuka (${_tabs.length})',
          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: muted),
        ),
        const SizedBox(height: 8),
        for (final t in _tabs) ...[
          Card(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(11),
              side: BorderSide(color: t.active ? accent : theme.dividerColor, width: t.active ? 1.4 : 1),
            ),
            child: ListTile(
              dense: true,
              leading: Icon(
                t.audible ? Icons.volume_up_rounded : Icons.tab_rounded,
                size: 18,
                color: t.active ? accent : muted,
              ),
              title: Text(
                t.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13, fontWeight: t.active ? FontWeight.w700 : FontWeight.w600),
              ),
              subtitle: Text(
                t.url,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: muted),
              ),
              trailing: IconButton(
                tooltip: 'Tutup Tab',
                onPressed: () async {
                  await _apps.sendBrowserCommand('close_tab', payload: {'tabId': t.id});
                  _refresh();
                },
                icon: Icon(Icons.close_rounded, size: 18, color: errorColor),
              ),
              onTap: () async {
                await _apps.sendBrowserCommand('switch_tab', payload: {'tabId': t.id});
                _refresh();
              },
            ),
          ),
          const SizedBox(height: 6),
        ],
      ],
    );
  }

  Widget _buildWhatsAppPanel(ThemeData theme, Color accent, Color muted) {
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(_error!, textAlign: TextAlign.center, style: TextStyle(fontSize: 13, color: muted)),
        ),
      );
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
          child: Row(
            children: [
              Icon(Icons.person_outline_rounded, size: 18, color: accent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _waChatName ?? 'WhatsApp Web',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
                ),
              ),
              Text(
                '${_waMessages.length} pesan terakhir',
                style: TextStyle(fontSize: 11, color: muted),
              ),
            ],
          ),
        ),
        Expanded(
          child: _waMessages.isEmpty
              ? Center(
                  child: Text(
                    'Buka salah satu chat di tab WhatsApp Web PC lalu tap Refresh.',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12.5, color: muted),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
                  itemCount: _waMessages.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 6),
                  itemBuilder: (_, idx) {
                    final m = _waMessages[idx];
                    return Align(
                      alignment: m.outgoing ? Alignment.centerRight : Alignment.centerLeft,
                      child: Container(
                        constraints: const BoxConstraints(maxWidth: 290),
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        decoration: BoxDecoration(
                          color: m.outgoing
                              ? accent.withValues(alpha: 0.16)
                              : theme.colorScheme.surface,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: m.outgoing ? accent.withValues(alpha: 0.45) : theme.dividerColor,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              m.time.isNotEmpty ? '${m.sender} · ${m.time}' : m.sender,
                              style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: muted),
                            ),
                            const SizedBox(height: 3),
                            Text(m.text, style: const TextStyle(fontSize: 13, height: 1.35)),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 14),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _waReplyCtrl,
                  decoration: const InputDecoration(
                    hintText: 'Tulis balasan (akan minta konfirmasi)...',
                    isDense: true,
                  ),
                  onSubmitted: (_) => _confirmAndSendWhatsApp(),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _busy ? null : _confirmAndSendWhatsApp,
                icon: const Icon(Icons.send_rounded, size: 16),
                label: const Text('Kirim'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _BrowserSubNavBar extends StatelessWidget {
  final int selectedIndex;
  final Color accent;
  final Color muted;
  final ValueChanged<int> onSelected;

  const _BrowserSubNavBar({
    required this.selectedIndex,
    required this.accent,
    required this.muted,
    required this.onSelected,
  });

  static const _tabs = [
    (icon: Icons.tab_rounded, label: 'Helium / Browser'),
    (icon: Icons.chat_bubble_outline_rounded, label: 'WhatsApp Web'),
  ];

  @override
  Widget build(BuildContext context) {
    return GlassSurface(
      enableBlur: false,
      showShadow: false,
      borderRadius: BorderRadius.circular(20),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 3),
      child: SizedBox(
        height: 38,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragEnd: (details) {
            final v = details.primaryVelocity ?? 0.0;
            if (v < -180 && selectedIndex == 0) {
              HapticFeedback.selectionClick();
              onSelected(1);
            } else if (v > 180 && selectedIndex == 1) {
              HapticFeedback.selectionClick();
              onSelected(0);
            } else {
              HapticFeedback.selectionClick();
            }
          },
          child: Row(
            children: [
              for (int i = 0; i < _tabs.length; i++)
                Expanded(
                  child: TactilePress(
                    onTap: () {
                      HapticFeedback.selectionClick();
                      onSelected(i);
                    },
                    pressedScale: 0.96,
                    haptic: TactileHaptic.none,
                    child: Center(
                      child: AnimatedScale(
                        duration: const Duration(milliseconds: 160),
                        curve: Curves.easeOutCubic,
                        scale: selectedIndex == i ? 1.03 : 1.0,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              _tabs[i].icon,
                              size: 15,
                              color: selectedIndex == i ? accent : muted,
                            ),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                _tabs[i].label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: selectedIndex == i
                                      ? FontWeight.w600
                                      : FontWeight.w500,
                                  color: selectedIndex == i ? accent : muted,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ActionChipBtn extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color? accent;
  final VoidCallback onTap;

  const _ActionChipBtn({
    required this.icon,
    required this.label,
    this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final fg = accent ?? theme.colorScheme.onSurface;
    return TactilePress(
      onTap: onTap,
      pressedScale: 0.95,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
        decoration: BoxDecoration(
          color: accent != null ? accent!.withValues(alpha: 0.14) : theme.colorScheme.surface,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: accent != null
                ? accent!.withValues(alpha: 0.4)
                : theme.dividerColor.withValues(alpha: 0.72),
            width: 0.9,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 15, color: fg),
            const SizedBox(width: 5),
            Text(label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: fg)),
          ],
        ),
      ),
    );
  }
}
