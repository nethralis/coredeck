import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/connection_manager.dart';
import '../core/deck_service.dart';

/// Card for configuring Nara's AI provider (Gemini Flash primary + optional Groq fallback)
/// with encrypted DPAPI storage on the paired Windows Agent.
class NaraApiKeysCard extends StatefulWidget {
  final ConnectionManager connectionManager;

  const NaraApiKeysCard({
    super.key,
    required this.connectionManager,
  });

  @override
  State<NaraApiKeysCard> createState() => _NaraApiKeysCardState();
}

class _NaraApiKeysCardState extends State<NaraApiKeysCard> {
  late final DeckService _deckService;
  final TextEditingController _geminiCtrl = TextEditingController();
  final TextEditingController _groqCtrl = TextEditingController();

  NaraConfigModel? _config;
  String _selectedProvider = 'auto';
  bool _loading = false;
  bool _saving = false;
  bool _obscureGemini = true;
  bool _obscureGroq = true;
  bool _lastOnline = false;
  String? _statusMessage;
  bool _statusIsError = false;

  @override
  void initState() {
    super.initState();
    _deckService = DeckService(widget.connectionManager);
    _lastOnline = widget.connectionManager.status.isOnline;
    widget.connectionManager.addListener(_onConnectionChanged);
    if (_lastOnline) {
      _loadConfig();
    }
  }

  @override
  void dispose() {
    widget.connectionManager.removeListener(_onConnectionChanged);
    _geminiCtrl.dispose();
    _groqCtrl.dispose();
    super.dispose();
  }

  void _onConnectionChanged() {
    final online = widget.connectionManager.status.isOnline;
    if (online && !_lastOnline) {
      _loadConfig();
    }
    _lastOnline = online;
    if (mounted) setState(() {});
  }

