import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/connection_manager.dart';
import '../core/deck_service.dart';

/// Multi-provider AI configuration & live quota/usage card for Nara:
/// Gemini (Live Voice + Text/Vision), OpenRouter (:free models), and Groq (fast text/routing),
/// persisted via Windows DPAPI on the paired PC Agent.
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
  final TextEditingController _openRouterCtrl = TextEditingController();
  final TextEditingController _groqCtrl = TextEditingController();

  NaraConfigModel? _config;
  List<NaraProviderUsageModel> _usage = const [];
  DateTime _usageFetchedAt = DateTime.now();
  Timer? _countdownTimer;

  String _selectedProvider = 'auto';
  bool _loading = false;
  bool _saving = false;
  bool _obscureGemini = true;
  bool _obscureOpenRouter = true;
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
      _loadAll();
    }
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    widget.connectionManager.removeListener(_onConnectionChanged);
    _geminiCtrl.dispose();
    _openRouterCtrl.dispose();
    _groqCtrl.dispose();
    super.dispose();
  }

  void _onConnectionChanged() {
    final online = widget.connectionManager.status.isOnline;
    if (online && !_lastOnline) {
      _loadAll();
    }
    _lastOnline = online;
    if (mounted) setState(() {});
  }

  void _syncCountdownTimer() {
    final hasActiveCountdown = _usage.any(
      (u) => u.configured && (u.resetAtUtc != null || (u.resetInSeconds ?? 0) > 0),
    );
    if (!hasActiveCountdown) {
      _countdownTimer?.cancel();
      _countdownTimer = null;
      return;
    }
    _countdownTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) {
        _countdownTimer?.cancel();
        _countdownTimer = null;
        return;
      }
      setState(() {});
    });
  }

  Future<void> _loadAll() async {
    if (!widget.connectionManager.status.isOnline) return;
    setState(() {
      _loading = true;
      _statusMessage = null;
    });
    try {
      final cfg = await _deckService.getNaraConfig();
      List<NaraProviderUsageModel> usage = _usage;
      try {
        usage = await _deckService.getNaraUsage();
      } catch (_) {
        // Older agent builds may not expose /api/v1/nara/usage yet; fail softly.
      }
      if (!mounted) return;
      setState(() {
        _config = cfg;
        _usage = usage;
        _usageFetchedAt = DateTime.now();
        _selectedProvider = _normalizeProvider(cfg.provider);
      });
      _syncCountdownTimer();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusMessage =
            'Gagal memuat status AI: ${e.toString().replaceFirst("Exception: ", "")}';
        _statusIsError = true;
      });
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _refreshUsageOnly() async {
    if (!widget.connectionManager.status.isOnline) return;
    try {
      final usage = await _deckService.getNaraUsage();
      if (!mounted) return;
      setState(() {
        _usage = usage;
        _usageFetchedAt = DateTime.now();
      });
      _syncCountdownTimer();
    } catch (_) {}
  }

  String _normalizeProvider(String raw) {
    final v = raw.trim().toLowerCase();
    if (v == 'gemini' || v == 'openrouter' || v == 'groq' || v == 'auto') {
      return v;
    }
    return 'auto';
  }

  String? _validateKeys({
    required String gemini,
    required String openRouter,
    required String groq,
  }) {
    if (gemini.isNotEmpty) {
      if (gemini.length < 16) {
        return 'Gemini API Key terlalu pendek.';
      }
      if (!gemini.startsWith('AQ') && !gemini.startsWith('AIza')) {
        return 'Format Gemini API Key umumnya diawali AQ... atau AIza...';
      }
    }
    if (openRouter.isNotEmpty) {
      if (openRouter.length < 16) {
        return 'OpenRouter API Key terlalu pendek.';
      }
      if (!openRouter.startsWith('sk-or-')) {
        return 'Format OpenRouter API Key umumnya diawali sk-or-...';
      }
    }
    if (groq.isNotEmpty) {
      if (groq.length < 16) {
        return 'Groq API Key terlalu pendek.';
      }
      if (!groq.startsWith('gsk_')) {
        return 'Format Groq API Key umumnya diawali gsk_...';
      }
    }
    return null;
  }

  Future<void> _saveConfig() async {
    if (!widget.connectionManager.status.isOnline || _saving) return;
    final geminiInput = _geminiCtrl.text.trim();
    final openRouterInput = _openRouterCtrl.text.trim();
    final groqInput = _groqCtrl.text.trim();

    final err = _validateKeys(
      gemini: geminiInput,
      openRouter: openRouterInput,
      groq: groqInput,
    );
    if (err != null) {
      setState(() {
        _statusMessage = err;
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
        openRouterApiKey: openRouterInput.isNotEmpty ? openRouterInput : null,
        groqApiKey: groqInput.isNotEmpty ? groqInput : null,
      );
      if (!mounted) return;
      _geminiCtrl.clear();
      _openRouterCtrl.clear();
      _groqCtrl.clear();
      setState(() {
        _config = updated;
        _selectedProvider = _normalizeProvider(updated.provider);
        _statusMessage = 'Pengaturan Nara AI tersimpan aman di PC.';
        _statusIsError = false;
      });
      await _refreshUsageOnly();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusMessage =
            'Gagal menyimpan: ${e.toString().replaceFirst("Exception: ", "")}';
        _statusIsError = true;
      });
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _clearKey(String providerId) async {
    if (!widget.connectionManager.status.isOnline || _saving) return;
    HapticFeedback.selectionClick();
    setState(() {
      _saving = true;
      _statusMessage = null;
    });
    try {
      final updated = await _deckService.updateNaraConfig(
        geminiApiKey: providerId == 'gemini' ? '' : null,
        openRouterApiKey: providerId == 'openrouter' ? '' : null,
        groqApiKey: providerId == 'groq' ? '' : null,
      );
      if (!mounted) return;
      if (providerId == 'gemini') _geminiCtrl.clear();
      if (providerId == 'openrouter') _openRouterCtrl.clear();
      if (providerId == 'groq') _groqCtrl.clear();
      final name = switch (providerId) {
        'gemini' => 'Gemini',
        'openrouter' => 'OpenRouter',
        _ => 'Groq',
      };
      setState(() {
        _config = updated;
        _statusMessage = '$name API Key dihapus dari PC.';
        _statusIsError = false;
      });
      await _refreshUsageOnly();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusMessage =
            'Gagal menghapus key: ${e.toString().replaceFirst("Exception: ", "")}';
        _statusIsError = true;
      });
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  int? _remainingResetSeconds(NaraProviderUsageModel item) {
    final nowUtc = DateTime.now().toUtc();
    if (item.resetAtUtc != null && item.resetAtUtc!.isNotEmpty) {
      final target = DateTime.tryParse(item.resetAtUtc!)?.toUtc();
      if (target != null) {
        final diff = target.difference(nowUtc).inSeconds;
        return diff > 0 ? diff : 0;
      }
    }
    if (item.resetInSeconds != null) {
      final elapsed = DateTime.now().difference(_usageFetchedAt).inSeconds;
      final rem = item.resetInSeconds! - elapsed;
      return rem > 0 ? rem : 0;
    }
    return null;
  }

  static String _formatCountdown(int totalSeconds) {
    final safe = totalSeconds < 0 ? 0 : totalSeconds;
    final hours = safe ~/ 3600;
    final mins = (safe % 3600) ~/ 60;
    final secs = safe % 60;
    final hh = hours.toString().padLeft(2, '0');
    final mm = mins.toString().padLeft(2, '0');
    final ss = secs.toString().padLeft(2, '0');
    return hours > 0 ? '$hh:$mm:$ss' : '$mm:$ss';
  }

  static String _formatTokens(int tokens) {
    if (tokens >= 1000000) {
      return '${(tokens / 1000000).toStringAsFixed(1)}M';
    }
    if (tokens >= 1000) {
      return '${(tokens / 1000).toStringAsFixed(1)}K';
    }
    return '$tokens';
  }

  static String _providerDisplayName(String raw) {
    return switch (raw.trim().toLowerCase()) {
      'gemini' => 'Gemini',
      'openrouter' => 'OpenRouter',
      'groq' => 'Groq',
      _ => raw,
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final online = widget.connectionManager.status.isOnline;
    final cfg = _config;

    final configuredCount = [
      cfg?.geminiConfigured == true,
      cfg?.openRouterConfigured == true,
      cfg?.groqConfigured == true,
    ].where((e) => e).length;

    final badgeText = !online
        ? 'PC Offline'
        : (_loading
            ? 'Memuat...'
            : (configuredCount > 0 ? '$configuredCount aktif' : 'Belum diatur'));
    final badgeColor = !online
        ? cs.secondary
        : (configuredCount > 0 ? cs.primary : const Color(0xFFF59E0B));

    final visibleUsage = _usage.where((u) => u.configured).toList();

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Header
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
                        'Nara AI Providers',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 1),
                      Text(
                        'Gemini, OpenRouter (:free), dan Groq tersimpan via DPAPI',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.secondary,
                          fontSize: 11.5,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: badgeColor.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: badgeColor.withValues(alpha: 0.4),
                    ),
                  ),
                  child: Text(
                    badgeText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: badgeColor,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),

            // Live Usage & Countdown Reset Section
            if (online && visibleUsage.isNotEmpty) ...[
              const SizedBox(height: 14),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: theme.scaffoldBackgroundColor,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: theme.dividerColor),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.data_usage_rounded,
                            size: 14, color: cs.primary),
                        const SizedBox(width: 6),
                        const Expanded(
                          child: Text(
                            'Pemakaian Kuota Harian',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    for (int i = 0; i < visibleUsage.length; i++) ...[
                      if (i > 0) ...[
                        const SizedBox(height: 10),
                        Divider(height: 1, color: theme.dividerColor),
                        const SizedBox(height: 10),
                      ],
                      _buildUsageRow(context, visibleUsage[i]),
                    ],
                  ],
                ),
              ),
            ],

            const SizedBox(height: 14),

            // Provider preference selector (2x2 clean grid -> zero overflow on 360dp!)
            Text(
              'Prioritas Provider',
              style: theme.textTheme.labelMedium?.copyWith(
                color: cs.secondary,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                _ProviderOptionChip(
                  label: 'Auto',
                  selected: _selectedProvider == 'auto',
                  enabled: online && !_saving,
                  onTap: () => setState(() => _selectedProvider = 'auto'),
                ),
                const SizedBox(width: 6),
                _ProviderOptionChip(
                  label: 'Gemini',
                  selected: _selectedProvider == 'gemini',
                  enabled: online && !_saving,
                  onTap: () => setState(() => _selectedProvider = 'gemini'),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                _ProviderOptionChip(
                  label: 'OpenRouter',
                  selected: _selectedProvider == 'openrouter',
                  enabled: online && !_saving,
                  onTap: () => setState(() => _selectedProvider = 'openrouter'),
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

            // 1. Gemini API Key (Primary Live Voice + Text/Vision)
            _buildKeyField(
              context,
              title: 'Gemini API Key (Live Voice & Vision)',
              controller: _geminiCtrl,
              configured: cfg?.geminiConfigured == true,
              hint: cfg?.geminiKeyHint,
              placeholder: 'Masukkan key AQ... atau AIza...',
              icon: Icons.auto_awesome_rounded,
              obscure: _obscureGemini,
              enabled: online && !_saving,
              onToggleObscure: () =>
                  setState(() => _obscureGemini = !_obscureGemini),
              onClearKey: online && !_saving && cfg?.geminiConfigured == true
                  ? () => _clearKey('gemini')
                  : null,
            ),

            const SizedBox(height: 12),

            // 2. OpenRouter API Key (:free models)
            _buildKeyField(
              context,
              title: 'OpenRouter API Key (Model :free)',
              controller: _openRouterCtrl,
              configured: cfg?.openRouterConfigured == true,
              hint: cfg?.openRouterKeyHint,
              placeholder: 'Masukkan key sk-or-...',
              icon: Icons.hub_outlined,
              obscure: _obscureOpenRouter,
              enabled: online && !_saving,
              onToggleObscure: () =>
                  setState(() => _obscureOpenRouter = !_obscureOpenRouter),
              onClearKey:
                  online && !_saving && cfg?.openRouterConfigured == true
                      ? () => _clearKey('openrouter')
                      : null,
            ),

            const SizedBox(height: 12),

            // 3. Groq API Key (Fast text/routing)
            _buildKeyField(
              context,
              title: 'Groq API Key (Fast Text & Routing)',
              controller: _groqCtrl,
              configured: cfg?.groqConfigured == true,
              hint: cfg?.groqKeyHint,
              placeholder: 'Masukkan key gsk_...',
              icon: Icons.bolt_rounded,
              obscure: _obscureGroq,
              enabled: online && !_saving,
              onToggleObscure: () =>
                  setState(() => _obscureGroq = !_obscureGroq),
              onClearKey: online && !_saving && cfg?.groqConfigured == true
                  ? () => _clearKey('groq')
                  : null,
            ),

            if (_statusMessage != null) ...[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: (_statusIsError ? const Color(0xFFF87171) : cs.primary)
                      .withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color:
                        (_statusIsError ? const Color(0xFFF87171) : cs.primary)
                            .withValues(alpha: 0.35),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      _statusIsError
                          ? Icons.error_outline_rounded
                          : Icons.check_circle_outline_rounded,
                      size: 15,
                      color:
                          _statusIsError ? const Color(0xFFF87171) : cs.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _statusMessage!,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: _statusIsError
                              ? const Color(0xFFF87171)
                              : cs.onSurface,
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
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: cs.secondary, fontSize: 11),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                IconButton(
                  tooltip: 'Segarkan status dan kuota dari PC',
                  onPressed: online && !_loading && !_saving ? _loadAll : null,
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
                    label: Text(
                      _saving ? 'Menyimpan...' : 'Simpan Pengaturan AI',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildUsageRow(BuildContext context, NaraProviderUsageModel item) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final pct = item.usedPercent.clamp(0.0, 100.0);
    final barColor = pct >= 90
        ? const Color(0xFFF87171)
        : (pct >= 75 ? const Color(0xFFF59E0B) : cs.primary);
    final resetSec = _remainingResetSeconds(item);
    final tokenStats = item.limitLabel.isNotEmpty
        ? '${_formatTokens(item.tokensUsed)} tok (${item.requestsUsed} req) · ${item.limitLabel}'
        : '${_formatTokens(item.tokensUsed)} tok · ${item.requestsUsed} req';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                _providerDisplayName(item.provider),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${pct.round()}%',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: barColor,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(999),
          child: LinearProgressIndicator(
            value: (pct / 100.0).clamp(0.0, 1.0),
            minHeight: 5,
            backgroundColor: theme.dividerColor.withValues(alpha: 0.6),
            valueColor: AlwaysStoppedAnimation<Color>(barColor),
          ),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: Text(
                tokenStats,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  color: cs.secondary,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
            if (resetSec != null) ...[
              const SizedBox(width: 8),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.schedule_rounded, size: 12, color: cs.secondary),
                  const SizedBox(width: 3),
                  Text(
                    'Reset ${_formatCountdown(resetSec)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurface.withValues(alpha: 0.78),
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ] else if (item.remainingLabel.isNotEmpty) ...[
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  item.remainingLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: cs.secondary),
                ),
              ),
            ],
          ],
        ),
        if (item.detail != null && item.detail!.trim().isNotEmpty) ...[
          const SizedBox(height: 3),
          Text(
            item.detail!.trim(),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 10.5,
              color: cs.secondary.withValues(alpha: 0.85),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildKeyField(
    BuildContext context, {
    required String title,
    required TextEditingController controller,
    required bool configured,
    required String? hint,
    required String placeholder,
    required IconData icon,
    required bool obscure,
    required bool enabled,
    required VoidCallback onToggleObscure,
    required VoidCallback? onClearKey,
  }) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildKeyHeader(
          context,
          title: title,
          configured: configured,
          hint: hint,
          onClear: onClearKey,
        ),
        const SizedBox(height: 6),
        TextField(
          controller: controller,
          enabled: enabled,
          obscureText: obscure,
          autocorrect: false,
          enableSuggestions: false,
          style: const TextStyle(fontSize: 13),
          decoration: InputDecoration(
            isDense: true,
            hintText: configured
                ? 'Isi untuk mengganti key (${hint ?? "tersimpan"})'
                : placeholder,
            hintStyle: TextStyle(color: cs.secondary, fontSize: 12),
            prefixIcon: Icon(icon, size: 17, color: cs.secondary),
            suffixIcon: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (controller.text.isNotEmpty)
                  IconButton(
                    tooltip: 'Bersihkan teks',
                    icon: const Icon(Icons.close_rounded, size: 17),
                    onPressed: () => setState(() => controller.clear()),
                  ),
                IconButton(
                  tooltip: obscure ? 'Tampilkan' : 'Sembunyikan',
                  icon: Icon(
                    obscure
                        ? Icons.visibility_outlined
                        : Icons.visibility_off_outlined,
                    size: 18,
                  ),
                  onPressed: onToggleObscure,
                ),
              ],
            ),
          ),
          onChanged: (_) => setState(() {}),
        ),
      ],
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
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelMedium?.copyWith(
              fontWeight: FontWeight.w600,
              color: cs.onSurface,
            ),
          ),
        ),
        if (configured && hint != null && hint.isNotEmpty) ...[
          const SizedBox(width: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(
              color: cs.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              hint,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10.5,
                fontFamily: 'monospace',
                fontWeight: FontWeight.w600,
                color: cs.primary,
              ),
            ),
          ),
        ],
        if (onClear != null) ...[
          const SizedBox(width: 4),
          InkWell(
            borderRadius: BorderRadius.circular(6),
            onTap: onClear,
            child: Padding(
              padding: const EdgeInsets.all(4),
              child:
                  Icon(Icons.delete_outline_rounded, size: 16, color: cs.error),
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
          curve: Curves.easeOutCubic,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected
                ? cs.primary.withValues(alpha: 0.16)
                : theme.scaffoldBackgroundColor,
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
              fontSize: 11.5,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              color: selected
                  ? cs.primary
                  : cs.onSurface.withValues(alpha: enabled ? 0.85 : 0.45),
            ),
          ),
        ),
      ),
    );
  }
}