  Future<void> _loadConfig() async {
    if (!widget.connectionManager.status.isOnline) return;
    setState(() {
      _loading = true;
      _statusMessage = null;
    });
    try {
      final cfg = await _deckService.getNaraConfig();
      if (!mounted) return;
      setState(() {
        _config = cfg;
        _selectedProvider = _normalizeProvider(cfg.provider);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusMessage = 'Gagal memuat status AI: ${e.toString().replaceFirst("Exception: ", "")}';
        _statusIsError = true;
      });
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  String _normalizeProvider(String raw) {
    final v = raw.trim().toLowerCase();
    if (v == 'gemini' || v == 'groq' || v == 'auto') return v;
    return 'auto';
  }

  String? _validateGeminiKey(String key) {
    if (key.isEmpty) return null;
    if (key.length < 16) {
      return 'Gemini API Key terlalu pendek.';
    }
    final validPrefix = key.startsWith('AQ') || key.startsWith('AIza');
    if (!validPrefix) {
      return 'Format Gemini API Key umumnya diawali AQ... atau AIza...';
    }
    return null;
  }

  Future<void> _saveConfig() async {
    if (!widget.connectionManager.status.isOnline || _saving) return;
    final geminiInput = _geminiCtrl.text.trim();
    final groqInput = _groqCtrl.text.trim();

    final geminiErr = _validateGeminiKey(geminiInput);
    if (geminiErr != null) {
      setState(() {
        _statusMessage = geminiErr;
        _statusIsError = true;
      });
      return;
    }

    HapticFeedback.lightImpact();
    setState(() {
      _saving = true;
      _statusMessage = null;
    });

    try {
      final updated = await _deckService.updateNaraConfig(
        provider: _selectedProvider,
        geminiApiKey: geminiInput.isNotEmpty ? geminiInput : null,
        groqApiKey: groqInput.isNotEmpty ? groqInput : null,
      );
      if (!mounted) return;
      _geminiCtrl.clear();
      _groqCtrl.clear();
      setState(() {
        _config = updated;
        _selectedProvider = _normalizeProvider(updated.provider);
        _statusMessage = 'Pengaturan Nara AI tersimpan aman di PC.';
        _statusIsError = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusMessage = 'Gagal menyimpan: ${e.toString().replaceFirst("Exception: ", "")}';
        _statusIsError = true;
      });
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _clearKey({required bool isGemini}) async {
    if (!widget.connectionManager.status.isOnline || _saving) return;
    HapticFeedback.selectionClick();
    setState(() {
      _saving = true;
      _statusMessage = null;
    });
    try {
      final updated = await _deckService.updateNaraConfig(
        geminiApiKey: isGemini ? '' : null,
        groqApiKey: isGemini ? null : '',
      );
      if (!mounted) return;
      if (isGemini) {
        _geminiCtrl.clear();
      } else {
        _groqCtrl.clear();
      }
      setState(() {
        _config = updated;
        _statusMessage = isGemini ? 'Gemini API Key dihapus dari PC.' : 'Groq API Key dihapus dari PC.';
        _statusIsError = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusMessage = 'Gagal menghapus key: ${e.toString().replaceFirst("Exception: ", "")}';
        _statusIsError = true;
      });
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final online = widget.connectionManager.status.isOnline;
    final cfg = _config;

    final anyConfigured = (cfg?.geminiConfigured == true) || (cfg?.groqConfigured == true);
    final badgeText = !online
        ? 'PC Offline'
        : (_loading
            ? 'Memuat...'
            : (anyConfigured ? 'Tersambung' : 'Belum diatur'));
    final badgeColor = !online
        ? cs.secondary
        : (anyConfigured ? cs.primary : const Color(0xFFF59E0B));

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: cs.primary.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(Icons.key_rounded, size: 18, color: cs.primary),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Nara AI Cloud Keys',
                        style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 1),
                      Text(
                        'Gemini Flash utama + Groq opsional (terenkripsi DPAPI di PC)',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.secondary,
                          fontSize: 11.5,
                        ),
                      ),
                    ],
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: badgeColor.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: badgeColor.withValues(alpha: 0.4)),
                  ),
                  child: Text(
                    badgeText,
                    style: TextStyle(
                      color: badgeColor,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),

            // Provider preference selector
            Text(
              'Provider AI',
              style: theme.textTheme.labelMedium?.copyWith(
                color: cs.secondary,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                _ProviderOptionChip(
                  label: 'Auto (Gemini -> Groq)',
                  selected: _selectedProvider == 'auto',
                  enabled: online && !_saving,
                  onTap: () => setState(() => _selectedProvider = 'auto'),
                ),
                const SizedBox(width: 6),
                _ProviderOptionChip(
                  label: 'Gemini Flash',
                  selected: _selectedProvider == 'gemini',
                  enabled: online && !_saving,
                  onTap: () => setState(() => _selectedProvider = 'gemini'),
                ),
                const SizedBox(width: 6),
                _ProviderOptionChip(
                  label: 'Groq',
                  selected: _selectedProvider == 'groq',
                  enabled: online && !_saving,
                  onTap: () => setState(() => _selectedProvider = 'groq'),
                ),
              ],
            ),

            const SizedBox(height: 14),

            // Gemini API Key
            _buildKeyHeader(
              context,
              title: 'Gemini API Key',
              configured: cfg?.geminiConfigured == true,
              hint: cfg?.geminiKeyHint,
              onClear: online && !_saving && cfg?.geminiConfigured == true
                  ? () => _clearKey(isGemini: true)
                  : null,
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _geminiCtrl,
              enabled: online && !_saving,
              obscureText: _obscureGemini,
              autocorrect: false,
              enableSuggestions: false,
              style: const TextStyle(fontSize: 13),
              decoration: InputDecoration(
                isDense: true,
                hintText: cfg?.geminiConfigured == true
                    ? 'Isi untuk mengganti key (${cfg?.geminiKeyHint ?? "tersimpan"})'
                    : 'Masukkan key AQ... atau AIza...',
                hintStyle: TextStyle(color: cs.secondary, fontSize: 12),
                prefixIcon: Icon(Icons.auto_awesome_rounded, size: 17, color: cs.secondary),
                suffixIcon: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_geminiCtrl.text.isNotEmpty)
                      IconButton(
                        tooltip: 'Bersihkan teks',
                        icon: const Icon(Icons.close_rounded, size: 17),
                        onPressed: () => setState(() => _geminiCtrl.clear()),
                      ),
                    IconButton(
                      tooltip: _obscureGemini ? 'Tampilkan' : 'Sembunyikan',
                      icon: Icon(
                        _obscureGemini ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                        size: 18,
                      ),
                      onPressed: () => setState(() => _obscureGemini = !_obscureGemini),
                    ),
                  ],
                ),
              ),
              onChanged: (_) => setState(() {}),
            ),

            const SizedBox(height: 12),

            // Optional Groq API Key
            _buildKeyHeader(
              context,
              title: 'Groq API Key (Opsional)',
              configured: cfg?.groqConfigured == true,
              hint: cfg?.groqKeyHint,
              onClear: online && !_saving && cfg?.groqConfigured == true
                  ? () => _clearKey(isGemini: false)
                  : null,
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _groqCtrl,
              enabled: online && !_saving,
              obscureText: _obscureGroq,
              autocorrect: false,
              enableSuggestions: false,
              style: const TextStyle(fontSize: 13),
              decoration: InputDecoration(
                isDense: true,
                hintText: cfg?.groqConfigured == true
                    ? 'Isi untuk mengganti key (${cfg?.groqKeyHint ?? "tersimpan"})'
                    : 'Masukkan key gsk_... (opsional)',
                hintStyle: TextStyle(color: cs.secondary, fontSize: 12),
                prefixIcon: Icon(Icons.bolt_rounded, size: 17, color: cs.secondary),
                suffixIcon: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_groqCtrl.text.isNotEmpty)
                      IconButton(
                        tooltip: 'Bersihkan teks',
                        icon: const Icon(Icons.close_rounded, size: 17),
                        onPressed: () => setState(() => _groqCtrl.clear()),
                      ),
                    IconButton(
                      tooltip: _obscureGroq ? 'Tampilkan' : 'Sembunyikan',
                      icon: Icon(
                        _obscureGroq ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                        size: 18,
                      ),
                      onPressed: () => setState(() => _obscureGroq = !_obscureGroq),
                    ),
                  ],
                ),
              ),
              onChanged: (_) => setState(() {}),
            ),

            if (_statusMessage != null) ...[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: (_statusIsError ? const Color(0xFFF87171) : cs.primary)
                      .withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: (_statusIsError ? const Color(0xFFF87171) : cs.primary)
                        .withValues(alpha: 0.35),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      _statusIsError ? Icons.error_outline_rounded : Icons.check_circle_outline_rounded,
                      size: 15,
                      color: _statusIsError ? const Color(0xFFF87171) : cs.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _statusMessage!,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: _statusIsError ? const Color(0xFFF87171) : cs.onSurface,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],

            const SizedBox(height: 12),
            Row(
              children: [
                Icon(Icons.lock_outline_rounded, size: 14, color: cs.secondary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'Dikirim terenkripsi via HMAC dan disimpan lokal di Windows DPAPI.',
                    style: theme.textTheme.bodySmall?.copyWith(color: cs.secondary, fontSize: 11),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                IconButton(
                  tooltip: 'Segarkan status dari PC',
                  onPressed: online && !_loading && !_saving ? _loadConfig : null,
                  icon: const Icon(Icons.refresh_rounded, size: 19),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: online && !_saving ? _saveConfig : null,
                    icon: _saving
                        ? SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: cs.onPrimary,
                            ),
                          )
                        : const Icon(Icons.save_rounded, size: 17),
                    label: Text(_saving ? 'Menyimpan...' : 'Simpan Pengaturan AI'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildKeyHeader(
    BuildContext context, {
    required String title,
    required bool configured,
    required String? hint,
    required VoidCallback? onClear,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Row(
      children: [
        Expanded(
          child: Text(
            title,
            style: theme.textTheme.labelMedium?.copyWith(
              fontWeight: FontWeight.w600,
              color: cs.onSurface,
            ),
          ),
        ),
        if (configured && hint != null && hint.isNotEmpty)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(
              color: cs.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              hint,
              style: TextStyle(
                fontSize: 10.5,
                fontFamily: 'monospace',
                fontWeight: FontWeight.w600,
                color: cs.primary,
              ),
            ),
          ),
        if (onClear != null) ...[
          const SizedBox(width: 4),
          InkWell(
            borderRadius: BorderRadius.circular(6),
            onTap: onClear,
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: Icon(Icons.delete_outline_rounded, size: 16, color: cs.error),
            ),
          ),
        ],
      ],
    );
  }
}

class _ProviderOptionChip extends StatelessWidget {
  final String label;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  const _ProviderOptionChip({
    required this.label,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Expanded(
      child: InkWell(
        borderRadius: BorderRadius.circular(9),
        onTap: enabled ? onTap : null,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected ? cs.primary.withValues(alpha: 0.16) : theme.scaffoldBackgroundColor,
            borderRadius: BorderRadius.circular(9),
            border: Border.all(
              color: selected ? cs.primary : theme.dividerColor,
              width: selected ? 1.2 : 1.0,
            ),
          ),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 11,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              color: selected ? cs.primary : cs.onSurface.withValues(alpha: enabled ? 0.85 : 0.45),
            ),
          ),
        ),
      ),
    );
  }
}
